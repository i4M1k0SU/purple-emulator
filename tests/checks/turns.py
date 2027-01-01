"""What a guest is told of a turn since iOS 8, and what its own setting of its device's orientation does."""

from __future__ import annotations

import re

from tests.checks.launcher import _in_order, _m32run_table, _run_swift_on_catalyst, _swift_member
from tests.checks.objc_standins import _catalyst_run, _part
from tests.harness import ROOT, check, read_source, tier

_BRIDGE = "core/src/bridge/objc_bridge/"


def _cut(text: str, head: str) -> str:
    """The function of `text` that begins with `head`, whole; "" where it is not there."""
    body = _part(text, head)
    return body + "\n}\n" if body else ""


# The answers of a file of tests/data: {(SDK, what): answer}.
def _phone(name: str) -> dict[tuple[str, str], str]:
    lines = (ROOT / "tests/data" / name).read_text().splitlines()
    told = (line.split("\t") for line in lines if not line.startswith("#"))
    return {tuple(what.split(" ", 1)): answer for what, answer in told}


_SIZES_DRIVER = r"""// Written by tests/checks/turns.py, check_a_turn_is_told_by_its_size_since_ios_8.
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <cstdio>
#include <map>
#include <string>
#include <vector>
#include "ios32/turn_coordinator.h"

static int g_bar = 1;
static bool g_pad = false;
namespace ios32 {
enum class TurnStep : int {
    kDevice = 0, kQuestion, kWillRotate, kWillChangeBar, kBar, kShape, kDidChangeBar,
    kWillAnimate, kDeviceNotification, kDidRotate,
};
void noteTheDeviceWasTurnedTo(int) {}
void noteTheGuestWasTurnedTo(int o) { g_bar = o; }
bool guestIsPad() { return g_pad; }
// A method is the guest's own where a class below UIKit's has it.
struct ObjCBridge {
    std::map<const void*, long> turned;
    static ObjCBridge* live() { static ObjCBridge one; return &one; }
    bool statusBarFrameIn(int, float*) const { return false; }
    bool guestImplements(void* obj, const char* name) const {
        SEL s = sel_registerName(name);
        for (Class c = object_getClass((id)obj); c && ![NSStringFromClass(c) hasPrefix:@"UI"] && c != [NSObject class];
             c = class_getSuperclass(c)) {
            unsigned count = 0;
            Method* m = class_copyMethodList(c, &count);
            bool has = false;
            for (unsigned i = 0; i < count; ++i) has = has || method_getName(m[i]) == s;
            free(m);
            if (has) return true;
        }
        return false;
    }
    long noteControllerTurnedWithTheDevice(const void* c, long was, long to) {
        auto it = turned.find(c);
        const long from = it != turned.end() ? it->second : was;
        turned[c] = to;
        return from;
    }
};
}
using ios32::ObjCBridge;

//@@COORDINATOR@@
//@@RUNTIME@@

// The program has no window: a view stands for one, and what is under the view on the
// screen, the root's or what covers it, is in it.
@interface Stand : UIView
@property(nonatomic, assign) UIViewController* rootViewController;
@end
@implementation Stand
- (BOOL)isKindOfClass:(Class)c { return c == [UIWindow class] || [super isKindOfClass:c]; }
@end
static Stand* g_window;
static UIView* g_shown;
@interface Shown : UIView
@end
@implementation Shown
- (UIWindow*)window {
    UIView* top = self;
    while (top.superview) top = top.superview;
    return top == g_shown ? (UIWindow*)g_window : nil;
}
@end

static NSMutableArray* told;
//@@CASE@@

static std::map<const void*, UIViewController*> g_presents, g_by;
@interface FWTurnOld (Stands)
@end
@implementation FWTurnOld (Stands)
- (void)loadView { self.view = [[Shown alloc] initWithFrame:CGRectMake(0, 0, 320, 568)]; }
- (UIViewController*)presentedViewController { return g_presents.count(self) ? g_presents[self] : nil; }
- (UIViewController*)presentingViewController { return g_by.count(self) ? g_by[self] : nil; }
@end
static UIViewController* presenting(UIViewController* root, UIViewController* presented) {
    g_presents[root] = presented;
    g_by[presented] = root;
    return root;
}

typedef UIViewController* (^Made)(void);
int main(int argc, char** argv) {
    @autoreleasepool {
        // UIKit's own of the two methods, which the bridge answers for the guest.
        class_replaceMethod([UIViewController class], @selector(viewWillTransitionToSize:withTransitionCoordinator:),
            imp_implementationWithBlock(^(UIViewController* c, CGSize size, id with) { [with ios32TellsAsUIKit:c size:size]; }),
            method_getTypeEncoding(class_getInstanceMethod([UIViewController class], @selector(viewWillTransitionToSize:withTransitionCoordinator:))));
        class_replaceMethod([UIViewController class], @selector(willTransitionToTraitCollection:withTransitionCoordinator:),
            imp_implementationWithBlock(^(UIViewController* c, id traits, id with) { [with ios32TellsAsUIKit:c traits:traits]; }), "v@:@@");
        g_window = [[Stand alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
        NSArray* const stands = @[
            @[@"old", ^UIViewController* { return withChildren(old(@"root")); }],
            @[@"new", ^UIViewController* { return withChildren(since8(@"root new", NO)); }],
            @[@"passing", ^UIViewController* { return withChildren(since8(@"root new", YES)); }],
            @[@"navigation", ^UIViewController* { return navigation(old(@"below"), old(@"top")); }],
            @[@"navigation new", ^UIViewController* { return navigation(since8(@"below new", NO), since8(@"top new", NO)); }],
            @[@"tabs", ^UIViewController* { return tabs(old(@"selected"), old(@"other")); }],
            @[@"tabs new", ^UIViewController* { return tabs(since8(@"selected new", NO), since8(@"other new", NO)); }],
            @[@"presented", ^UIViewController* { return presenting(withChildren(old(@"root")), withChildren(old(@"presented"))); }],
            @[@"presented new", ^UIViewController* { return presenting(old(@"root"), since8(@"presented new", NO)); }],
            @[@"presented by new", ^UIViewController* { return presenting(since8(@"root new", NO), old(@"presented")); }],
            @[@"presented by passing", ^UIViewController* { return presenting(since8(@"root new", YES), old(@"presented")); }],
        ];
        // Each argument a turn: name;before|since;from;to;the steps' numbers.
        for (int i = 1; i < argc; ++i) {
            NSArray<NSString*>* f = [@(argv[i]) componentsSeparatedByString:@";"];
            g_pad = [f[1] isEqual:@"pad"];
            const bool since = ![f[1] isEqual:@"before"];
            const long from = f[2].integerValue, to = f[3].integerValue;
            std::vector<ios32::TurnStep> steps;
            for (NSString* one in [f[4] componentsSeparatedByString:@" "]) steps.push_back((ios32::TurnStep)one.intValue);
            for (NSArray* stand in stands) {
                static std::map<std::string, UIViewController*> roots;
                UIViewController*& root = roots[[stand[0] UTF8String]];
                if (!root) {
                    root = [((Made)stand[1])() retain];
                    if ([root isKindOfClass:[UINavigationController class]] || [root isKindOfClass:[UITabBarController class]]) {
                        root.view.frame = g_window.bounds;
                        [root.view layoutIfNeeded];
                    }
                }
                UIViewController* top = root;
                while (top.presentedViewController) top = top.presentedViewController;
                g_window.rootViewController = root;
                g_shown = top.view;
                g_bar = (int)from;
                told = [NSMutableArray new];
                NSMutableArray* controllers = [NSMutableArray array];
                controllersToldOfATurn(root, controllers, 0, false);
                NSArray* const since8 = since ? @[[[[Ios32TurnCoordinator alloc] initForWindow:(UIWindow*)g_window
                    size:to == 3 || to == 4 ? CGSizeMake(568, 320) : CGSizeMake(320, 568) from:from to:to
                    duration:secondsOfATurn(from, to)] autorelease]] : nil;
                runTheTurn(steps, ObjCBridge::live(), from, to, controllers, since8, nil, ^bool { return true; }, ^{});
                printf("%s %s: %s\n", [stand[0] UTF8String], f[0].UTF8String,
                       [told componentsJoinedByString:@"; "].UTF8String);
            }
        }
    }
    return 0;
}
"""


@tier("mac")
def check_a_turn_is_told_by_its_size_since_ios_8() -> None:
    """The controllers of an app linked against iOS 8 or later hear the size a turn gives them, as an iPhone 5 told it.

    There UIKit sends -viewWillTransitionToSize:withTransitionCoordinator: down the tree of controllers, and the three
    messages about the orientation go only to one that does not have it. A class that has it and does not call super keeps
    the turn from its children. The launcher told every controller the three, and UIKit's own message came as well, before
    the turn and with the size of the window on the host's screen: 713.55x402 for 568x320.

    The coordinator and the runtime's part that runs a turn are cut out and run with the controllers of the measurement
    itself (tools/devprobe/cases/fw_turn_sizes.m) over a view that stands for the window. What each hears, in what order,
    with what orientation of the bar and of what coordinator is compared with the phone's own answers. An app linked
    before iOS 8 hears the three, and nothing goes to a page that another covers.
    """
    print("\na turn is told by its size since iOS 8")
    runtime = read_source("core/host/guest_runtime.mm")
    case = (ROOT / "tools/devprobe/cases/fw_turn_sizes.m").read_text()
    stands = (case[case.index("static NSString *sized("):case.index("@interface DPApplication_fw_turn_sizes :")] +
              case[case.index("static UIViewController *navigation("):case.index("// Whether it runs: asked for by name")])
    stands = stands.replace("(int)[UIApplication sharedApplication].statusBarOrientation", "g_bar")
    program = (_SIZES_DRIVER
               .replace("//@@COORDINATOR@@", (ROOT / _BRIDGE / "standins_turn_coordinator.mm").read_text())
               .replace("//@@RUNTIME@@", "\n".join(_cut(runtime, head) for head in (
                   "static void controllersToldOfATurn(", "static double secondsOfATurn(", "static bool runTheTurn(")))
               .replace("//@@CASE@@", stands))
    turns = {"toLandscape": (1, 3), "toTheOther": (3, 4), "toPortrait": (4, 1)}
    names = ("device", "question", "will-rotate", "will-bar", "bar", "shape", "did-bar", "will-animate", "device-note",
             "did-rotate")
    steps = {sdk: [" ".join(str(names.index(one)) for one in line.split()) for line in _m32run_table(
        "--turn-steps", [f"1/0/{a}/{b}/{sdk}" for a, b in turns.values()])] for sdk in ("7.0", "8.0")}

    def said(how: str, sdk: str) -> dict[str, list[str]]:
        why, lines = _catalyst_run(program, "sizes", tuple(
            f"{name};{how};{a};{b};{s}" for (name, (a, b)), s in zip(turns.items(), steps[sdk])))
        check(f"the turn's parts build and run ({how} iOS 8)", why, "")
        return {what: answer.split("; ") for what, answer in lines}

    # The views are not laid out here, and a page's under another is not on the phone either.
    def without_sizes(answer: str) -> list[str]:
        return re.sub(r", view [\dx.]+\)", ")", answer).split("; ")

    phone = {what.replace(".", " "): answer for (sdk, what), answer in
             _phone("device_turn_sizes_iphone5_ios9.txt").items() if sdk == "8.0"}
    ours = said("since", "8.0")
    check("eleven ways the controllers stand, each turned three times", len(ours), 33)
    for what, answer in ours.items():
        check(f"{what}: as the phone told it", without_sizes("; ".join(answer)), without_sizes(phone[what]))
    check("the traits are a phone's alone: an iPad's are the same either way round",
          [what for what, answer in said("pad", "8.0").items() if "raits" in "; ".join(answer)], [])

    # Before iOS 8 the phone's iOS 9 says the traits as well, which no such app was built with; and to a root it was given
    # after its launch, the first message once the bar has turned.
    def words(answer: str) -> list[str]:
        return [one for one in re.sub(r" \(bar[^)]*\)", "", answer).split("; ") if "raits" not in one]

    before = {what.replace(".", " "): answer for (sdk, what), answer in
              _phone("device_turn_sizes_iphone5_ios9.txt").items() if sdk == "7.0"}
    ours = said("before", "7.0")
    check("before iOS 8: the three, to each controller whose view is in the window",
          {what: words("; ".join(answer)) for what, answer in ours.items()},
          {what: words(before[what]) for what in ours})

    turn = _cut(runtime, "static void turnWithTheDevice(int to, int before, uint64_t session, int tries) {")
    check("the runtime makes a coordinator for each window of such an app, with the told screen's size in the turn's shape",
          _in_order(turn, "controllersToldOfATurn(root, told, 0, r.sdk < 5.0);", "if (!r.turned_by_launcher && r.sdk >= 8.0) {",
                    "ios32::screenOverride()", "to == 3 || to == 4 ? CGSizeMake(large, small) : CGSizeMake(small, large);",
                    "for (UIWindow* one in turned)", "initForWindow:one size:size from:before to:to",
                    "runTheTurn(steps, b, before, to, told, since8, delegate, question, shape)"), True)
    kept = _cut((ROOT / _BRIDGE / "run_loop_chrome.mm").read_text(), "bool ObjCBridge::isKeptFromAController(")
    check("UIKit's own of the two for a change of the window's size is kept from the guest, and the launcher's is not",
          "return ![with isKindOfClass:[Ios32TurnCoordinator class]] && Ios32IsAWindowsChange(with) &&" in kept, True)
    arms = (ROOT / _BRIDGE / "msgsend_body_7.mm").read_text()
    check("a call to super of either reaches the coordinator's and not UIKit's",
          _in_order(arms, "if ([with isKindOfClass:[Ios32TurnCoordinator class]]) {",
                    "[with ios32TellsAsUIKit:receiver size:CGSizeMake(w, h)];", "[with ios32TellsAsUIKit:receiver traits:traits];",
                    "returnToGuest(interpreter, 0);"), True)


_DEVICE_DRIVER = r"""// Written by tests/checks/turns.py, check_an_app_turns_itself_by_its_device.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <cstdio>
#include <string>
#include <vector>

static int g_told_device = 1, g_told = 1, g_scene = 1;
static uint64_t g_turns = 0;
static unsigned g_allows = 0x1a;
static double g_sdk = 0;
static bool g_rotates = true;
static NSMutableArray* g_said;
static NSMutableArray* g_followed;

namespace ios32 {
//@@DEVICE@@
int hostInterfaceOrientation() { return g_told; }
uint64_t turnsOfTheGuestSoFar() { return g_turns; }
bool rotatesAfterLaunch() { return g_rotates; }
//@@SET@@
static bool classDescendsFrom(const void* cls, Class of) { return [(__bridge Class)cls isSubclassOfClass:of]; }
//@@SETTER@@
//@@HOOKS@@
}
@implementation NSInvocation (AsTheGuestsIs)
//@@INVOKED@@
@end
static int device() { return (int)[UIDevice currentDevice].orientation; }
static void say(NSString* what) {
    [g_said addObject:[NSString stringWithFormat:@"%@ (device %d, bar %d)", what, device(), g_told]];
}
struct ObjCBridge { bool isShutDown() const { return false; } };
@interface App : NSObject
@property(nonatomic, copy) NSString* directory;
@end
@implementation App
@end
struct Session { ObjCBridge* bridge; App* app; };
static Session* g_session;
static uint64_t g_session_number = 1;
static struct { bool valid; } g_follow;
static bool g_following_the_device = false;
static int g_device_set_in_the_launch = 0, g_turned_by_the_guest = 0;
static void (^g_device_set_handler)(NSInteger) = ^(NSInteger to) { [g_followed addObject:@(to)]; };
static bool guestLinkedBefore(NSString*, double sdk) { return g_sdk < sdk; }
// The turn itself, which check_a_turn_is_told_in_its_eras_order has: refused, or told.
static void turnWithTheDevice(int to, int before, uint64_t, int) {
    if (g_scene != to && g_turned_by_the_guest != to) return;
    // The rule's answer is kept until something says it may be another.
    static unsigned allows = 0;
    if (!g_follow.valid) allows = g_allows;
    g_follow.valid = true;
    if (!((allows >> to) & 1)) return;
    const bool there = ios32::deviceToldAsItIs() == to;
    ios32::noteTheDeviceWasTurnedTo(to);
    say([NSString stringWithFormat:@"willRotate %d", to]);
    ++g_turns;
    g_told = to;
    if (!there) [[NSNotificationCenter defaultCenter] postNotificationName:UIDeviceOrientationDidChangeNotification object:[UIDevice currentDevice]];
    say([NSString stringWithFormat:@"didRotate %d", before]);
}
//@@GUEST@@

static void key(int to) { [[UIDevice currentDevice] setValue:@(to) forKey:@"orientation"]; }
// What the bridge's two arms do, for a send of it and for one by -performSelector:.
static void method(int to) { ios32::setsTheDevice((__bridge void*)[UIDevice currentDevice], "setOrientation:", to); }
static BOOL invoked(id target, const char* name, const char* types, long to) {
    NSInvocation* sent = [NSInvocation invocationWithMethodSignature:[NSMethodSignature signatureWithObjCTypes:types]];
    sent.selector = sel_registerName(name);
    if (sent.methodSignature.numberOfArguments > 2) [sent setArgument:&to atIndex:2];
    return [sent ios32SetsTheDevice:target];
}
int main(int argc, char** argv) {
    @autoreleasepool {
        g_sdk = atof(argv[1]);
        g_followed = [NSMutableArray new];
        // -[UIDevice orientation] is an arm of the bridge's (msgsend_body_3.mm).
        method_setImplementation(class_getInstanceMethod([UIDevice class], @selector(orientation)),
                                 imp_implementationWithBlock(^NSInteger(id) { return ios32::deviceToldAsItIs(); }));
        __block int uikits = 0;
        method_setImplementation(class_getClassMethod([UIViewController class], @selector(attemptRotationToDeviceOrientation)),
                                 imp_implementationWithBlock(^(id) { ++uikits; }));
        ios32::installTheDevicesOrientation();
        [[NSNotificationCenter defaultCenter] addObserverForName:UIDeviceOrientationDidChangeNotification object:nil queue:nil
                                                      usingBlock:^(NSNotification*) { say(@"notification"); }];
        void (^step)(NSString*, void (^)(void)) = ^(NSString* name, void (^does)(void)) {
            g_said = [NSMutableArray new];
            does();
            say(@"returned");
            printf("%s: %s\n", name.UTF8String, [g_said componentsJoinedByString:@"; "].UTF8String);
        };
        void (^asks)(void) = ^{ [UIViewController attemptRotationToDeviceOrientation]; };
        g_said = [NSMutableArray new];
        asks();
        printf("no app runs: UIKit's %d\n", uikits);
        ObjCBridge bridge;
        App* app = [App new];
        app.directory = @"/";
        Session session{&bridge, app};
        g_session = &session;
        ios32::setGuestDeviceSetHook(onGuestSetsItsDevice);
        asks();
        key(4);
        printf("before the launch is over: UIKit's %d, kept %d, told %d, device %d\n", uikits,
               g_device_set_in_the_launch, g_told, device());
        g_device_set_in_the_launch = 0;
        g_following_the_device = true;
        step(@"key 3", ^{ key(3); });
        step(@"key 3 again", ^{ key(3); });
        step(@"key 0, then 3", ^{ key(0); say(@"between"); key(3); });
        step(@"method 4", ^{ method(4); });
        step(@"method 1", ^{ method(1); });
        step(@"key 2, which it does not turn to", ^{ key(2); });
        step(@"key 5, lying flat", ^{ key(5); });
        step(@"key 1", ^{ key(1); });
        step(@"key 3, refused", ^{ g_allows = 2; key(3); });
        step(@"allowed since, and asked again", ^{ g_allows = 0x1a; asks(); });
        step(@"refused since, and asked again", ^{ g_allows = 2; asks(); });
        step(@"key 1, with portrait alone", ^{ key(1); });
        step(@"performed 4", ^{ g_allows = 0x1a; method(4); });
        step(@"invoked 3", ^{ invoked([UIDevice currentDevice], "setOrientation:", "v@:i", 3); });
        step(@"invoked 1", ^{ invoked([UIDevice currentDevice], "setOrientation:", "v@:i", 1); });
        UIDevice* const its = [UIDevice currentDevice];
        printf("another's method of the name, or another of the device's: %d %d %d %d %d\n",
               ios32::setsTheDevice((__bridge void*)[NSObject new], "setOrientation:", 4),
               ios32::setsTheDevice((__bridge void*)its, "setOrientation:animated:", 4),
               invoked([NSObject new], "setOrientation:", "v@:i", 4), invoked(its, "setBatteryMonitoringEnabled:", "v@:i", 4),
               invoked(its, "setOrientation:", "v@:", 4));
        printf("the host was asked to follow: %s\n", [g_followed componentsJoinedByString:@" "].UTF8String);
        g_allows = 0x1a;
        g_rotates = false;
        step(@"nothing is turned after the launch", asks);
        g_rotates = true;
        // From a thread of the guest's it is done on the main one.
        g_said = [NSMutableArray new];
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block int at_the_call = 0;
        dispatch_async(dispatch_get_global_queue(0, 0), ^{ key(4); at_the_call = g_told; dispatch_semaphore_signal(done); });
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        printf("from another thread: told %d at the call, %d after\n", at_the_call, g_told);
        key(5);
        ios32::noteTheDeviceWasTurnedTo(4);
        printf("the device turned after it was set to lie flat: %d\n", device());
        // A key of UIKit's own is UIKit's still.
        [[UIDevice currentDevice] setValue:@YES forKey:@"batteryMonitoringEnabled"];
        printf("another key: %d\n", [UIDevice currentDevice].batteryMonitoringEnabled);
    }
    return 0;
}
"""


@tier("mac")
def check_an_app_turns_itself_by_its_device() -> None:
    """An app that sets its device's orientation is turned inside the call, as an iPhone 5 turned it.

    -[UIDevice orientation] is read-only to what is public, and the way an app without a button for it turned itself was the
    property's key: UIKit took the value for the device's own report. Today's turns nothing for it, and such an app stood
    upright with its landscape page. +[UIViewController attemptRotationToDeviceOrientation], with which an app that had
    refused a turn asks for it once it would take it, was UIKit's of the host as well.
    """
    print("\nan app turns itself by its device")
    runtime = read_source("core/host/guest_runtime.mm")
    facts = (ROOT / _BRIDGE / "selectors_slots_settings.mm").read_text()
    calls = (ROOT / _BRIDGE / "call_guest.mm").read_text()
    made = (ROOT / _BRIDGE / "standins_runtime_objects.mm").read_text()
    program = (_DEVICE_DRIVER
               .replace("//@@DEVICE@@", "int g_device_lies = -1;\n"
                        "void noteTheDeviceWasTurnedTo(int o) { g_told_device = o; g_device_lies = -1; }\n"
                        "int deviceOrientationTold() { return g_told_device; }\n")
               .replace("//@@SET@@", _cut(facts, "void noteTheDeviceWasSetTo(int device) {") +
                        _cut(facts, "int deviceToldAsItIs() {") + "bool (*g_device_set_hook)(int device) = nullptr;\n" +
                        "void setGuestDeviceSetHook(bool (*hook)(int device)) { g_device_set_hook = hook; }\n")
               .replace("//@@SETTER@@", _cut(facts, "bool setsTheDevice(void* receiver, const char* sent, long to) {"))
               .replace("//@@INVOKED@@", _cut(made, "- (BOOL)ios32SetsTheDevice:(id)target {"))
               .replace("//@@HOOKS@@", "".join(_cut(calls, head) for head in (
                   "static IMP uikitsOwn(", "static void putInPlace(", "static bool theGuestSetsItsDevice(int device) {",
                   "static void installTheDevicesOrientation(void) {")))
               .replace("//@@GUEST@@", _cut(runtime, "bool onGuestSetsItsDevice(int device) {")))
    phone = _phone("device_told_iphone5_ios9.txt")

    # There -didRotate comes when the turn's animation is over, after the call has returned, and here inside it.
    def ordered(answer: str) -> list[str]:
        return [one for one in answer.split("; ") if not one.startswith(("didRotate", "later"))]

    for sdk in ("4.3", "6.1", "8.0"):
        why, lines = _catalyst_run(program, "device", (sdk,))
        check(f"linked against {sdk}: the parts build and run", why, "")
        said = dict(lines)
        theirs = {what: ordered(answer) for (s, what), answer in phone.items() if s == sdk}
        if sdk != "4.3":
            # From iOS 6 the phone's bar went to an orientation that was refused, without the app: not followed.
            for what in ("key 3, refused", "allowed since, and asked again"):
                theirs[what] = ordered(phone["4.3", what])
        check("...everything it does, in the phone's words",
              {what: ordered(said.get(what, "")) for what in theirs}, theirs)
        check("...each controller is told where it was turned from",
              [one for what in theirs for one in said[what].split("; ") if one.startswith("didRotate")],
              [one for (s, _), answer in phone.items() if s == sdk for one in answer.split("; ")
               if one.startswith("didRotate")])
        check("...the host follows each turn, and nothing else", said.get("the host was asked to follow"),
              "3 4 1 3 1 4 3 1")
        check("...the setter is the device's own alone",
              said.get("another's method of the name, or another of the device's"), "0 0 0 0 0")
        check("...without a running app, or before its launch is over, UIKit's own is asked and a set one is kept",
              (said.get("no app runs"), said.get("before the launch is over")),
              ("UIKit's 1", "UIKit's 2, kept 4, told 1, device 1"))
        check("...on the main thread, whoever sets it", said.get("from another thread"), "told 1 at the call, 4 after")
        check("...a turn of the device ends what it was set to, and other keys are UIKit's",
              (said.get("the device turned after it was set to lie flat"), said.get("another key")), ("4", "1"))
    # A send of it, one by name, whose third word is the orientation and no object, and one by an NSInvocation.
    direct, performed = ((ROOT / _BRIDGE / f"msgsend_body_{n}.mm").read_text() for n in (3, 8))
    direct = direct[direct.index("// The device set by its own setter."):]
    performed = performed[performed.index("// -performSelector: would do nothing but turn round"):]
    check("the bridge asks it of each way the setter is sent, before UIKit has the send",
          (_in_order(direct, 'if (embedded_ && !super && !stret && strcmp(sel_name, "setOrientation:") == 0) {',
                     "set = setsTheDevice((void*)receiver, sel_name, static_cast<int32_t>(cpu.r[2]));", "returnToGuest(interpreter, 0);"),
           _in_order(performed, '!strcmp(sel_name, "performSelector:withObject:") ||',
                     'if (embedded_ && target && types.size() >= 4 && !strcmp(sel_getName(target), "setOrientation:")) {',
                     "set = setsTheDevice((void*)receiver, sel_getName(target), static_cast<int32_t>(cpu.r[3]));",
                     "returnToGuest(interpreter, 0);"),
           '\n        "setOrientation:",\n' in facts,
           _in_order(made, "- (void)invoke {\n    if ([self ios32SetsTheDevice:self.target]) return;",
                     "- (void)invokeWithTarget:(id)target {\n    if ([self ios32SetsTheDevice:target]) return;")), (True,) * 4)
    turn = _cut(runtime, "static void turnWithTheDevice(int to, int before, uint64_t session, int tries) {")
    check("the turn is made with the scene still the other way, and hears nothing of a device that was there already",
          _in_order(turn, "if (ios32::sceneInterfaceOrientation() != to && g_turned_by_the_guest != to) return;",
                    "if (g_turned_by_the_guest == to && ios32::deviceToldAsItIs() == to)",
                    "ios32::TurnStep::kDeviceNotification"), True)
    launch = _cut(runtime, "+ (void)turnWithTheDeviceAtTheLaunch {")
    check("what was set before the launch's end is done at it, in the place of the way the device is held",
          _in_order(launch, "g_following_the_device = true;", "if (const int set = g_device_set_in_the_launch) {",
                    "g_launch_turn = 0;", "onGuestSetsItsDevice(set);\n        return;", "if (!g_launch_turn) return;"), True)
    check("the hooks are UIKit's while a guest may run, and what the device is told to be is what an app reads",
          ("\n        installTheDevicesOrientation();\n" in _cut(calls, "static void installEraUIKitDefaults(void) {"),
           "setGuestDeviceSetHook(onGuestSetsItsDevice);" in runtime,
           "(UIDeviceOrientation)deviceToldAsItIs()" in (ROOT / _BRIDGE / "msgsend_body_3.mm").read_text()), (True,) * 3)
    telling = _cut((ROOT / _BRIDGE / "run_loop_chrome.mm").read_text(), "void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {")
    check("a controller waiting to be told which way up it is hears nothing of one it was turned to meanwhile",
          _in_order(telling, "const long want = hostInterfaceOrientation();",
                    "const bool heard = self_->controllerTurnedTo((const void*)vc, want);",
                    "if (heard && !came_again) return;",
                    "@selector(willRotateToInterfaceOrientation:duration:), want, 0.0"), True)


_HELD_SWIFT = """// Written by tests/checks/turns.py, check_the_host_stays_where_the_app_turned_itself.
import UIKit
enum HostFollow {
@@MEMBER@@
}
func say(_ what: String, _ itself: (to: Int, held: Int)?, _ told: Int, _ held: Int) {
    let m = HostFollow.mask(turnedItself: itself, told: told, held: held)
    print(what, "|", m.map { String($0.rawValue) } ?? "the rule's")
}
say("not turned", nil, 3, 1)
say("held as it was", (3, 1), 3, 1)
say("laid flat", (3, 1), 3, 5)
say("not known", (3, 1), 3, 0)
say("the device turned to it", (3, 1), 3, 3)
say("the device turned to another", (3, 1), 3, 4)
say("the app is told another", (3, 1), 1, 1)
"""


@tier("mac")
def check_the_host_stays_where_the_app_turned_itself() -> None:
    """The host's scene is turned with an app that turned itself, and kept there until the device is held another way."""
    print("\nthe host stays where the app turned itself")
    source = read_source("ios32/Ios32App.swift")
    member = _swift_member(source, "    nonisolated static func mask(turnedItself: (to: Int, held: Int)?, told: Int, held: Int) "
                                   "-> UIInterfaceOrientationMask? {")
    error, said = _run_swift_on_catalyst(_HELD_SWIFT.replace("@@MEMBER@@", member))
    check("the member builds and runs", error, "")
    check("one orientation while the device is held as it was", said, {
        "not turned": "the rule's", "held as it was": "8", "laid flat": "8", "not known": "8",
        "the device turned to it": "the rule's", "the device turned to another": "the rule's",
        "the app is told another": "the rule's"})
    follow = source[source.index("enum HostFollow {"):]
    check("the scene is asked for it, the device watched for as long as the app is followed, and both forgotten at its end",
          (_in_order(follow, "static func guestSetItsDevice(to: Int) {", "turnedItself = held == to ? nil : (to, held)",
                     "HostTurnWait.turn(to:"),
           _in_order(follow, "static func begin(", "watchTheDevice()", "Ios32Runtime.turnWithTheDeviceAtTheLaunch()"),
           _in_order(follow, "static func end() {", "turnedItself = nil", "NotificationCenter.default.removeObserver(watch)",
                     "endGeneratingDeviceOrientationNotifications()"),
           "Ios32Runtime.setDeviceSetHandler { to in" in read_source("ios32/LauncherModel.swift")),
          (True,) * 4)


_FIRST_ON_THE_SCREEN_DRIVER = r"""// Written by tests/checks/turns.py, check_the_first_controller_decides_where_the_app_says_it_is_upright.
#import <UIKit/UIKit.h>
#include <stdlib.h>
#include <string>
// The program has no window of its own; a plain view stands for one.
@interface PlainWindow : UIView
@end
@implementation PlainWindow
@end
#define UIWindow PlainWindow
#define logf(...) ((void)0)
@interface Page : UIViewController
@end
@implementation Page
@end

static int g_takes, g_bar, g_busy_at;      // what the controller accepts, the bar, the question nobody answers
static bool g_level;                       // a view the turn is not made on here: no GL in it
static NSMutableString* g_said;
static uint64_t g_session_number = 1;
static bool g_rotation_unanswered = false;

struct ObjCBridge {
    uint64_t mainDeclinedCalls() { return 0; }
    void tellControllerAsItsViewGoesIntoItsWindow(void*) { [g_said appendString:@" told"]; }
};
struct GuestTurn {
    GuestTurn(ObjCBridge&, double) {}
    bool held() { return true; }
};
struct App { NSString* directory; };
struct Session { ObjCBridge* bridge; App app; };
static ObjCBridge g_bridge;
static Session g_one = {&g_bridge, {@"/app"}};
static Session* g_session = &g_one;
static bool guestLinkedBefore(NSString*, double) { return true; }
static bool theGuestAnswersForItsTurn(ObjCBridge*, UIViewController*) { return true; }
static BOOL askGuestController(UIViewController*, SEL, long o) {
    [g_said appendFormat:@" %ld?", o];
    if (o == g_busy_at) { g_rotation_unanswered = true; return NO; }
    return (g_takes >> o) & 1;
}
static void turnTheHostToTheOtherLandscape(UIViewController*, long now, long to) {
    [g_said appendFormat:@" host %ld to %ld", now, to];
}
static bool theTurnSetsItOutright(UIWindow*, UIView*) { return false; }
static bool guestViewRefusingTheTurn(UIViewController*) { return false; }
static void makeItTheWindowsOwnLevel(UIWindow*, UIViewController*) {}
static bool glViewOfAWindowTheLandscapeScreenTurns(UIWindow*, UIViewController*) { return !g_level; }
static void turnAWindowShownOnTheLandscapeScreen(UIWindow*) {}
namespace ios32 {
int hostInterfaceOrientation() { return g_bar; }
//@@RULE@@
}
//@@CUT@@

static void at(const char* what, int bar, int takes, int busy_at = 0, bool level = false) {
    ++g_session_number;
    g_bar = bar, g_takes = takes, g_busy_at = busy_at, g_level = level;
    g_said = [NSMutableString string];
    UIWindow* const w = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    UIViewController* const vc = [Page new];
    vc.view = [[UIView alloc] initWithFrame:w.bounds];
    turnTheFirstControllerOfTheLandscapeScreen(w, vc);
    if (g_rotation_unanswered) [g_said appendString:@" the mark is left"];
    g_rotation_unanswered = false;
    if (busy_at) {
        [g_said appendString:@" |"];
        g_busy_at = 0;
    } else {
        [g_said appendString:@";"];
    }
    // The next controller of the session, or the same once more.
    turnTheFirstControllerOfTheLandscapeScreen(w, vc);
    printf("%s:%s\n", what, g_said.UTF8String);
}

int main() {
    @autoreleasepool {
        at("across, takes it", 4, 1 << 4);
        at("across, takes the other", 4, 1 << 3);
        at("across the other way, takes the first", 3, 1 << 4);
        at("across, takes portrait too", 4, 1 << 4 | 1 << 1);
        at("upright, takes one landscape", 1, 1 << 3);
        at("upright, takes both", 1, 1 << 3 | 1 << 4);
        at("upright, draws without GL", 1, 1 << 4, 0, true);
        at("upright, takes portrait", 1, 1 << 1 | 1 << 4);
        at("upright, takes it upside down", 1, 1 << 2 | 1 << 4);
        at("upright, takes nothing", 1, 0);
        at("upright, nobody answers", 1, 1 << 4, 4);
    }
    return 0;
}
"""


@tier("mac")
def check_the_first_controller_decides_where_the_app_says_it_is_upright() -> None:
    """An app on the landscape screen that stands upright is turned for a first controller that refuses portrait.

    The bar said where the asking began and the controller where the view and the
    bar went: on an iPhone 5 an app whose plist names LandscapeLeft, and which sets
    the bar to portrait before it puts its first controller's view in, has the
    controller asked for portrait, then for the landscapes, and is in LandscapeLeft
    as the view is in (fw.asked.said). Such a game, and one whose plist names
    nothing and whose nib is landscape, lay small across an upright screen here.
    """
    print("\nthe first controller decides where the app says it is upright")
    runtime, rotation, rules = (read_source(p) for p in (
        "core/host/guest_runtime.mm", "core/host/guest_runtime/runtime_rotation.mm", _BRIDGE + "call_guest.mm"))
    cut = "\n".join((
        _cut(rotation, "static long otherLandscapeARefusalIsHeldIn(UIViewController* vc, SEL asks, long now) {"),
        _cut(rotation, "static long landscapeOfAControllerThatRefusesPortrait(UIViewController* vc, SEL asks) {"),
        _cut(runtime, "static void turnTheFirstControllerOfTheLandscapeScreen(UIWindow* w, UIViewController* vc) {")))
    error, said = _catalyst_run(_FIRST_ON_THE_SCREEN_DRIVER.replace("//@@CUT@@", cut).replace(
        "//@@RULE@@", _cut(rules, "long landscapeARefusingControllerIsHeldIn(long named, bool accepts_other,")),
        "first_on_the_screen")
    check("the parts build and run", error, "")
    check("asked by where the bar is, turned to what it takes, and once a session", dict(said), {
        "across, takes it": "4? 1? told;",
        "across, takes the other": "4? 3? 1? 2? host 4 to 3 told;",
        "across the other way, takes the first": "3? 4? 1? 2? host 3 to 4 told;",
        "across, takes portrait too": "4? 1?;",
        "upright, takes one landscape": "1? 2? 4? 3? host 1 to 3 told;",
        "upright, takes both": "1? 2? 4? host 1 to 4 told;",
        "upright, draws without GL": "1? 2? 4? host 1 to 4;",
        "upright, takes portrait": "1?;",
        "upright, takes it upside down": "1? 2?;",
        "upright, takes nothing": "1? 2? 4? 3?;",
        "upright, nobody answers": "1? 2? 4? 3? | 1? 2? 4? host 1 to 4 told"})
    turn = _cut(rotation, "static void turnTheHostToTheOtherLandscape(UIViewController* vc, long now, long held_in) {")
    check("the bar is where the app was turned, over the app's own word before it",
          "if (ios32::theGuestsWordStands()) ios32::noteTheGuestWasTurnedTo((int)held_in);" in turn, True)


_GIVEN_BACK_LATER_DRIVER = r"""// Written by tests/checks/turns.py, check_a_view_out_of_its_window_is_owed_its_shape.
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>
#include <atomic>
#include <cstdio>

namespace ios32 {
struct GlLock { GlLock() {} ~GlLock() {} };
int hostInterfaceOrientation() { return 3; }
void aViewHasATurnOfOurs(void*, int) {}
}  // namespace ios32
struct State {
    const void* turn_layer = nullptr;
    bool turn_undone = true;
    int turned_w = 768, turned_h = 1024;
    std::atomic<bool> restorage_owed{false};
};
static State& S() { static State one; return one; }
//@@CUT@@
@interface Drawn : UIView
@end
@implementation Drawn
+ (Class)layerClass { return CAMetalLayer.class; }
@end

static void say(const char* what, UIView* v, CAMetalLayer* layer) {
    State& s = S();
    printf("%s: %s, the turn %s, %dx%d, %.0fx%.0f\n", what, owedItsShape(layer) ? "owed" : "not owed",
           s.turn_undone ? "undone" : "looked at", s.turned_w, s.turned_h, v.bounds.size.width, v.bounds.size.height);
}

int main() {
    @autoreleasepool {
        UIView* window = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 1024, 768)];
        Drawn* v = [[Drawn alloc] initWithFrame:window.bounds];
        CAMetalLayer* layer = (CAMetalLayer*)v.layer;
        [layer setValue:@(CGSizeMake(768, 1024)) forKey:@"ios32TurnedFrom"];
        S().turn_layer = layer;
        undoTheTurn(layer);
        say("out of its window", v, layer);
        // The next present counts again, and has seen enough.
        [window addSubview:v];
        S().turn_undone = true;
        undoTheTurn(layer);
        say("put back", v, layer);
        // A present that comes late, the shape given back in the meantime.
        undoTheTurn(layer);
        say("once more", v, layer);
        // And one of a layer that is no longer the one drawn into.
        Drawn* other = [[Drawn alloc] initWithFrame:window.bounds];
        [other.layer setValue:@(CGSizeMake(768, 1024)) forKey:@"ios32EraTurnedFrom"];
        undoTheTurn((CAMetalLayer*)other.layer);
        say("another layer's", other, (CAMetalLayer*)other.layer);
    }
    return 0;
}
"""


@tier("mac")
def check_a_view_out_of_its_window_is_owed_its_shape() -> None:
    """A GL view that is out of its window as its turn is to be undone gets its shape when it is put back.

    A game for the iPad draws upright into a 768x1024 surface, a quarter round. It
    puts the view into its window, draws a frame, and shows its map in the place of
    it. Half a second later the view was in nothing, was given nothing and was
    never looked at again, and the game was played on its side.
    """
    print("\na view out of its window is owed its shape")
    gl = read_source("core/src/metal_gl.mm")
    cut = "\n".join(_cut(gl, head) for head in (
        "static NSValue* owedItsShape(CAMetalLayer* layer) {",
        "static bool giveAViewItsShapeBack(CAMetalLayer* layer) {",
        "static void undoTheTurn(CAMetalLayer* layer) {"))
    error, said = _catalyst_run(_GIVEN_BACK_LATER_DRIVER.replace("//@@CUT@@", cut), "given_back_later")
    check("the parts build and run", error, "")
    check("out of its window it is owed and looked at again, and in it the shape is given once", dict(said), {
        "out of its window": "owed, the turn looked at, 0x0, 1024x768",
        "put back": "not owed, the turn undone, 0x0, 768x1024",
        "once more": "not owed, the turn undone, 0x0, 768x1024",
        "another layer's": "owed, the turn undone, 0x0, 1024x768"})

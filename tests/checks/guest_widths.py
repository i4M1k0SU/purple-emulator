"""The guest's widths of framework methods: the table read out of the SDK's
headers by class, and every method in it sent through the bridge to a
recording stand-in and held to it."""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
from pathlib import Path

from tests.checks.objc_classes import _class_image
from tests.harness import M32RUN, PRIMARY_IMAGE, check, read_source
from tests.harness import tier  # noqa: E402

TABLE = "core/include/ios32/guest_widths.h"

# The methods the width audit of 2026-12-16 found read at the wrong width,
# with the class each is declared on, and the guest's own encoding of each as
# clang gives it for armv7 -- the return, self, _cmd, then the arguments.
#
#   1. two widths in one declaration: a double and a CGFloat, or a long long
#      and an NSInteger, which one yes or no a selector could not say;
#   2. one selector, two widths in two classes;
#   3. a pointer to a real long long, read as an NSInteger *;
#   6. an NS_OPTIONS of uint64_t, which the lists did not take for a long long;
#   8. a struct with no name, or with real 64-bit fields;
#   9. frameworks the lists were not read from, the last two of them not by the
#      table either until later;
# and the two pointers to a real double 3253c9cd gave the guest's own eight
# bytes, which the table now answers for.
AUDITED = [
    # 1
    ("UIView", True,
     "animateWithDuration:delay:usingSpringWithDamping:initialSpringVelocity:options:animations:completion:",
     "v@:ddffI@?@?"),
    ("SKAction", True, "moveByX:y:duration:", "@@:ffd"),
    ("SKAction", True, "fadeAlphaTo:duration:", "@@:fd"),
    ("MKMapCamera", True, "cameraLookingAtCenterCoordinate:fromDistance:pitch:heading:",
     "@@:{CLLocationCoordinate2D=dd}dfd"),
    ("UIViewPropertyAnimator", False, "initWithDuration:dampingRatio:animations:", "@@:df@?"),
    ("NSByteCountFormatter", True, "stringFromByteCount:countStyle:", "@@:qi"),
    # 2
    ("NSLayoutConstraint", False, "constant", "f@:"),
    ("NSUnitConverterLinear", False, "constant", "d@:"),
    ("SKNode", False, "speed", "f@:"),
    ("CLLocation", False, "speed", "d@:"),
    ("UIAttachmentBehavior", False, "frequency", "f@:"),
    ("MKMapCamera", False, "pitch", "f@:"),
    ("CMAttitude", False, "pitch", "d@:"),
    ("UIPercentDrivenInteractiveTransition", False, "duration", "f@:"),
    ("SCNLight", False, "zNear", "f@:"),
    ("SCNCamera", False, "zNear", "d@:"),
    ("GKScore", False, "value", "q@:"),
    ("GKLeaderboardScore", False, "value", "i@:"),
    ("AVAudioFile", False, "length", "q@:"),
    ("CADisplayLink", False, "frameInterval", "i@:"),
    ("MDLAsset", False, "frameInterval", "d@:"),
    # 3
    ("NSScanner", False, "scanLongLong:", "c@:^q"),
    ("NSScanner", False, "scanUnsignedLongLong:", "c@:^Q"),
    ("NSScanner", False, "scanHexLongLong:", "c@:^Q"),
    ("NSFileHandle", False, "getOffset:error:", "c@:^Q^@"),
    ("NSFileHandle", False, "seekToEndReturningOffset:error:", "c@:^Q^@"),
    # 6
    ("NSTextCheckingResult", False, "resultType", "Q@:"),
    ("NSProcessInfo", False, "beginActivityWithOptions:reason:", "@@:Q@"),
    ("NSProcessInfo", False, "performActivityWithOptions:reason:usingBlock:", "v@:Q@@?"),
    # 8
    ("MKTileOverlay", False, "loadTileAtPath:result:", "v@:{?=iiif}@?"),
    ("MKTileOverlay", False, "URLForTilePath:", "@@:{?=iiif}"),
    ("UIAttachmentBehavior", False, "attachmentRange", "{?=ff}@:"),
    ("UIAttachmentBehavior", False, "setAttachmentRange:", "v@:{?=ff}"),
    ("AVAudioTime", False, "initWithAudioTimeStamp:sampleRate:",
     "@@:r^{AudioTimeStamp=dQdQ{SMPTETime=ssILLssss}LI}d"),
    ("AVAudioTime", False, "audioTimeStamp",
     "{AudioTimeStamp=dQdQ{SMPTETime=ssILLssss}LI}@:"),
    # 9
    ("JSValue", False, "toDouble", "d@:"),
    ("JSValue", True, "valueWithDouble:inContext:", "@@:d@"),
    ("WKWebView", False, "estimatedProgress", "d@:"),
    ("EKAlarm", True, "alarmWithRelativeOffset:", "@@:d"),
    ("NSManagedObjectContext", False, "stalenessInterval", "d@:"),
    ("MCNearbyServiceBrowser", False, "invitePeer:toSession:withContext:timeout:", "v@:@@@d"),
    ("UNTimeIntervalNotificationTrigger", True, "triggerWithTimeInterval:repeats:", "@@:dc"),
    ("LAContext", False, "touchIDAuthenticationAllowableReuseDuration", "d@:"),
    ("HKQuantity", False, "doubleValueForUnit:", "d@:@"),
    # 3253c9cd
    ("NSScanner", False, "scanDouble:", "c@:^d"),
    ("NSCalendar", False, "rangeOfUnit:startDate:interval:forDate:", "c@:I^@^d@"),
]


def _label(cls: str, meta: bool, sel: str) -> str:
    return f"{'+' if meta else '-'}[{cls or '*'} {sel}]"


def guest_widths_table() -> list[tuple[str, str, bool, str, str]]:
    """The generated table's rows: selector, class ("" for the selector's own
    answer), class method, this side's encoding, the guest's."""
    src = read_source(TABLE)
    return [(sel, cls, meta == "true", host, guest) for sel, cls, meta, host, guest in
            re.findall(r'^    \{"([^"]*)", "([^"]*)", (true|false), "([^"]*)", "([^"]*)"\},$',
                       src, re.M)]


# The classes SpriteKit hands out in place of the ones its headers name,
# which descend from none of them, and the name each is asked by; the
# bridge's own table of them is encodings.mm's standsInFor.
STANDS_IN_FOR = {
    "PKPhysicsWorld": "SKPhysicsWorld",
    "PKPhysicsBody": "SKPhysicsBody",
    "PKPhysicsJoint": "SKPhysicsJoint",
    "PKPhysicsJointDistance": "SKPhysicsJointSpring",
    "PKPhysicsJointRevolute": "SKPhysicsJointPin",
    "PKPhysicsJointWeld": "SKPhysicsJointFixed",
    "PKPhysicsJointPrismatic": "SKPhysicsJointSliding",
    "PKPhysicsJointRope": "SKPhysicsJointLimit",
    "PKPhysicsContact": "SKPhysicsContact",
}

# Receivers no header names, sent a selector two classes declare at two
# widths: what each must be answered as -- the protocol's answer for UIKit's
# transition context, the narrow one for PhysicsKit's classes. The rows of a
# class no table names are the selector's own (label "*").
OUTSIDE_THE_TABLE = {
    "-[* percentComplete]": "f@:",
    "-[* speed]": "f@:",
    "-[* frequency]": "f@:",
    "-[* setFrequency:]": "v@:f",
    "-[PKPhysicsWorld speed]": "f@:",
    "-[PKPhysicsJointDistance frequency]": "f@:",
    "-[PKPhysicsJointDistance setFrequency:]": "v@:f",
}

# The rows the probe does not send, and why: a union, an array or a vector
# it does not lay out, and CloudKit's events, which refuse a class below
# them in +initialize.
NOT_TAKEN = {
    "-[* boundingBoxAtTime:]", "-[MDLAsset boundingBoxAtTime:]", "-[MDLObject boundingBoxAtTime:]",
    "-[* doubleQuaternionAtTime:]", "-[MDLAnimatedQuaternion doubleQuaternionAtTime:]",
    "-[* floatQuaternionAtTime:]", "-[MDLAnimatedQuaternion floatQuaternionAtTime:]",
    "-[GLKEffectPropertyLight position]",
    "-[* sendMIDIEventList:]", "-[AVAudioUnitMIDIInstrument sendMIDIEventList:]",
    "-[* setDoubleQuaternion:atTime:]", "-[MDLAnimatedQuaternion setDoubleQuaternion:atTime:]",
    "-[* setFloatQuaternion:atTime:]", "-[MDLAnimatedQuaternion setFloatQuaternion:atTime:]",
    "-[CKSyncEngineDidFetchChangesEvent context]", "-[CKSyncEngineDidSendChangesEvent context]",
    "-[CKSyncEngineWillFetchChangesEvent context]", "-[CKSyncEngineWillSendChangesEvent context]",
}

# The rows the bridge answers before the send, as iOS 9's session would, so
# that the method is never reached: AVAudioSession's own rates and the I/O
# buffer it prefers (msgsend_body_7.mm; docs/audio.md).
ANSWERED_BEFORE_THE_SEND = {
    "-[AVAudioSession IOBufferDuration]", "-[AVAudioSession preferredIOBufferDuration]",
    "-[AVAudioSession setPreferredIOBufferDuration:error:]",
    "-[AVAudioSession currentHardwareSampleRate]", "-[AVAudioSession preferredHardwareSampleRate]",
    "-[AVAudioSession preferredSampleRate]", "-[AVAudioSession sampleRate]",
    "-[AVAudioSession setPreferredHardwareSampleRate:error:]",
    "-[AVAudioSession setPreferredSampleRate:error:]",
}


def guest_widths_cases(rows) -> str:
    """Every row of the table as a line of m32run --guestwidths: each class's
    declaration, and the selector's own answer where no root class's
    declaration would be found first by a class below NSObject; and each row
    of an SK class a PhysicsKit class stands in for, under the PK name."""
    rooted = {(sel, meta) for sel, cls, meta, _h, _g in rows if cls == "NSObject"}
    lines = []
    for sel, cls, meta, host, guest in rows:
        if not cls and (sel, meta) in rooted:
            continue
        lines.append(f"{cls}\t{'+' if meta else '-'}\t{sel}\t{host}\t{guest}")
    for pk, sk in sorted(STANDS_IN_FOR.items()):
        for sel, cls, meta, host, guest in rows:
            if cls == sk:
                lines.append(f"{pk}\t{'+' if meta else '-'}\t{sel}\t{host}\t{guest}")
    return "\n".join(lines) + "\n"


def run_guest_widths(cases: str, **env: str) -> tuple[dict[str, str], str]:
    """What m32run --guestwidths said of each method, by label -- "ok",
    "FAIL: why", "declined: why", "unreached: ...", "skip: why" -- and the
    count line."""
    with tempfile.TemporaryDirectory() as td:
        path = Path(td) / "cases.tsv"
        path.write_text(cases)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--guestwidths", str(path)],
                           capture_output=True, text=True, timeout=1200,
                           env={**os.environ, "IOS32_TRACE": "0", **env})
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    said = {}
    for m in re.finditer(r"^  (ok|FAIL|declined|unreached|skip) ([-+]\[[^\]]*\])(?:: (.*))?$",
                         out, re.M):
        said[m.group(2)] = m.group(1) if not m.group(3) else f"{m.group(1)}: {m.group(3)}"
    count = re.search(r"^  methods: .*$", out, re.M)
    # And the two parts before the rows: a guest's method called from this
    # side, and one Method sent to two of the table's classes in turn.
    for m in re.finditer(r"^  (guest method|one Method) (ok|FAIL)\b(.*)$", out, re.M):
        said[f"{m.group(1)}{m.group(3)}"] = m.group(2)
    return said, count.group(0).strip() if count else out[-2000:]


@tier("anywhere")
def check_the_guests_widths_are_read_from_the_headers_by_class() -> None:
    """The table says each framework method's guest encoding, by the class
    that declares it.

    The bridge read a `d` as a CGFloat and a `q` as an NSInteger unless the
    selector was on one of five lists, each one yes or no for every argument
    of the selector in every class. tools/generate_guest_widths.py reads the
    same headers as the guest and as this side and asks clang for each
    parameter's and each return's @encode on both: the table has every
    declaration of every selector the reading without it gets wrong
    somewhere, by class, and the selector's own answer: where the classes
    disagree, the protocols' where they agree and the narrow one else.
    """
    print("\nthe guest's widths are read from the headers by class")
    gen = read_source("tools/generate_guest_widths.py")
    check("the generator reads the frameworks the lists were not read from",
          [h for h in ("<JavaScriptCore/JavaScriptCore.h>", "<WebKit/WebKit.h>",
                       "<EventKit/EventKit.h>", "<CoreData/CoreData.h>",
                       "<MultipeerConnectivity/MultipeerConnectivity.h>",
                       "<UserNotifications/UserNotifications.h>",
                       "<SpriteKit/SpriteKit.h>", "<SceneKit/SceneKit.h>")
           if f'"{h}",' not in gen], [])
    check("...as the guest and as this side, by clang's @encode",
          ('TARGET_GUEST = "armv7-apple-ios10.0"' in gen,
           'TARGET_HOST = "arm64-apple-ios13.0"' in gen, "@encode(" in gen), (True, True, True))
    rows = guest_widths_table()
    by = {(cls, meta, sel): guest for sel, cls, meta, _h, guest in rows}
    check("the audited methods are in the table with the guest's own encodings",
          [(_label(cls, meta, sel), by.get((cls, meta, sel)))
           for cls, meta, sel, guest in AUDITED if by.get((cls, meta, sel)) != guest], [])
    # Every selector has its own answer, for a receiver none of whose classes
    # declares it: where two classes disagree, the protocols' answer where
    # they agree on one -- UIKit's transition context is the protocol's --
    # and else the narrow one, which PhysicsKit's private classes are.
    own = {sel: guest for sel, cls, _m, _h, guest in rows if not cls}
    check("every selector in the table has its own answer",
          sorted({sel for sel, *_ in rows} - set(own)), [])
    check("...the protocols' where the classes disagree and the protocols agree",
          own.get("percentComplete"), "f@:")
    check("...and else the narrow one",
          (own.get("constant"), own.get("speed"), own.get("length"), own.get("frequency"),
           own.get("setFrequency:")), ("f@:", "f@:", "I@:", "f@:", "v@:f"))
    check("...and argument by argument where they agree",
          own.get("animateWithDuration:delay:usingSpringWithDamping:initialSpringVelocity:"
                  "options:animations:completion:"), "v@:ddffI@?@?")


@tier("local")
def check_each_framework_method_arrives_at_the_guests_width() -> None:
    """Every method the table has, sent as the guest sends it, arrives at
    this side's width and comes back at the guest's.

    m32run --guestwidths makes, for each row, a class below one of the
    declaring class's name whose method records what arrived, writes known
    bits through each pointer to a number or a struct, and answers known
    bits; each argument is the guest's own value in its own width, and each
    pointer leads to a slot with eight bytes of 0xA5 either side. A method
    is right when each argument arrived as the guest's value converted to
    this side's type, each slot holds the written value in the guest's type
    with its fences whole, and the answer is in the guest's type. Every row
    is sent but a known few the probe does not lay out, and reaches its
    method but the few the bridge answers before the send; the rows of classes no
    header names are answered as the protocol says, or narrow. Before the
    rows, a guest's method with a function pointer, a double, a float, a long
    long and an int is called from this side through its trampoline, and one
    Method is sent to a CGFloat's class of the table and a double's in turn.
    The audited rows with IOS32_WIDTHS_BY_SELECTOR=1, the five lists by
    selector as before, are wrong where 4c3431a5's bridge read them wrong.
    """
    print("\neach framework method arrives at the guest's width")
    if not PRIMARY_IMAGE.exists() or not M32RUN.exists():
        print("  (no image or no m32run; skipped)")
        return
    rows = guest_widths_table()
    said, count = run_guest_widths(guest_widths_cases(rows))
    print(f"  {count}")
    check("no method is read at the wrong width",
          sorted(f"{k} {v}" for k, v in said.items() if v.startswith("FAIL")), [])
    check("every audited method is right",
          [(_label(cls, meta, sel), said.get(_label(cls, meta, sel)))
           for cls, meta, sel, _g in AUDITED if said.get(_label(cls, meta, sel)) != "ok"], [])
    check("every row is sent and reaches the method, but the known few not taken "
          "and those the bridge answers before the send",
          (sorted(k for k, v in said.items() if v.startswith(("declined", "unreached"))),
           sorted(k for k, v in said.items() if v.startswith("skip"))),
          (sorted(ANSWERED_BEFORE_THE_SEND), sorted(NOT_TAKEN)))
    check("a receiver no header names is answered as the protocol says, or narrow",
          [(k, said.get(k)) for k in sorted(OUTSIDE_THE_TABLE) if said.get(k) != "ok"], [])
    # A guest's method a framework calls, spelled v36@0:4^?8d12f20q24i32:
    # what its trampoline put in r2, r3 and on the stack.
    check("a guest's method is called with its function pointer, double, float, long long "
          "and int where it reads them",
          [k for k, v in said.items() if k.startswith("guest method")],
          ["guest method: r2..r3 and the stack held 00000000 55555555 40b00095 40300000 "
           "b0a09080 f0e0d0c0 ffffffb3"])
    check("...as it says it read them",
          [v for k, v in said.items() if k.startswith("guest method")], ["ok"])
    one = sorted(k for k in said if k.startswith("one Method"))
    check("one Method sent to a CGFloat's class and a double's in turn answers each its own way",
          (len(one), [said[k] for k in one]), (4, ["ok"] * 4))
    # The audited rows again, read by the lists alone.
    audited = {(cls, meta, sel) for cls, meta, sel, _g in AUDITED}
    before, before_count = run_guest_widths(
        guest_widths_cases([r for r in rows if (r[1], r[2], r[0]) in audited]),
        IOS32_WIDTHS_BY_SELECTOR="1")
    print(f"  the audited methods with IOS32_WIDTHS_BY_SELECTOR=1: {before_count}")
    check("with the lists by selector, the audited methods 4c3431a5 read wrong are wrong again",
          sorted(label for label, said in before.items()
                 if label[:2] in ("-[", "+[") and said.startswith("FAIL")),
          sorted(BEFORE_WRONG))
    # And the one Method, which the lists answer by the selector: the CGFloat's
    # class is handed the double's two words, sends 1 and 3.
    check("...and the one Method answers the CGFloat's class as the double's class",
          [said for label, said in before.items() if label.startswith("one Method")],
          ["FAIL", "ok", "FAIL", "ok"])


# The audited methods 4c3431a5's bridge read at the wrong width, as the same
# probe built against it said, line for line what it says of
# IOS32_WIDTHS_BY_SELECTOR=1. The rest of AUDITED it read right: the double's
# side of a selector two classes declare at two widths, which the lists
# answered as the double for both, an NSInteger answered in r0 and r1 where
# the guest reads r0, and the two pointers to a real double of 3253c9cd.
BEFORE_WRONG = {
    "+[UIView animateWithDuration:delay:usingSpringWithDamping:initialSpringVelocity:options:animations:completion:]",
    "+[SKAction moveByX:y:duration:]",
    "+[SKAction fadeAlphaTo:duration:]",
    "+[MKMapCamera cameraLookingAtCenterCoordinate:fromDistance:pitch:heading:]",
    "-[UIViewPropertyAnimator initWithDuration:dampingRatio:animations:]",
    "+[NSByteCountFormatter stringFromByteCount:countStyle:]",
    "-[NSLayoutConstraint constant]",
    "-[SKNode speed]",
    "-[UIAttachmentBehavior frequency]",
    "-[MKMapCamera pitch]",
    "-[UIPercentDrivenInteractiveTransition duration]",
    "-[SCNLight zNear]",
    "-[NSScanner scanLongLong:]",
    "-[NSScanner scanUnsignedLongLong:]",
    "-[NSScanner scanHexLongLong:]",
    "-[NSFileHandle getOffset:error:]",
    "-[NSFileHandle seekToEndReturningOffset:error:]",
    "-[NSTextCheckingResult resultType]",
    "-[NSProcessInfo beginActivityWithOptions:reason:]",
    "-[NSProcessInfo performActivityWithOptions:reason:usingBlock:]",
    "-[MKTileOverlay loadTileAtPath:result:]",
    "-[MKTileOverlay URLForTilePath:]",
    "-[UIAttachmentBehavior attachmentRange]",
    "-[UIAttachmentBehavior setAttachmentRange:]",
    "-[AVAudioTime initWithAudioTimeStamp:sampleRate:]",
    "-[AVAudioTime audioTimeStamp]",
    "-[JSValue toDouble]",
    "+[JSValue valueWithDouble:inContext:]",
    "-[WKWebView estimatedProgress]",
    "+[EKAlarm alarmWithRelativeOffset:]",
    "-[NSManagedObjectContext stalenessInterval]",
    "-[MCNearbyServiceBrowser invitePeer:toSession:withContext:timeout:]",
    "+[UNTimeIntervalNotificationTrigger triggerWithTimeInterval:repeats:]",
    "-[LAContext touchIDAuthenticationAllowableReuseDuration]", "-[HKQuantity doubleValueForUnit:]",
}


@tier("anywhere")
def check_the_width_switch_is_named() -> None:
    """IOS32_WIDTHS_BY_SELECTOR=1 is what the bridge reads and what
    docs/debugging.md and docs/bridge.md say."""
    print("\nthe width switch is named")
    enc = read_source("core/src/bridge/objc_bridge/encodings.mm")
    check("the bridge reads IOS32_WIDTHS_BY_SELECTOR",
          'getenv("IOS32_WIDTHS_BY_SELECTOR")' in enc, True)
    check("docs/debugging.md and docs/bridge.md name it",
          ("IOS32_WIDTHS_BY_SELECTOR" in read_source("docs/debugging.md"),
           "IOS32_WIDTHS_BY_SELECTOR" in read_source("docs/bridge.md")), (True, True))


# A program of the guest's that puts a function of its own in a framework method's place, by each way there is, and says
# what each function was given and what the framework's own body kept. `the framework's call` is an invocation's, which
# sends as any framework does. A line is `say`, what it is of and the answers.
_SWIZZLES = """
typedef signed char BOOL;
typedef struct objc_method *Method;
typedef struct objc_object *id;
typedef void (*IMP)(void);
typedef struct { float x, y; } CGPoint;
typedef struct { SEL name; char *types; } Description;
extern int printf(const char *, ...), sprintf(char *, const char *, ...);
extern void free(void *);
extern id objc_msgSend(id, SEL, ...);
extern void objc_msgSend_stret(id, SEL, ...);
Method class_getInstanceMethod(Class, SEL);
BOOL class_addMethod(Class, SEL, IMP, const char *);
IMP class_replaceMethod(Class, SEL, IMP, const char *);
void *class_getProperty(Class, const char *);
void *objc_getProtocol(const char *);
Description protocol_getMethodDescription(void *, SEL, BOOL, BOOL);
const char *property_getAttributes(void *);
IMP method_getImplementation(Method);
IMP class_getMethodImplementation(Class, SEL);
IMP method_setImplementation(Method, IMP);
void method_exchangeImplementations(Method, Method);
const char *method_getTypeEncoding(Method);
char *method_copyArgumentType(Method, unsigned);
void method_getReturnType(Method, char *, unsigned long);
Description *method_getDescription(Method);
@interface NSObject { Class isa; }
+ (id)alloc;
+ (Class)class;
- (id)init;
- (Class)class;
- (id)methodSignatureForSelector:(SEL)sel;
@end
@interface NSProxy { Class isa; }
+ (id)alloc;
@end
@interface NSMethodSignature : NSObject
+ (id)signatureWithObjCTypes:(const char *)types;
- (const char *)methodReturnType;
- (const char *)getArgumentTypeAtIndex:(unsigned)at;
- (unsigned)numberOfArguments;
- (unsigned)methodReturnLength;
- (unsigned)frameLength;
@end
@interface NSInvocation : NSObject
+ (id)invocationWithMethodSignature:(id)signature;
- (void)setSelector:(SEL)sel;
- (void)setTarget:(id)target;
- (void)setArgument:(void *)from atIndex:(int)at;
- (void)getReturnValue:(void *)into;
- (void)invoke;
- (void)invokeWithTarget:(id)target;
@end
@interface NSString : NSObject
@end
@interface CALayer : NSObject
@property float cornerRadius;
@property double duration, timeOffset;
@property CGPoint anchorPoint;
@end
@interface CAShapeLayer : CALayer
@end
@interface NSProgress : NSObject
@property long long totalUnitCount;
@end
@interface NSOperationQueue : NSObject
@property int maxConcurrentOperationCount;
@end

// The log is a line to a printf, so a line is gathered first.
static char line[512];
static int long_;
#define ADD(...) (long_ += sprintf(line + long_, __VA_ARGS__))
static void say(void) {
    printf("say %s\\n", line);
    long_ = 0;
}

static void framework(id signature, id it, SEL sel, void *argument, void *answer) {
    NSInvocation *const inv = [NSInvocation invocationWithMethodSignature:signature];
    [inv setTarget:it];
    [inv setSelector:sel];
    if (argument) [inv setArgument:argument atIndex:2];
    [inv invoke];
    if (answer) [inv getReturnValue:answer];
}
static void saySignature(const char *of, NSMethodSignature *s) {
    ADD("%s %s", of, [s methodReturnType]);
    for (unsigned i = 0; i < [s numberOfArguments]; i++) ADD(" %s", [s getArgumentTypeAtIndex:i]);
    ADD(" %u %u", [s methodReturnLength], [s frameLength]);
    say();
}

#define METHOD(tag, T, Class_, get, set_, SEND)                                                               \\
    static T told_##tag;                                                                                      \\
    static int asked_##tag;                                                                                   \\
    static T (*wasGet_##tag)(id, SEL);                                                                        \\
    static void (*wasSet_##tag)(id, SEL, T);                                                                  \\
    static T get_##tag(id self, SEL _cmd) { asked_##tag++; return wasGet_##tag(self, _cmd); }                 \\
    static void put_##tag(id self, SEL _cmd, T v) { told_##tag = v; wasSet_##tag(self, _cmd, v); }            \\
    static T addedGet_##tag(id self, SEL _cmd) {                                                              \\
        asked_##tag++;                                                                                        \\
        return ((T(*)(id, SEL))SEND)(self, @selector(added_##tag));                                           \\
    }                                                                                                         \\
    static void addedPut_##tag(id self, SEL _cmd, T v) {                                                      \\
        told_##tag = v;                                                                                       \\
        ((void (*)(id, SEL, T))objc_msgSend)(self, @selector(added_put_##tag:), v);                           \\
    }                                                                                                         \\
    @interface Class_ (Mine_##tag)                                                                            \\
    - (T)mine_##tag;                                                                                          \\
    - (void)mine_put_##tag:(T)v;                                                                              \\
    @end                                                                                                      \\
    @implementation Class_ (Mine_##tag)                                                                       \\
    - (T)mine_##tag { asked_##tag++; return [self mine_##tag]; }                                              \\
    - (void)mine_put_##tag:(T)v { told_##tag = v; [self mine_put_##tag:v]; }                                  \\
    @end                                                                                                      \\
    static void install_##tag(int way) {                                                                      \\
        const Class cls = [Class_ class];                                                                     \\
        const Method g = class_getInstanceMethod(cls, @selector(get));                                        \\
        const Method s = class_getInstanceMethod(cls, @selector(set_:));                                      \\
        if (way == 0) {                                                                                       \\
            wasGet_##tag = (void *)method_getImplementation(g);                                               \\
            wasSet_##tag = (void *)method_getImplementation(s);                                               \\
            method_setImplementation(g, (IMP)get_##tag);                                                      \\
            method_setImplementation(s, (IMP)put_##tag);                                                      \\
        } else if (way == 1) {                                                                                \\
            wasGet_##tag = (void *)method_getImplementation(g);                                               \\
            wasSet_##tag = (void *)method_getImplementation(s);                                               \\
            class_replaceMethod(cls, @selector(get), (IMP)get_##tag, method_getTypeEncoding(g));              \\
            class_replaceMethod(cls, @selector(set_:), (IMP)put_##tag, method_getTypeEncoding(s));            \\
        } else if (way == 2) {                                                                                \\
            method_exchangeImplementations(g, class_getInstanceMethod(cls, @selector(mine_##tag)));           \\
            method_exchangeImplementations(s, class_getInstanceMethod(cls, @selector(mine_put_##tag:)));      \\
        } else {                                                                                              \\
            class_addMethod(cls, @selector(added_##tag), (IMP)addedGet_##tag, method_getTypeEncoding(g));     \\
            class_addMethod(cls, @selector(added_put_##tag:), (IMP)addedPut_##tag, method_getTypeEncoding(s)); \\
            method_exchangeImplementations(g, class_getInstanceMethod(cls, @selector(added_##tag)));          \\
            method_exchangeImplementations(s, class_getInstanceMethod(cls, @selector(added_put_##tag:)));     \\
        }                                                                                                     \\
    }                                                                                                         \\
    static void through_##tag(int way, T one, T two) {                                                        \\
        id const it = [[Class_ alloc] init];                                                                  \\
        id const sets = [it methodSignatureForSelector:@selector(set_:)];                                     \\
        id const gets = [it methodSignatureForSelector:@selector(get)];                                       \\
        install_##tag(way);                                                                                   \\
        T back;                                                                                               \\
        framework(sets, it, @selector(set_:), &one, 0);                                                       \\
        framework(gets, it, @selector(get), 0, &back);                                                        \\
        ADD(#tag ".framework "); SAY_##tag(told_##tag); SAY_##tag(back); ADD("%d", asked_##tag); say();       \\
        ((Class_ *)it).get = two;                                                                             \\
        back = ((Class_ *)it).get;                                                                            \\
        ADD(#tag ".own "); SAY_##tag(told_##tag); SAY_##tag(back); ADD("%d", asked_##tag); say();             \\
    }                                                                                                         \\
    static void invoked_##tag(T one) {                                                                        \\
        id const it = [[Class_ alloc] init];                                                                  \\
        const Class cls = [Class_ class];                                                                     \\
        const char *const types[] = {method_getTypeEncoding(class_getInstanceMethod(cls, @selector(set_:))),  \\
                                     method_getTypeEncoding(class_getInstanceMethod(cls, @selector(get)))};   \\
        saySignature(#tag ".asked", [it methodSignatureForSelector:@selector(set_:)]);                        \\
        saySignature(#tag ".asked", [it methodSignatureForSelector:@selector(get)]);                          \\
        saySignature(#tag ".made", [NSMethodSignature signatureWithObjCTypes:types[0]]);                      \\
        T back;                                                                                               \\
        framework([NSMethodSignature signatureWithObjCTypes:types[0]], it, @selector(set_:), &one, 0);        \\
        framework([NSMethodSignature signatureWithObjCTypes:types[1]], it, @selector(get), 0, &back);         \\
        ADD(#tag ".made "); SAY_##tag(((Class_ *)it).get); SAY_##tag(back); say();                            \\
        behind = it;                                                                                          \\
        ((Class_ *)[Forwards alloc]).get = one;                                                               \\
        back = ((Class_ *)[Forwards alloc]).get;                                                              \\
        ADD(#tag ".forwarded "); SAY_##tag(((Class_ *)it).get); SAY_##tag(back); say();                       \\
    }

// An object that has none of the methods and sends each on.
static id behind;
@interface Forwards : NSProxy
@end
@implementation Forwards
- (id)methodSignatureForSelector:(SEL)sel { return [behind methodSignatureForSelector:sel]; }
- (void)forwardInvocation:(NSInvocation *)invocation { [invocation invokeWithTarget:behind]; }
@end

#define SAY_cgfloat(v) ADD("%g ", (double)(v))
#define SAY_real(v) ADD("%.17g ", v)
#define SAY_wide(v) ADD("%lld ", v)
#define SAY_count(v) ADD("%d ", v)
#define SAY_point(v) do { const CGPoint p_ = v; ADD("%g,%g ", (double)p_.x, (double)p_.y); } while (0)
METHOD(cgfloat, float, CALayer, cornerRadius, setCornerRadius, objc_msgSend)
METHOD(real, double, CALayer, duration, setDuration, objc_msgSend)
METHOD(wide, long long, NSProgress, totalUnitCount, setTotalUnitCount, objc_msgSend)
METHOD(count, int, NSOperationQueue, maxConcurrentOperationCount, setMaxConcurrentOperationCount, objc_msgSend)
METHOD(point, CGPoint, CALayer, anchorPoint, setAnchorPoint, objc_msgSend_stret)

static int swizzled(int way) {
    through_cgfloat(way, 2.25f, 3.5f);
    through_real(way, 1.1, 2.2);
    through_wide(way, 0x1122334455LL, 0x2233445566LL);
    through_count(way, 3, 4);
    through_point(way, (CGPoint){5, 6}, (CGPoint){7, 8});
    return way;
}
int set(void) { return swizzled(0); }
int replaced(void) { return swizzled(1); }
int exchanged(void) { return swizzled(2); }
int added(void) { return swizzled(3); }
int invoked(void) {
    invoked_cgfloat(2.25f);
    invoked_real(1.1);
    invoked_wide(0x1122334455LL);
    invoked_count(3);
    invoked_point((CGPoint){5, 6});
    return 0;
}
// A method CAShapeLayer takes from CALayer, asked for by CAShapeLayer and changed.
static void (*above)(id, SEL, float);
static int sets;
static void twice(id self, SEL _cmd, float v) {
    if (++sets < 50) above(self, _cmd, v * 2);
}
static void thrice(id self, SEL _cmd, float v) {
    if (++sets < 50) above(self, _cmd, v * 3);
}
@interface CAShapeLayer (Fourfold)
- (void)fourfold:(float)v;
@end
@implementation CAShapeLayer (Fourfold)
- (void)fourfold:(float)v {
    if (++sets < 50) [self fourfold:v * 4];
}
@end
@interface MineBelow : CAShapeLayer
@end
@implementation MineBelow
@end
static void both(const char *when) {
    CALayer *const layers[] = {[[CAShapeLayer alloc] init], [[CALayer alloc] init]};
    const float one = 1.5f;
    for (int i = 0; i < 2; i++)
        framework([layers[i] methodSignatureForSelector:@selector(setCornerRadius:)], layers[i], @selector(setCornerRadius:),
                  (void *)&one, 0);
    ADD("%s: %g, above %g, %d", when, (double)layers[0].cornerRadius, (double)layers[1].cornerRadius, sets);
    sets = 0;
    say();
}
int inherited(void) {
    const Class shape = [CAShapeLayer class];
    const Method m = class_getInstanceMethod(shape, @selector(setCornerRadius:));
    above = (void *)method_setImplementation(m, (IMP)twice);
    both("set");
    ADD("was mine %d, ", method_setImplementation(m, (IMP)thrice) == (IMP)twice);
    ADD("is %d", method_getImplementation(m) == (IMP)thrice);
    say();
    both("set again");
    method_setImplementation(m, (IMP)above);
    both("set back");
    const Method mine = class_getInstanceMethod(shape, @selector(fourfold:));
    method_exchangeImplementations(m, mine);
    both("exchanged");
    method_exchangeImplementations(m, mine);
    both("exchanged back");
    return 0;
}
// A framework's method exchanged with one of a class that has nothing to do with it, and the framework's body taken from
// there and added to the framework's class.
@interface Keeper : NSObject
- (void)keptRadius:(float)v;
- (void)keptDuration:(double)v;
- (void)keptOffset:(double)v;
@end
@interface SecondKeeper : NSObject
- (void)keptOffsetAgain:(double)v;
@end
@implementation SecondKeeper
- (void)keptOffsetAgain:(double)v { [self keptOffsetAgain:v * 7]; }
@end
@implementation Keeper
- (void)keptOffset:(double)v { [self keptOffset:v * 5]; }
- (void)keptRadius:(float)v { [self keptRadius:v * 2]; }
- (void)keptDuration:(double)v { [self keptDuration:v * 3]; }
@end
static void add(Class keeper, SEL mine, int of_the_class) {
    const Method kept = class_getInstanceMethod(keeper, mine);
    class_addMethod([CALayer class], mine,
                    of_the_class ? class_getMethodImplementation(keeper, mine) : method_getImplementation(kept),
                    method_getTypeEncoding(kept));
}
static int keptElsewhere(int of_the_class) {
    const Class layers = [CALayer class], keeper = [Keeper class], second = [SecondKeeper class];
    method_exchangeImplementations(class_getInstanceMethod(layers, @selector(setCornerRadius:)),
                                   class_getInstanceMethod(keeper, @selector(keptRadius:)));
    add(keeper, @selector(keptRadius:), of_the_class);
    // The other way about, and one that is moved on.
    method_exchangeImplementations(class_getInstanceMethod(keeper, @selector(keptDuration:)),
                                   class_getInstanceMethod(layers, @selector(setDuration:)));
    add(keeper, @selector(keptDuration:), of_the_class);
    method_exchangeImplementations(class_getInstanceMethod(layers, @selector(setTimeOffset:)),
                                   class_getInstanceMethod(keeper, @selector(keptOffset:)));
    method_exchangeImplementations(class_getInstanceMethod(keeper, @selector(keptOffset:)),
                                   class_getInstanceMethod(second, @selector(keptOffsetAgain:)));
    add(keeper, @selector(keptOffset:), of_the_class);
    add(second, @selector(keptOffsetAgain:), of_the_class);
    CALayer *const layer = [[CAShapeLayer alloc] init];
    const float one = 1.5f;
    const double two = 2.5;
    framework([layer methodSignatureForSelector:@selector(setCornerRadius:)], layer, @selector(setCornerRadius:),
              (void *)&one, 0);
    framework([layer methodSignatureForSelector:@selector(setDuration:)], layer, @selector(setDuration:), (void *)&two, 0);
    ADD("by the framework %g %g", (double)layer.cornerRadius, layer.duration);
    say();
    layer.cornerRadius = 5;
    layer.duration = 7;
    layer.timeOffset = 1.5;
    ADD("by the guest %g %g %g", (double)layer.cornerRadius, layer.duration, layer.timeOffset);
    say();
    return 0;
}
int elsewhere(void) { return keptElsewhere(0); }
int elsewhereOfTheClass(void) { return keptElsewhere(1); }
int ofMyOwn(void) {
    above = (void *)method_setImplementation(class_getInstanceMethod([MineBelow class], @selector(setCornerRadius:)), (IMP)twice);
    both("asked of a class of my own");
    return 0;
}
int addedFirst(void) {
    const Class shape = [CAShapeLayer class];
    const Method m = class_getInstanceMethod(shape, @selector(setCornerRadius:));
    ADD("added %d", class_addMethod(shape, @selector(setCornerRadius:), (IMP)twice, method_getTypeEncoding(m)));
    above = (void *)method_getImplementation(m);
    say();
    both("added");
    return 0;
}
static void sayTypes(Class cls, SEL sel, const char *property) {
    const Method m = class_getInstanceMethod(cls, sel);
    static char answer[64];
    method_getReturnType(m, answer, sizeof answer);
    char *const argument = method_copyArgumentType(m, 2);
    printf("say %s %s %s %s %s %s\\n", property, method_getTypeEncoding(m), method_getDescription(m)->types, answer,
           argument, property_getAttributes(class_getProperty(cls, property)));
    free(argument);
}
int types(void) {
    sayTypes([CALayer class], @selector(setCornerRadius:), "cornerRadius");
    sayTypes([CALayer class], @selector(setDuration:), "duration");
    sayTypes([NSProgress class], @selector(setTotalUnitCount:), "totalUnitCount");
    sayTypes([NSOperationQueue class], @selector(setMaxConcurrentOperationCount:), "maxConcurrentOperationCount");
    sayTypes([CALayer class], @selector(setAnchorPoint:), "anchorPoint");
#define SAY_METHOD(Class_, sel) \\
    printf("say %s\\n", method_getTypeEncoding(class_getInstanceMethod([Class_ class], @selector(sel))))
    SAY_METHOD(NSString, characterAtIndex:);
    SAY_METHOD(NSString, rangeOfString:options:);
    SAY_METHOD(NSString, getCharacters:range:);
    SAY_METHOD(NSObject, performSelector:withObject:afterDelay:);
    SAY_METHOD(NSObject, isEqual:);
    printf("say %s\\n", protocol_getMethodDescription(objc_getProtocol("NSURLSessionTaskDelegate"),
        @selector(URLSession:task:didSendBodyData:totalBytesSent:totalBytesExpectedToSend:), 0, 1).types);
    return 0;
}
"""

_SWIZZLES_STUB = """--- !tapi-tbd
tbd-version: 4
targets:         [ armv7-ios ]
install-name:    '/System/Library/Frameworks/Foundation.framework/Foundation'
exports:
  - targets:     [ armv7-ios ]
    symbols:     [ __objc_empty_cache, __objc_empty_vtable, dyld_stub_binder, _objc_alloc, _objc_alloc_init, _objc_msgSend,
                   _objc_msgSend_stret, _objc_opt_class, _printf, _sprintf, _free, _class_getInstanceMethod, _class_addMethod,
                   _class_replaceMethod, _class_getMethodImplementation, _class_getProperty, _property_getAttributes, _method_getImplementation,
                   _method_setImplementation, _method_exchangeImplementations, _method_getTypeEncoding,
                   _method_copyArgumentType, _method_getReturnType, _method_getDescription,
                   _objc_getProtocol, _protocol_getMethodDescription, _putchar, _bzero, _memset ]
    objc-classes: [ NSObject, NSProxy, NSMethodSignature, NSInvocation, NSString, CALayer, CAShapeLayer, NSProgress,
                    NSOperationQueue ]
...
"""


@tier("mac")
def check_a_method_is_changed_on_the_class_it_was_asked_of() -> None:
    """A framework class that has a method from one above it today has it changed alone.

    On an iPhone 5 a navigation bar has a -drawRect: of its own (fw.own.*), which libraries of the time replaced; here it
    takes UIView's, and the library's drawing went into every view there is."""
    print("\na framework method the guest changes, on the class it asked")
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _SWIZZLES, _SWIZZLES_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}

        def run(name: str, *more: str) -> str:
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--linked-sdk", "8.0", "--guestcall",
                                hex(at[name]), *more], capture_output=True, text=True, timeout=120)
            return r.stderr + r.stdout

        def says(name: str) -> list[str]:
            return [line.strip() for line in re.findall(r"guest: say (.*)", run(name))]

        check("set, set again and back, and exchanged there and back: the class above keeps its own", says("inherited"), [
            "set: 3, above 1.5, 1", "was mine 1, is 1", "set again: 4.5, above 1.5, 1", "set back: 1.5, above 1.5, 0",
            "exchanged: 6, above 1.5, 1", "exchanged back: 1.5, above 1.5, 0"])
        check("asked of a class of the guest's, it is the framework class's it takes it from", says("ofMyOwn"),
              ["asked of a class of my own: 3, above 3, 2"])
        check("and one the guest added there itself does not stand for the one it had asked for", says("addedFirst"),
              ["added 1", "added: 3, above 1.5, 1"])
        for way, asked in (("elsewhere", "its Method"), ("elsewhereOfTheClass", "that class")):
            check(f"a body an exchange put on a class that has nothing to do with it, asked of {asked} and sent to a layer",
                  says(way), ["by the framework 3 7.5", "by the guest 10 21 52.5"])
        for way in ("inherited", "ofMyOwn", "addedFirst", "elsewhere", "elsewhereOfTheClass"):
            log = run(way, "--methods-back", "CALayer,CAShapeLayer")
            check(f"{way}: the session's end leaves no body of the guest's in either class",
                  re.findall(r"methods elsewhere after the (\w+)\s+(.*)", log)[1:], [("session", "none")])


@tier("mac")
def check_a_function_in_a_framework_methods_place_reads_the_guests_widths() -> None:
    """What the guest puts in a framework method's place is called with the guest's widths, and calls the original so.

    The runtime told the guest a method's types in this side's widths. A swizzler hands them straight back with its
    function, whose CGFloat was then passed as a double's low half; an exchange with a category's method put the
    function under types it was not declared with, and sent the framework's body a float where it reads a double; the
    original under its alias was read by lists that know the framework's name only. And an invocation moved four bytes
    of a double or a long long. Every answer here is the iPhone 5's, of fw_swizzled_widths and fw_invocation_widths."""
    print("\na framework method the guest replaces, in the guest's widths")
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _SWIZZLES, _SWIZZLES_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}

        def run(name: str, *more: str, **env: str) -> str:
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--linked-sdk", "8.0", "--guestcall",
                                hex(at[name]), *more], capture_output=True, text=True, timeout=120,
                               env={**os.environ, **env})
            return r.stderr + r.stdout

        def says(name: str, **env: str) -> list[str]:
            return [line.strip() for line in re.findall(r"guest: say (.*)", run(name, **env))]

        put = ["cgfloat.framework 2.25 2.25 1", "cgfloat.own 3.5 3.5 2",
               "real.framework 1.1000000000000001 1.1000000000000001 1", "real.own 2.2000000000000002 2.2000000000000002 2",
               "wide.framework 73588229205 73588229205 1", "wide.own 146889004390 146889004390 2",
               "count.framework 3 3 1", "count.own 4 4 2", "point.framework 5,6 5,6 1", "point.own 7,8 7,8 2"]
        for way, name in (("set", "method_setImplementation"), ("replaced", "class_replaceMethod with the types it was told"),
                          ("exchanged", "an exchange with a category's method"),
                          ("added", "class_addMethod with those types, and an exchange")):
            check(f"{name}: what is told, kept and answered", says(way), put)
            log = run(way, "--methods-back", "CALayer,NSProgress,NSOperationQueue")
            check("...and the session's end puts each method back, none of them crossed",
                  (re.findall(r"methods elsewhere after the (\w+)\s+(.*)", log)[1:], "were not where the session found" in log),
                  ([("session", "none")], False))
        check("a method's types, a property's and a protocol's are the guest's, with its frame offsets", says("types"), [
            "cornerRadius v12@0:4f8 v12@0:4f8 v f Tf", "duration v16@0:4d8 v16@0:4d8 v d Td",
            "totalUnitCount v16@0:4q8 v16@0:4q8 v q Tq", "maxConcurrentOperationCount v12@0:4i8 v12@0:4i8 v i Ti",
            "anchorPoint v16@0:4{CGPoint=ff}8 v16@0:4{CGPoint=ff}8 v {CGPoint=ff} T{CGPoint=ff}",
            "S12@0:4I8", "{_NSRange=II}16@0:4@8I12", "v20@0:4^S8{_NSRange=II}12", "v24@0:4:8@12d16", "c12@0:4@8",
            "v40@0:4@8@12q16q24q32"])
        check("a signature asked for or made of those types, an invocation of one, and one that is forwarded", says("invoked"), [
            line for tag, letter, value, width, frame in (
                ("cgfloat", "f", "2.25", 4, 16), ("real", "d", "1.1000000000000001", 8, 16),
                ("wide", "q", "73588229205", 8, 16), ("count", "i", "3", 4, 16),
                ("point", "{CGPoint=ff}", "5,6", 8, 16))
            for line in (f"{tag}.asked v @ : {letter} 0 {frame}", f"{tag}.asked {letter} @ : {width} {frame}",
                         f"{tag}.made v @ : {letter} 0 {frame}", f"{tag}.made {value} {value}",
                         f"{tag}.forwarded {value} {value}")])
        check("IOS32_HOST_TYPES=1 hands out this side's", says("types", IOS32_HOST_TYPES="1")[0],
              "cornerRadius v24@0:8d16 v24@0:8d16 v d Td")

"""The guest's widths of framework methods: the table read out of the SDK's
headers by class, and every method in it sent through the bridge to a
recording stand-in and held to it."""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
from pathlib import Path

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
#   9. frameworks the lists were not read from;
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
# that the method is never reached: AVAudioSession's own rates
# (msgsend_body_7.mm; docs/audio.md).
ANSWERED_BEFORE_THE_SEND = {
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

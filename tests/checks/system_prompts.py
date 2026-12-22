"""The system's prompts a guest's iOS never showed, and the resign one makes.

Today's iOS asks the person before an app may do some things a guest of 2010
did without asking; the first here is the local network, which since iOS 14
the first Bonjour advertisement or browse of a listed type asks about. The
prompt is the system's, over the launcher: the launcher resigns active while
it is up and becomes active when it is answered, and a guest told so takes it
for a call coming in, and a game can close the room it has just opened. So a resign
inside a window after such a call is held, the active that ends it is not told
either, and a background instead tells the held resign first; once a kind has
been answered it is remembered in the launcher's defaults and its window does
not open again. See core/include/ios32/system_prompt_hold.h and
core/src/bridge/objc_bridge/system_prompts.mm.
"""

from __future__ import annotations

import platform
import re
import subprocess
import tempfile
from pathlib import Path

from tests.harness import ROOT, check, read_source
from tests.harness import tier  # noqa: E402

_STATE_DRIVER = r"""// Written by tests/checks/system_prompts.py: ios32::SystemPromptHold driven
// through the steps each argument names, one line each; and an argument
// "addr ADDRESS" asks isLocalNetworkAddress of an IPv4 or IPv6 address,
// "kind N" what kind N is called, its key and its memory, "paste SELECTOR"
// what a send of it to a pasteboard is, and "bio", "bio=" and "bio=VALUE"
// guestBiometryAvailable of no IOS32_BIOMETRY, an empty one and VALUE.
#include <arpa/inet.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sstream>
#include <string>
#include "ios32/system_prompt_hold.h"

using namespace ios32;

// isLocalNetworkAddress's caller, which this stands in for.
void ios32::guestMayRaiseSystemPrompt(SystemPrompt, const char*, bool) {}

// A step's kind: "use" and "may" are the local network's, "use:bt",
// "use:paste" and "use:faceid" the others'.
static SystemPrompt kindNamed(const char* s) {
    if (!strcmp(s, "bt")) return SystemPrompt::Bluetooth;
    if (!strcmp(s, "paste")) return SystemPrompt::Paste;
    if (!strcmp(s, "faceid")) return SystemPrompt::FaceID;
    return SystemPrompt::LocalNetwork;
}

int main(int argc, char** argv) {
    for (int a = 1; a < argc; ++a) {
        if (!strncmp(argv[a], "kind ", 5)) {
            const SystemPrompt kind = static_cast<SystemPrompt>(atoi(argv[a] + 5));
            const PromptMemory m = systemPromptMemory(kind);
            std::printf("%s|%s|%s|%u\n", systemPromptName(kind), systemPromptKey(kind),
                        m == PromptMemory::Kept ? "kept" : m == PromptMemory::System ? "system" : "none",
                        keptSystemPrompts());
            continue;
        }
        if (!strncmp(argv[a], "paste ", 6)) {
            const PasteboardSend p = pasteboardSend(argv[a] + 6);
            std::printf("%s\n", p == PasteboardSend::Reads ? "reads" : p == PasteboardSend::Writes ? "writes" : "neither");
            continue;
        }
        if (!strncmp(argv[a], "bio", 3)) {
            const char* env = argv[a][3] == '=' ? argv[a] + 4 : nullptr;
            std::printf("%s\n", guestBiometryAvailable(env) ? "on" : "off");
            continue;
        }
        if (!strncmp(argv[a], "addr ", 5)) {
            struct sockaddr_storage ss {};
            auto* in = reinterpret_cast<struct sockaddr_in*>(&ss);
            auto* in6 = reinterpret_cast<struct sockaddr_in6*>(&ss);
            if (inet_pton(AF_INET, argv[a] + 5, &in->sin_addr) == 1) {
                in->sin_family = AF_INET;
            } else if (inet_pton(AF_INET6, argv[a] + 5, &in6->sin6_addr) == 1) {
                in6->sin6_family = AF_INET6;
            }
            std::printf("%s\n", isLocalNetworkAddress(reinterpret_cast<struct sockaddr*>(&ss), sizeof ss)
                                    ? "local" : "not");
            continue;
        }
        SystemPromptHold hold;
        std::string said, told;
        std::stringstream steps(argv[a]);
        std::string step;
        auto say = [&](const std::string& s) { said += said.empty() ? s : " " + s; };
        auto tell = [&](const char* s) { told += told.empty() ? s : std::string(" ") + s; };
        while (std::getline(steps, step, ';')) {
            char what[32] = {};
            double at = 0;
            std::sscanf(step.c_str(), "%31s %lf", what, &at);
            SystemPrompt kind = SystemPrompt::LocalNetwork;
            if (char* colon = strchr(what, ':')) {
                *colon = 0;
                kind = kindNamed(colon + 1);
            }
            if (!strcmp(what, "answered")) {
                hold.setAnswered(static_cast<uint32_t>(at));
            } else if (!strcmp(what, "use") || !strcmp(what, "may")) {
                const auto u = hold.used(kind, at, !strcmp(what, "use"));
                say(u == SystemPromptHold::Use::Opened      ? "opened"
                    : u == SystemPromptHold::Use::Restarted ? "restarted"
                    : u == SystemPromptHold::Use::Open      ? "open"
                                                            : "answered");
            } else if (!strcmp(what, "expire")) {
                say("expired " + std::to_string(hold.expire(at)));
            } else if (!strcmp(what, "forget")) {
                hold.forgetHeld(at);
                say("forgot");
            } else {
                AppEvent e = AppEvent::WillResignActive;
                const char* name = "resign";
                if (!strcmp(what, "active")) e = AppEvent::DidBecomeActive, name = "active";
                if (!strcmp(what, "background")) e = AppEvent::DidEnterBackground, name = "background";
                if (!strcmp(what, "foreground")) e = AppEvent::WillEnterForeground, name = "foreground";
                const AppEventVerdict v = hold.event(e, at);
                say(appEventVerdictName(v));
                if (v == AppEventVerdict::TellHeldFirst) tell("resign");
                if (v == AppEventVerdict::Tell || v == AppEventVerdict::TellHeldFirst) tell(name);
            }
        }
        std::printf("%s | told: %s | answered %u\n", said.c_str(), told.empty() ? "-" : told.c_str(),
                    hold.answered());
    }
    return 0;
}
"""

# A sequence of steps at seconds from the guest's first call, and what the
# machine answers: each step's verdict, what the guest is told in order, and
# the kinds remembered as answered. "use" is a call the system asks at the
# first time, "may" one it may.
_SEQUENCES = [
    ("the first time: a resign, then the active -- the prompt answered",
     "use 0;resign 2.3;active 5",
     "opened hold drop | told: - | answered 1"),
    ("the first time: a resign, then the background -- the person left with it up",
     "use 0;resign 2.3;background 9;foreground 20;active 20.2;use 30",
     "opened hold tell the held resign first tell tell opened | told: resign background foreground active "
     "| answered 0"),
    ("the second time: answered before, so told as it comes",
     "answered 1;use 0;resign 2;active 3",
     "answered tell tell | told: resign active | answered 1"),
    ("...and after the first time's answer, in the same process",
     "use 0;resign 2.3;active 5;use 40;resign 41;active 42",
     "opened hold drop answered tell tell | told: resign active | answered 1"),
    ("a resign outside the window: told, and the quiet window remembered",
     "use 0;resign 31;active 32",
     "opened tell tell | told: resign active | answered 1"),
    ("...and at the window's last moment, still held",
     "use 0;resign 30;active 31",
     "opened hold drop | told: - | answered 1"),
    ("a guest that never asked for the local network: told",
     "resign 2;active 3;background 9;foreground 20;active 21",
     "tell tell tell tell tell | told: resign active background foreground active | answered 0"),
    ("a later call does not move the window's end -- a game's packets would keep it open",
     "use 0;use 25;resign 50;active 51",
     "opened open tell tell | told: resign active | answered 1"),
    ("a call that only may ask, then the first that is sure to: the window runs from that one",
     "may 0;use 20;resign 45;active 46",
     "opened restarted hold drop | told: - | answered 1"),
    ("a window only calls that may ask opened runs out unremembered, and the next opens another",
     "may 0;expire 31;may 40;resign 41;active 42",
     "opened expired 0 opened hold drop | told: - | answered 1"),
    ("a window that runs out after a sure call with no resign: answered before; the next call opens none",
     "use 0;expire 31;use 40;resign 41;active 42",
     "opened expired 1 answered tell tell | told: resign active | answered 1"),
    ("a long inactive is held until the active, however long",
     "use 0;resign 2;active 900",
     "opened hold drop | told: - | answered 1"),
    ("...nothing runs out under it",
     "use 0;resign 2;expire 120;active 900",
     "opened hold expired 0 drop | told: - | answered 1"),
    ("...and a call made while it is held keeps it held",
     "use 0;resign 2;use 10;active 60",
     "opened hold open drop | told: - | answered 1"),
    ("a second resign inside the first is held with it",
     "use 0;resign 2;resign 3;active 5",
     "opened hold hold drop | told: - | answered 1"),
    ("the session ends with the resign held: the next guest is told the active",
     "use 0;resign 2;forget 3;active 5",
     "opened hold forgot tell | told: active | answered 0"),
    ("a phone that answered before this was here: one real resign in the window, once",
     "use 0;resign 10;active 12;use 60;resign 61;active 62",
     "opened hold drop answered tell tell | told: resign active | answered 1"),
]

# The same, for the other kinds and for two at once. Bluetooth's and paste's
# are kept nowhere -- the system says whether it asks Bluetooth again, and
# may ask a paste at every read -- and Face ID's is kept as the local
# network's is. "answered" is the bits, the local network 1, Bluetooth 2,
# paste 4 and Face ID 8.
_KIND_SEQUENCES = [
    ("Bluetooth: asked and answered -- not told, and nothing kept: the next manager made while the system "
     "has not asked opens another",
     "use:bt 0;resign 1.5;active 4;use:bt 10;resign 11;active 12",
     "opened hold drop opened hold drop | told: - | answered 0"),
    ("Bluetooth: a window that runs out after a sure call is closed and not remembered",
     "use:bt 0;expire 31;use:bt 40;resign 41;active 42",
     "opened expired 0 opened hold drop | told: - | answered 0"),
    ("Bluetooth: the background tells the held resign, then itself",
     "use:bt 0;resign 1;background 5;foreground 9;active 9.2",
     "opened hold tell the held resign first tell tell | told: resign background foreground active "
     "| answered 0"),
    ("paste: each read of another app's content may be asked again, so each opens a window",
     "use:paste 0;resign 1;active 2;use:paste 10;resign 11;active 12",
     "opened hold drop opened hold drop | told: - | answered 0"),
    ("paste: a quiet window is not taken for an answer",
     "use:paste 0;expire 31;use:paste 40",
     "opened expired 0 opened | told: - | answered 0"),
    ("Face ID: asked once, and remembered as the local network is",
     "use:faceid 0;resign 1;active 2;use:faceid 10;resign 11;active 12",
     "opened hold drop answered tell tell | told: resign active | answered 8"),
    ("Face ID: a window a sure evaluation opened that runs out quietly is remembered",
     "use:faceid 0;expire 31;use:faceid 40",
     "opened expired 8 answered | told: - | answered 8"),
    ("Face ID: one only an access control's evaluation opened is not",
     "may:faceid 0;expire 31;may:faceid 40",
     "opened expired 0 opened | told: - | answered 0"),
    ("two kinds: the resign is taken for the window used last, and the other's prompt, queued, is held after it",
     "use 0;use:faceid 5;resign 6;active 8;resign 9;active 10",
     "opened opened hold drop hold drop | told: - | answered 9"),
    ("what the launcher's defaults say is kept only for the kinds the system asks once",
     "answered 15;use:paste 0;use:bt 1;use:faceid 2;use 3",
     "opened opened answered answered | told: - | answered 9"),
]

# What each kind is called in the lines, its key in the launcher's defaults
# and how it is known not to be asked again; and the kinds kept, as bits.
_KINDS = [("0", "local network|localNetwork|kept|9"), ("1", "Bluetooth|bluetooth|system|9"),
          ("2", "paste|paste|none|9"), ("3", "Face ID|faceID|kept|9")]

# What a send to a pasteboard is: one that hands back the content, one that
# writes it, and one that asks only what is there or how often it changed,
# which the system answers without asking anyone.
_PASTEBOARD_SENDS = (
    [(s, "reads") for s in ("string", "strings", "URL", "URLs", "image", "images", "color", "colors", "items",
                             "dataForPasteboardType:", "valueForPasteboardType:",
                             "dataForPasteboardType:inItemSet:", "valuesForPasteboardType:inItemSet:")]
    + [(s, "writes") for s in ("setString:", "setStrings:", "setURL:", "setURLs:", "setImage:", "setImages:",
                                "setColor:", "setColors:", "setItems:", "addItems:", "setData:forPasteboardType:",
                                "setValue:forPasteboardType:", "setItems:options:")]
    + [(s, "neither") for s in ("numberOfItems", "pasteboardTypes", "pasteboardTypesForItemSet:",
                                 "containsPasteboardTypes:", "containsPasteboardTypes:inItemSet:",
                                 "itemSetWithPasteboardTypes:", "changeCount", "hasStrings", "hasURLs",
                                 "hasImages", "hasColors", "name", "setPersistent:", "generalPasteboard",
                                 "stringValue", "imageNamed:")])

# IOS32_BIOMETRY, and whether the guest may use the host's biometry: unset or
# empty is the default, which is "may".
_BIOMETRY = [("bio", "on"), ("bio=", "on"), ("bio=0", "off"), ("bio=1", "on"), ("bio=yes", "on")]

# An address a guest's socket sends to or joins, and whether it is the local
# network's.
_ADDRESSES = [
    ("10.0.0.7", "local"), ("172.16.1.1", "local"), ("172.31.255.254", "local"),
    ("172.32.0.1", "not"), ("192.168.11.255", "local"), ("192.169.0.1", "not"),
    ("169.254.3.4", "local"), ("224.0.0.251", "local"), ("239.255.255.250", "local"),
    ("255.255.255.255", "local"), ("127.0.0.1", "not"), ("8.8.8.8", "not"), ("0.0.0.0", "not"),
    ("fe80::1", "local"), ("fd12:3456::1", "local"), ("ff02::fb", "local"), ("::1", "not"),
    ("2001:4860::8888", "not"), ("::ffff:192.168.0.2", "local"), ("::ffff:8.8.4.4", "not"),
]


@tier("mac")
def check_a_resign_inside_a_system_prompts_window_is_not_told() -> None:
    """The machine, run through the sequences a guest and the launcher make.

    Built from ios32/system_prompt_hold.h alone with the host's clang++. A
    resign within thirty seconds of a guest's call that may put up a prompt
    is held; the active after it is dropped and the prompt remembered; a
    background tells the held resign and itself, and remembers nothing; a
    remembered prompt, a resign outside the window and a guest that made no
    such call are told as they come. The window runs from the call that
    opened it, or from the first that is sure to ask; nothing runs out while a
    resign is held; a window only calls that may ask opened is not
    remembered. And which addresses a socket's call opens it for.
    """
    print("\na resign inside a system prompt's window is not told")
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "hold.cpp"
        program.write_text(_STATE_DRIVER)
        exe = Path(tmp) / "hold"
        try:
            built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                                    "-I", str(ROOT / "core/include"), "-o", str(exe), str(program)],
                                   capture_output=True, text=True, timeout=600)
            ran = (subprocess.run([str(exe), *(s for _, s, _ in _SEQUENCES),
                                   *(f"addr {a}" for a, _ in _ADDRESSES)],
                                  capture_output=True, text=True, timeout=60)
                   if built.returncode == 0 else None)
        except subprocess.TimeoutExpired:
            built, ran = None, None
    check("the header builds on its own, warnings as errors",
          (built.returncode if built else "timed out", built.stderr.strip()[-1500:] if built else ""),
          (0, ""))
    got = ran.stdout.splitlines() if ran else []
    for i, (name, _, want) in enumerate(_SEQUENCES):
        check(name, got[i] if i < len(got) else None, want)
    check("the addresses a socket's call opens the local network's window for",
          [(a, got[len(_SEQUENCES) + i] if len(_SEQUENCES) + i < len(got) else None)
           for i, (a, _) in enumerate(_ADDRESSES)],
          list(_ADDRESSES))
    header = (ROOT / "core/include/ios32/system_prompt_hold.h").read_text() \
        if (ROOT / "core/include/ios32/system_prompt_hold.h").exists() else ""
    check("the window is thirty seconds, the kinds are bits remembered under one key of the launcher's",
          ("static constexpr double kWindowSeconds = 30.0;" in header,
           'kSystemPromptsAnsweredDefault = "ios32.systemPromptsAnswered";' in header,
           'return "localNetwork";' in header),
          (True, True, True))


def _run_state_driver(args: list[str]) -> tuple[object, list[str]]:
    """_STATE_DRIVER built from the header alone and run with `args`: the build, and its lines."""
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "hold.cpp"
        program.write_text(_STATE_DRIVER)
        exe = Path(tmp) / "hold"
        try:
            built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                                    "-I", str(ROOT / "core/include"), "-o", str(exe), str(program)],
                                   capture_output=True, text=True, timeout=600)
            ran = (subprocess.run([str(exe), *args], capture_output=True, text=True, timeout=60)
                   if built.returncode == 0 else None)
        except subprocess.TimeoutExpired:
            built, ran = None, None
    return built, ran.stdout.splitlines() if ran else []


@tier("mac")
def check_each_kind_of_prompt_keeps_its_own_memory() -> None:
    """Bluetooth, paste and Face ID as kinds of the machine, each remembered its own way.

    The same machine, built from ios32/system_prompt_hold.h alone. The
    local network's prompt and Face ID's are put up once for the launcher,
    so an answer or a window a sure call opened that runs out quietly is
    remembered in its defaults; Bluetooth's the system says itself whether it
    asks again (CBManager.authorization, which the bridge asks at each
    manager made), and paste's may be asked at every read of another app's
    content, so neither is kept and each such call opens a window again. A
    resign is taken for the window used last, and a second kind's window
    opened under a hold has its turn after it; what the launcher's defaults
    say is read back only for the kinds that are kept. And the names: what
    each kind is called and kept as, which sends to a pasteboard read its
    content, write it or ask only what is there, and what IOS32_BIOMETRY
    makes of the guest's use of the host's biometry, "may" unless it is 0 --
    kGuestBiometryByDefault, the one place the default is said.
    """
    print("\neach kind of prompt keeps its own memory")
    args = ([seq for _, seq, _ in _KIND_SEQUENCES] + [f"kind {k}" for k, _ in _KINDS]
            + [f"paste {sel}" for sel, _ in _PASTEBOARD_SENDS] + [b for b, _ in _BIOMETRY])
    built, got = _run_state_driver(args)
    check("the header builds on its own, warnings as errors",
          (built.returncode if built else "timed out", built.stderr.strip()[-1500:] if built else ""),
          (0, ""))
    at = 0
    for name, _, want in _KIND_SEQUENCES:
        check(name, got[at] if at < len(got) else None, want)
        at += 1
    check("each kind's name in the lines, its key in the launcher's defaults and its memory; the kinds kept",
          [(k, got[at + i] if at + i < len(got) else None) for i, (k, _) in enumerate(_KINDS)], list(_KINDS))
    at += len(_KINDS)
    check("a send to a pasteboard reads its content, writes it, or asks only what is there",
          [(sel, got[at + i] if at + i < len(got) else None) for i, (sel, _) in enumerate(_PASTEBOARD_SENDS)],
          list(_PASTEBOARD_SENDS))
    at += len(_PASTEBOARD_SENDS)
    check("IOS32_BIOMETRY: the host's biometry unless it is 0, and by default",
          [(b, got[at + i] if at + i < len(got) else None) for i, (b, _) in enumerate(_BIOMETRY)], list(_BIOMETRY))
    header = (ROOT / "core/include/ios32/system_prompt_hold.h").read_text() \
        if (ROOT / "core/include/ios32/system_prompt_hold.h").exists() else ""
    check("the default is said once, and is that the guest may use the host's biometry",
          (header.count("constexpr bool kGuestBiometryByDefault = "), "constexpr bool kGuestBiometryByDefault = true;"
           in header, header.count("return kGuestBiometryByDefault;")),
          (1, True, 1))
    check("...and LAErrorTouchIDNotAvailable is -6 of com.apple.LocalAuthentication, the policies 1 and 2",
          ("constexpr long kLAErrorTouchIDNotAvailable = -6;" in header,
           'constexpr const char* kLAErrorDomainName = "com.apple.LocalAuthentication";' in header,
           "constexpr long kLAPolicyBiometrics = 1;" in header, "constexpr long kLAPolicyDeviceOwner = 2;" in header,
           "constexpr long kLABiometryTypeFaceID = 2;" in header),
          (True, True, True, True, True))


_BRIDGE_DRIVER = r"""// Written by tests/checks/system_prompts.py,
// check_the_bridge_holds_a_resign_for_a_system_prompt:
// core/src/bridge/objc_bridge/system_prompts.mm as it is, over a stand-in for
// the bridge's members it reads, on Mac Catalyst's UIKit and the real
// notification centre. The host's observer is observeAppLifecycle's, and each
// guest observer asks withholdAppEventCall first, as trampolineCall does.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>
#include "ios32/framework_object.h"
#include "ios32/system_prompt_hold.h"

namespace ios32 {
thread_local const char* g_send_selector = nullptr;
class ObjCBridge {
  public:
    bool shut_down_ = false, died_ = false;
    void* launched_delegate_ = nullptr;
    void* guest_application_ = nullptr;
    void tellGuestDelegate(SEL sel, const char* why);
    bool appEventToldToTheGuest(void* note);
    bool withholdAppEventCall(void* arg, void* target, const char* selector, bool takes_note);
    void endAppEventHold();
    bool observesNotification(const void* observer, const char* selector, const char* name);
};
//@@PART@@
}  // namespace ios32

using namespace ios32;
static ObjCBridge g_bridge;
static std::vector<std::string> g_heard;
struct Registered { const void* observer; std::string selector, name; };
static std::vector<Registered> g_registered;

bool ObjCBridge::observesNotification(const void* observer, const char* selector, const char* name) {
    for (const Registered& r : g_registered)
        if (r.observer == observer && r.selector == selector && (r.name.empty() || r.name == name))
            return true;
    return false;
}

static const char* shortName(NSString* n) {
    if ([n isEqualToString:UIApplicationWillResignActiveNotification]) return "resign";
    if ([n isEqualToString:UIApplicationDidBecomeActiveNotification]) return "active";
    if ([n isEqualToString:UIApplicationDidEnterBackgroundNotification]) return "background";
    if ([n isEqualToString:UIApplicationWillEnterForegroundNotification]) return "foreground";
    return nullptr;
}

@interface GuestDelegate : NSObject
@end
@implementation GuestDelegate
- (void)applicationWillResignActive:(id)a { g_heard.push_back("delegate resign"); }
- (void)applicationDidBecomeActive:(id)a { g_heard.push_back("delegate active"); }
- (void)applicationDidEnterBackground:(id)a { g_heard.push_back("delegate background"); }
- (void)applicationWillEnterForeground:(id)a { g_heard.push_back("delegate foreground"); }
@end

@interface GuestObserver : NSObject {
  @public
    const char* tag;
}
@end
@implementation GuestObserver
- (void)noted:(NSNotification*)n {
    if (g_bridge.withholdAppEventCall((void*)n, (void*)self, "noted:", true)) return;
    if (const char* s = shortName(n.name)) g_heard.push_back(std::string(tag) + " " + s);
}
- (void)bare {
    if (g_bridge.withholdAppEventCall(nullptr, (void*)self, "bare", false)) return;
    g_heard.push_back(std::string(tag) + " bare");
}
@end

// Stand-ins for the framework classes the part watches, handed to it under
// the frameworks' names as a bind would hand the real ones: nothing here asks
// the system anything, and what each was asked is noted in order.
static std::mutex g_notes_lock;
static std::vector<std::string> g_notes;
static void note(const std::string& s) {
    std::lock_guard<std::mutex> lock(g_notes_lock);
    g_notes.push_back(s);
}

static NSInteger g_bt_authorization = 0;
@interface FakeCentral : NSObject
@end
@implementation FakeCentral
+ (NSInteger)authorization { return g_bt_authorization; }
- (instancetype)initWithDelegate:(id)d queue:(id)q {
    if ((self = [super init])) note("central made");
    return self;
}
@end

@interface FakePasteboard : NSObject {
  @public
    NSInteger count;
}
@end
@implementation FakePasteboard
- (NSInteger)changeCount { return count; }
@end

static NSInteger g_biometry_type = 2;
@interface FakeContext : NSObject
@end
@implementation FakeContext
- (BOOL)canEvaluatePolicy:(NSInteger)policy error:(NSError**)error {
    note("framework asked can " + std::to_string((long)policy));
    if (error) *error = nil;
    return YES;
}
- (NSInteger)biometryType { return g_biometry_type; }
- (void)evaluatePolicy:(NSInteger)policy localizedReason:(NSString*)reason reply:(void (^)(BOOL, NSError*))reply {
    note("framework evaluated " + std::to_string((long)policy));
    void (^r)(BOOL, NSError*) = [reply copy];
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        r(YES, nil);
        [r release];
    });
}
@end

static std::atomic<bool> g_replied{false};
static void evaluate(id ctx, NSInteger policy, NSString* reason) {
    g_replied = false;
    [(FakeContext*)ctx evaluatePolicy:policy localizedReason:reason reply:^(BOOL ok, NSError* e) {
        note(std::string("reply ") + (ok ? "YES " : "NO ") + std::to_string((long)e.code) + " " +
             (e ? e.domain.UTF8String : "-") + ([NSThread isMainThread] ? " main" : " not main"));
        g_replied = true;
    }];
    for (int i = 0; i < 500 && !g_replied; ++i) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
}

// What the guest's calls into the frameworks do, by the driver's argument.
static void frameworkCalls(const std::string& how) {
    if (how == "bluetooth" || how == "bluetooth-answered") {
        g_bt_authorization = how == "bluetooth" ? 0 : 3;
        IMP init = class_getMethodImplementation([NSObject class], @selector(init));
        watchClassForSystemPrompts("CBCentralManager", (void*)[FakeCentral class]);
        if (class_getMethodImplementation([NSObject class], @selector(init)) == init) note("NSObject's -init kept");
        [[[FakeCentral alloc] initWithDelegate:nil queue:nil] release];
        [[[FakeCentral alloc] init] release];
    } else if (how == "paste" || how == "paste-own") {
        FakePasteboard* pb = [FakePasteboard new];
        pb->count = 7;
        noteGuestPasteboardSend((void*)pb, "numberOfItems");
        if (how == "paste-own") {
            noteGuestPasteboardSend((void*)pb, "setString:");
            pb->count = 8;
            noteGuestPasteboardSend((void*)pb, "items");
        }
        noteGuestPasteboardSend((void*)pb, "string");
    } else if (how == "faceid" || how == "touchid" || how == "biometry-off") {
        g_biometry_type = how == "touchid" ? 1 : 2;
        watchClassForSystemPrompts("LAContext", (void*)[FakeContext class]);
        id ctx = [FakeContext new];
        if (how == "biometry-off") {
            for (NSInteger policy = 1; policy <= 2; ++policy) {
                NSError* e = nil;
                const BOOL can = [(FakeContext*)ctx canEvaluatePolicy:policy error:&e];
                note("can " + std::to_string((long)policy) + ": " + (can ? "YES " : "NO ") +
                     std::to_string((long)e.code) + (e ? std::string(" ") + e.domain.UTF8String : ""));
            }
        }
        evaluate(ctx, 1, @"probe");
        if (how == "biometry-off") evaluate(ctx, 1, @"");
    }
}

static id g_block;
static NSArray<NSNotificationName>* four() {
    return @[UIApplicationWillResignActiveNotification, UIApplicationDidBecomeActiveNotification,
             UIApplicationDidEnterBackgroundNotification, UIApplicationWillEnterForegroundNotification];
}

static GuestObserver* observer(const char* tag, SEL sel, NSArray* names) {
    GuestObserver* o = [GuestObserver new];
    o->tag = tag;
    for (id name in names) {
        [[NSNotificationCenter defaultCenter] addObserver:o selector:sel
                                                     name:(name == NSNull.null ? nil : name) object:nil];
        g_registered.push_back({(__bridge const void*)o, sel_getName(sel),
                                name == NSNull.null ? "" : [name UTF8String]});
    }
    return o;
}

static void post(NSNotificationName name, bool by_the_guest = false) {
    if (by_the_guest) g_send_selector = "postNotificationName:object:";
    [[NSNotificationCenter defaultCenter] postNotificationName:name object:nil];
    g_send_selector = nullptr;
    for (int i = 0; i < 4; ++i) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
}

// The launcher's key kept in this process's memory, and nowhere a person
// keeps preferences: a tool's defaults are its name's, under the user's own
// Library, whatever the environment says.
static NSMutableDictionary* g_kept;
static void keepTheKeyHere() {
    g_kept = [NSMutableDictionary new];
    NSString* const key = @"ios32.systemPromptsAnswered";
    Method get = class_getInstanceMethod([NSUserDefaults class], @selector(arrayForKey:));
    Method set = class_getInstanceMethod([NSUserDefaults class], @selector(setObject:forKey:));
    IMP was_get = method_getImplementation(get), was_set = method_getImplementation(set);
    method_setImplementation(get, imp_implementationWithBlock(^NSArray*(id self, NSString* k) {
        if ([k isEqualToString:key]) return g_kept[k];
        return ((NSArray* (*)(id, SEL, NSString*))was_get)(self, @selector(arrayForKey:), k);
    }));
    method_setImplementation(set, imp_implementationWithBlock(^(id self, id v, NSString* k) {
        if ([k isEqualToString:key]) {
            g_kept[k] = v;
            return;
        }
        ((void (*)(id, SEL, id, NSString*))was_set)(self, @selector(setObject:forKey:), v, k);
    }));
}

int main(int argc, char** argv) {
    @autoreleasepool {
        const std::string how = argc > 1 ? argv[1] : "";
        keepTheKeyHere();
        if (how == "answered") {
            [[NSUserDefaults standardUserDefaults] setObject:@[@"localNetwork"]
                                                      forKey:@"ios32.systemPromptsAnswered"];
        }
        g_bridge.launched_delegate_ = (void*)[GuestDelegate new];
        g_bridge.guest_application_ = (void*)[NSObject new];
        // A guest observer registered before the launch callback, which the
        // centre comes to before the host's.
        observer("early", @selector(noted:), four());
        static const char* const kSels[] = {"applicationWillResignActive:", "applicationDidBecomeActive:",
                                            "applicationDidEnterBackground:",
                                            "applicationWillEnterForeground:"};
        int i = 0;
        for (NSNotificationName name in four()) {
            SEL sel = sel_registerName(kSels[i++]);
            [[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:nil
                                                          usingBlock:^(NSNotification* note) {
                if (!g_bridge.appEventToldToTheGuest((void*)note)) return;
                g_bridge.tellGuestDelegate(sel, "");
            }];
        }
        observer("late", @selector(noted:), four());
        observer("resign-only", @selector(bare), @[UIApplicationWillResignActiveNotification]);
        observer("active-only", @selector(bare), @[UIApplicationDidBecomeActiveNotification]);
        observer("any", @selector(noted:), @[NSNull.null]);
        g_block = [^(NSNotification* n) {
            if (g_bridge.withholdAppEventCall((void*)n, (void*)g_block, nullptr, true)) return;
            g_heard.push_back("block resign");
        } copy];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification
                                                          object:nil queue:nil usingBlock:g_block];

        if (how == "first" || how == "background" || how == "answered" || how == "own-post" ||
            how == "session-ends")
            guestMayRaiseSystemPrompt(SystemPrompt::LocalNetwork, "DNSServiceBrowse", true);
        frameworkCalls(how);
        if (how == "own-post") post(UIApplicationWillResignActiveNotification, true);
        post(UIApplicationWillResignActiveNotification);
        // What -[UIApplication applicationState] is answered from: held, it
        // is Active (see the arm in msgSend).
        const bool held_after_resign = appEventResignHeld();
        if (how == "session-ends") g_bridge.endAppEventHold();
        if (how == "background") {
            post(UIApplicationDidEnterBackgroundNotification);
            post(UIApplicationWillEnterForegroundNotification);
        }
        post(UIApplicationDidBecomeActiveNotification);

        std::string heard;
        for (const std::string& h : g_heard) heard += (heard.empty() ? "" : ", ") + h;
        NSArray* answered = [[NSUserDefaults standardUserDefaults] arrayForKey:@"ios32.systemPromptsAnswered"];
        std::string notes;
        for (const std::string& n : g_notes) notes += (notes.empty() ? " | notes: " : ", ") + n;
        std::printf("%s | answered: %s | held: %d then %d%s\n", heard.empty() ? "-" : heard.c_str(),
                    answered ? [[answered componentsJoinedByString:@","] UTF8String] : "(none)",
                    held_after_resign, appEventResignHeld(), notes.c_str());
    }
    return 0;
}
"""

_EVERYONE = ["early {e}", "delegate {e}", "late {e}"]


def _all_told(*events: str) -> str:
    """What every observer of the driver hears of `events`, in the centre's order."""
    out = []
    for e in events:
        out += [s.format(e=e) for s in _EVERYONE]
        if e == "resign":
            out.append("resign-only bare")
        if e == "active":
            out.append("active-only bare")
        out.append(f"any {e}")
        if e == "resign":
            out.append("block resign")
    return ", ".join(out)


# The driver's argument, what the guest hears, and lines its log must have.
_BRIDGE_RUNS = [
    ("the first time: a resign, then the active -- none of it reaches the guest, and it is remembered",
     "first", "- | answered: localNetwork | held: 1 then 0",
     ["ios32: DNSServiceBrowse may put up the system's local network prompt, which the guest's iOS never showed",
      "ios32: the guest is not told applicationWillResignActive:: the launcher resigned active",
      "ios32: the guest is not told applicationDidBecomeActive: either: the system's local network prompt was "
      "answered after", "(5 calls of the guest's observers held with the resign let go)"]),
    ("the first time: a resign, then the background -- the held resign, its observers in their order, then "
     "the background; nothing remembered",
     "background",
     "delegate resign, early resign, late resign, resign-only bare, any resign, block resign, "
     + "early background, delegate background, late background, any background, "
     + _all_told("foreground", "active") + " | answered: (none) | held: 1 then 0",
     ["ios32: the launcher went to the background",
      "ios32: telling the guest applicationWillResignActive: (held "]),
    ("answered before: every one told as it comes",
     "answered", _all_told("resign", "active") + " | answered: localNetwork | held: 0 then 0",
     ["ios32: DNSServiceBrowse: the system's local network prompt was answered before"]),
    ("a guest that made no such call: every one told",
     "unused", _all_told("resign", "active") + " | answered: (none) | held: 0 then 0", []),
    ("the guest's own post of a resign is its own; the system's after it is held",
     "own-post", _all_told("resign") + " | answered: localNetwork | held: 1 then 0", []),
    ("the session ends with the resign held: the active is told",
     "session-ends", _all_told("active") + " | answered: (none) | held: 1 then 0",
     ["ios32: the session ended with a resign held"]),
]


@tier("mac")
def check_the_bridge_holds_a_resign_for_a_system_prompt() -> None:
    """The bridge's part, run on Mac Catalyst's UIKit with the real notification centre.

    system_prompts.mm is compiled as it is, over a stand-in for the four
    members of ObjCBridge it reads, with observeAppLifecycle's observer and
    guest observers of each shape trampolineCall sees: a method handed the
    notification (registered before the host's and after it), a method handed
    nothing (matched by its registration), one registered for every name, and
    a block. Posted the way UIKit posts them, the guest hears nothing of a
    resign and active inside the window; on a background, the held resign is
    told the delegate and made again to each held observer in the order the
    centre called them, before the background; a remembered prompt, no call,
    the guest's own post and a session that ended are told as they come.
    """
    print("\nthe bridge holds a resign for a system prompt")
    built, runs = _run_bridge_driver([(how, None) for _, how, _, _ in _BRIDGE_RUNS])
    check("the part builds against the stand-in on Mac Catalyst's UIKit",
          (built.returncode if built else "timed out", built.stderr.strip()[-1500:] if built else ""),
          (0, ""))
    for name, how, want, lines in _BRIDGE_RUNS:
        out, err = runs.get(how, ("", ""))
        check(name, (out, [line for line in lines if line not in err]), (want, []))


def _run_bridge_driver(hows: list[tuple[str, str | None]]) -> tuple[object, dict[str, tuple[str, str]]]:
    """_BRIDGE_DRIVER with system_prompts.mm in it, built on Mac Catalyst's UIKit and run once an argument.

    Each run is given IOS32_BIOMETRY where its pair names a value, and has it
    taken away where it does not. The launcher's key is kept in the driver's
    memory (see keepTheKeyHere), and nothing is written where a person keeps
    their preferences.
    """
    import os
    part = ROOT / "core/src/bridge/objc_bridge/system_prompts.mm"
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    runs: dict[str, tuple[str, str]] = {}
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "prompts.mm"
        program.write_text(_BRIDGE_DRIVER.replace("//@@PART@@", part.read_text() if part.exists() else ""))
        exe = Path(tmp) / "prompts"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-fblocks", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks, "-I", str(ROOT / "core/include"),
                 "-framework", "UIKit", "-framework", "Foundation",
                 "-o", str(exe), str(program)], capture_output=True, text=True, timeout=900)
            for how, biometry in hows:
                if built.returncode != 0:
                    break
                env = {k: v for k, v in os.environ.items() if k != "IOS32_BIOMETRY"}
                if biometry is not None:
                    env["IOS32_BIOMETRY"] = biometry
                r = subprocess.run([str(exe), how], capture_output=True, text=True, timeout=120, env=env)
                runs[how] = (r.stdout.strip(), r.stderr)
        except subprocess.TimeoutExpired:
            built = None
    return built, runs


# The driver's argument, IOS32_BIOMETRY, what the guest hears and what the
# stand-ins of the frameworks were asked, and lines its log must have.
_FRAMEWORK_RUNS = [
    ("a Bluetooth manager made while the system has not asked: its resign and active are not told, nothing "
     "is kept, and NSObject's -init, which the stand-in inherits, is not touched",
     "bluetooth", None, "- | answered: (none) | held: 1 then 0 | notes: NSObject's -init kept, central made",
     ["ios32: -[CBCentralManager initWithDelegate:queue:] may put up the system's Bluetooth prompt, which the "
      "guest's iOS never showed",
      "the system's Bluetooth prompt was answered after", "and the system says whether it asks again"]),
    ("...and one made once the system has its answer: no window, every one told",
     "bluetooth-answered", None,
     _all_told("resign", "active") + " | answered: (none) | held: 0 then 0 | notes: NSObject's -init kept, "
     "central made",
     ["ios32: -[CBCentralManager initWithDelegate:queue:]: the system has asked about Bluetooth for the "
      "launcher before (CBManager.authorization 3), and asks nothing now"]),
    ("a read of another app's content on the general pasteboard: not told, and kept nowhere",
     "paste", None, "- | answered: (none) | held: 1 then 0",
     ["ios32: -[UIPasteboard string] may put up the system's paste prompt, which the guest's iOS never showed",
      "the system's paste prompt was answered after", "and may be asked again at the next such call"]),
    ("...and of the guest's own, after its write: no window, every one told",
     "paste-own", None, _all_told("resign", "active") + " | answered: (none) | held: 0 then 0", []),
    ("a biometric evaluation where the host may use Face ID: not told, and remembered; the framework's own "
     "-canEvaluatePolicy:error: asked first, and the reply its own, off the main thread",
     "faceid", None,
     "- | answered: faceID | held: 1 then 0 | notes: framework asked can 1, framework evaluated 1, "
     "reply YES 0 - not main",
     ["ios32: LocalAuthentication: the guest may use the host's biometry",
      "ios32: -[LAContext evaluatePolicy:localizedReason:reply:] may put up the system's Face ID prompt, "
      "which the guest's iOS never showed",
      "the system's Face ID prompt was answered after", "and is remembered"]),
    ("...where it has Touch ID: no window, every one told",
     "touchid", None,
     _all_told("resign", "active") + " | answered: (none) | held: 0 then 0 | notes: framework asked can 1, "
     "framework evaluated 1, reply YES 0 - not main",
     ["ios32: -[LAContext evaluatePolicy:localizedReason:reply:]: no window for the system's Face ID prompt: "
      "the host uses Touch ID or another, which asks nothing (biometry type 1, error 0)"]),
    ("IOS32_BIOMETRY=0: the biometric policy is an iPhone 5's -- NO and -6 of com.apple.LocalAuthentication, a "
     "reply of the same off the main thread, the framework not asked and nothing put up -- while the owner "
     "policy and an evaluation with no reason, which raises, go to the framework",
     "biometry-off", "0",
     _all_told("resign", "active") + " | answered: (none) | held: 0 then 0 | notes: "
     "can 1: NO -6 com.apple.LocalAuthentication, framework asked can 2, can 2: YES 0, "
     "reply NO -6 com.apple.LocalAuthentication not main, framework evaluated 1, reply YES 0 - not main",
     ["ios32: LocalAuthentication: the biometric policy is answered as an iPhone 5, which had no Touch ID "
      "(IOS32_BIOMETRY=0)",
      "ios32: -[LAContext canEvaluatePolicy:error:] answered as an iPhone 5, which had no Touch ID",
      "ios32: -[LAContext evaluatePolicy:localizedReason:reply:] answered as an iPhone 5, which had no Touch ID"]),
]


@tier("mac")
def check_the_frameworks_calls_open_the_other_kinds_windows() -> None:
    """A Bluetooth manager, the general pasteboard and LocalAuthentication, run through the part on Mac Catalyst.

    system_prompts.mm as it is, in the driver of
    check_the_bridge_holds_a_resign_for_a_system_prompt, handed stand-ins of
    the framework classes under the frameworks' names as a bind hands it the
    real ones (watchClassForSystemPrompts), and a stand-in of the general
    pasteboard as msgSend's arm hands it one (noteGuestPasteboardSend):
    nothing asks the system anything, and a resign and an active are posted
    the way UIKit posts them. A manager made while +[CBManager
    authorization] is NotDetermined, a read of another app's content and a
    biometric evaluation where the host may use Face ID each open their
    kind's window, and the guest hears nothing of the resign and active; a
    manager made once the system has its answer, a read of the guest's own
    content after its write, and an evaluation on a host with Touch ID open
    none. The kinds are kept as each kind is: Face ID in the launcher's
    defaults, Bluetooth and paste nowhere. With IOS32_BIOMETRY=0 the
    biometric policy is answered as an iPhone 5 with no Touch ID: NO and -6
    of com.apple.LocalAuthentication, and a reply of the same from a queue
    that is not the main one, the framework not asked; the owner policy and
    an evaluation with no reason (which the framework raises for) go on to
    it. A method the stand-in inherits is put in front of on the class alone.
    """
    print("\nthe frameworks' calls open the other kinds' windows")
    built, runs = _run_bridge_driver([(how, bio) for _, how, bio, _, _ in _FRAMEWORK_RUNS])
    check("the part builds against the stand-in on Mac Catalyst's UIKit",
          (built.returncode if built else "timed out", built.stderr.strip()[-1500:] if built else ""),
          (0, ""))
    for name, how, _, want, lines in _FRAMEWORK_RUNS:
        out, err = runs.get(how, ("", ""))
        check(name, (out, [line for line in lines if line not in err]), (want, []))


def _between(text: str, start: str, end: str) -> str:
    at = text.find(start)
    if at < 0:
        return ""
    stop = text.find(end, at + len(start))
    return text[at:stop if stop >= 0 else len(text)]


def _in_order(text: str, *parts: str) -> bool:
    at = [text.find(p) for p in parts]
    return min(at) >= 0 and at == sorted(at)


@tier("anywhere")
def check_the_lifecycle_reaches_the_guest_through_the_hold() -> None:
    """Every way the launcher's lifecycle reaches a guest asks the hold, and every call that may put a prompt up opens it.

    Read in the source, since none of it runs without a device's prompt:
    observeAppLifecycle's observer asks appEventToldToTheGuest before it tells
    the delegate, and no longer calls the delegate itself; trampolineCall asks
    withholdAppEventCall before a guest method or block runs, and before any
    of its other guards, which is the door the notification centre comes to
    the guest's own observers through; -[UIApplication applicationState] is
    answered Active while a resign is held. The calls that go on the local
    network open its window: GKSession's init and -setAvailable:, NSNetService's
    publish and resolve, NSNetServiceBrowser's search, MultipeerConnectivity's
    advertiser, browser, assistant and browser controller, DNS-SD's and
    CFNetService's register, browse and resolve, and a socket's connect,
    sendto, sendmsg and group joined, with their selectors behind msgSend's
    gate. A registration keeps its selector and name; the session's end lets a
    held resign go. And the launcher's Swift tells the guest nothing of its
    own: no Swift file sends the delegate's four or touches the key the bridge
    remembers a prompt under, so there is no second way round the hold.
    """
    print("\nthe lifecycle reaches the guest through the hold")
    src = read_source("core/src/bridge/objc_bridge.mm")
    observe = _between(src, "void ObjCBridge::observeAppLifecycle() {", "\n}\n")
    check("the host's observer asks the hold before it tells the delegate, and tells it one way",
          (_in_order(observe, "if (sel == @selector(applicationDidBecomeActive:)) {",
                     "if (!appEventToldToTheGuest((void*)note)) return;", 'tellGuestDelegate(sel, "");'),
           "((void (*)(id, SEL, id))imp)(" in observe),
          (True, False))
    call = _between(src, "void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {",
                    "\n}\n")
    check("trampolineCall asks before the guest runs, ahead of its other guards, of a method and a block",
          (_in_order(call, "const bool finished = b && (b->isShutDown() || b->isDead());",
                     "g_app_event_watch.load(std::memory_order_relaxed)",
                     "b->withholdAppEventCall(", "ContainerKindGuard container_kind;"),
           "const size_t at = t->block ? 1 : 2, n = t->shape->args.size();" in call,
           "b->withholdAppEventCall(nullptr, (void*)self_obj, t->selector.c_str(), false);" in call),
          (True, True, True))
    raw = (ROOT / "core/src/bridge/objc_bridge.mm").read_text()
    check("the part is in the file once, after the Bonjour types that call it and before trampolineCall",
          (raw.count('#include "objc_bridge/system_prompts.mm"'),
           _in_order(raw, '#include "ios32/system_prompt_hold.h"', '#include "objc_bridge/bonjour_types.mm"',
                     '#include "objc_bridge/system_prompts.mm"', '#include "objc_bridge/trampoline_call.mm"')),
          (1, True))
    body2 = read_source("core/src/bridge/objc_bridge/msgsend_body_2.mm")
    state = _between(body2, 'strcmp(sel_name, "applicationState") == 0', "#endif")
    check("-[UIApplication applicationState] is Active while a resign is held, where UIKit's own answers",
          ("appEventResignHeld()" in state, "classDescendsFrom(receiverNativeClass(), [UIApplication class])" in state,
           "guest_imps_.count" in state, "returnToGuest(interpreter, 0);  // UIApplicationStateActive" in state),
          (True, True, True, True))
    opened = sorted(set(re.findall(r'noteGuestBonjourUse\(\s*"([^"]+)"', body2)) |
                    set(re.findall(r'"(-\[MC[A-Za-z]+ [A-Za-z:]+\])"', body2)) |
                    set(re.findall(r'"(-\[NSNetService (?:publish|resolve)[A-Za-z:]*\])"', body2)))
    check("msgSend opens the window at each Objective-C call that goes on the local network",
          opened,
          sorted(["-[GKSession initWithSessionID:displayName:sessionMode:]", "-[GKSession setAvailable:]",
           "-[MCAdvertiserAssistant start]", "-[MCBrowserViewController initWithBrowser:session:]",
           "-[MCBrowserViewController initWithServiceType:session:]",
           "-[MCNearbyServiceAdvertiser startAdvertisingPeer]", "-[MCNearbyServiceBrowser startBrowsingForPeers]",
           "-[NSNetService publish]", "-[NSNetService publishWithOptions:]", "-[NSNetService resolve]",
           "-[NSNetService resolveWithTimeout:]", "-[NSNetServiceBrowser searchForServicesOfType:inDomain:]"]))
    check("...sure only where it browses or advertises",
          ('gkSessionServiceType(session), false);' in body2,
           'noteGuestBonjourUse("-[GKSession setAvailable:]", gkSessionServiceType(text), true);' in body2,
           '"-[NSNetService resolve]",\n                                    text, false);' in body2,
           '"-[NSNetService publish]",\n                                    text, true);' in body2),
          (True, True, True, True))
    gate = _between(read_source("core/src/bridge/objc_bridge/selectors_slots_settings.mm"),
                    "static bool msgSendSpecialName(const char* n) {", "\n}\n")
    check("...whose selectors are behind msgSend's gate",
          [s for s in ('"setAvailable:"', '"publish"', '"publishWithOptions:"', '"resolve"',
                       '"resolveWithTimeout:"', '"startAdvertisingPeer"', '"startBrowsingForPeers"', '"start"',
                       '"initWithServiceType:session:"', '"initWithBrowser:session:"', '"applicationState"',
                       '"searchForServicesOfType:inDomain:"', '"initWithSessionID:displayName:sessionMode:"')
           if s not in gate], [])
    dnssd = read_source("core/src/bridge/libc_bridge/call_later_dnssd_fts_private.mm")
    network = read_source("core/src/bridge/cg_bridge/network.mm")
    check("DNS-SD and CFNetService open it before they go on the network",
          (_in_order(dnssd, 'noteGuestBonjourUse("DNSServiceBrowse", type, true);', "DNSServiceBrowse(\n"),
           _in_order(dnssd, 'noteGuestBonjourUse("DNSServiceResolve", type, false);', "DNSServiceResolve(\n"),
           _in_order(dnssd, 'noteGuestBonjourUse("DNSServiceRegister", type, true);', "DNSServiceRegister(\n"),
           _in_order(network, 'noteGuestBonjourUse("CFNetServiceRegisterWithOptions", listed_as, true);',
                     "CFNetServiceRegisterWithOptions(svc, options, &e)"),
           _in_order(network, 'noteGuestBonjourUse("CFNetServiceResolveWithTimeout", listed_as, false);',
                     "CFNetServiceResolveWithTimeout(svc, timeout, &e)"),
           _in_order(network, 'noteGuestBonjourUse("CFNetServiceBrowserSearchForServices", listed_as, true);',
                     "CFNetServiceBrowserSearchForServices(browser, domain, type, &e)")),
          (True, True, True, True, True, True))
    sockets = read_source("core/src/bridge/libc_bridge/call_sysctl_sockets.mm")
    check("...and so does a socket, at an address on the local network, before it sends or joins",
          (_in_order(sockets, 'noteGuestLocalAddress("connect",', "::connect(static_cast<int>(fd)"),
           _in_order(sockets, 'noteGuestLocalAddress("sendto",', "return ::sendto(static_cast<int>(fd)"),
           _in_order(sockets, 'noteGuestLocalAddress("sendmsg",', "struct msghdr m {};"),
           _in_order(sockets, "option == IP_ADD_MEMBERSHIP", "option == IPV6_JOIN_GROUP",
                     'joins4 ? "setsockopt(IP_ADD_MEMBERSHIP)" : "setsockopt(IPV6_JOIN_GROUP)",',
                     "if (::setsockopt(static_cast<int>(fd), level, option, p,")),
          (True, True, True, True))
    bonjour = _between(src, "void noteGuestBonjourUse(const char* asker, const std::string& type,", "\n}\n")
    check("...sure only for a type the launcher lists, which is the only kind the system is known to ask about",
          _in_order(bonjour, "bonjourListing(type, &listed);",
                    "guestMayRaiseSystemPrompt(SystemPrompt::LocalNetwork, asker, listed && browses_or_advertises);"),
          True)
    raise_ = _between(src, "void guestMayRaiseSystemPrompt(SystemPrompt kind, const char* by, bool sure) {",
                      "\n}\n")
    check("...and a packet once the kind is settled costs two loads",
          raise_.find("if (g_prompt_settled.load(std::memory_order_relaxed) & systemPromptBit(kind)) return;")
          < raise_.find("std::lock_guard") and "g_prompt_settled.load" in raise_, True)
    note = _between(src, "void ObjCBridge::noteRegistration(void* receiver, const char* sel_name,", "\n}\n")
    check("a notification observer's record keeps its selector and the name it observes",
          ("r.selector = (const void*)args[3];" in note, "r.any_name = true;" in note,
           "frameworkUTF8(name)" in note),
          (True, True, True))
    shutdown = read_source("core/src/bridge/objc_bridge/class_lookup_appearance_shutdown.mm")
    check("the session's end lets a held resign go, after the host's observers are off",
          _in_order(shutdown, "lifecycle_observers_.clear();", "endAppEventHold();"), True)
    swift = {p.name: p.read_text() for p in sorted((ROOT / "ios32").glob("*.swift"))}
    told = sorted(n for n, t in swift.items()
                  if re.search(r"application(WillResignActive|DidBecomeActive|DidEnterBackground|"
                               r"WillEnterForeground)\(", t) or "systemPromptsAnswered" in t)
    check("the launcher's Swift tells the guest none of the four itself, and leaves the key to the bridge",
          (len(swift) > 10, told), (True, []))


@tier("anywhere")
def check_the_other_kinds_are_wired_where_the_guest_reaches_them() -> None:
    """Bluetooth, paste and Face ID open their windows where a guest's call reaches the framework.

    Read in the source, since none of it runs without a device's prompt.
    A framework class the guest is handed -- bound to an import, or answered
    to objc_getClass or NSClassFromString -- is given to
    watchClassForSystemPrompts, which watches CBCentralManager's and
    CBPeripheralManager's three initialisers and LAContext's two evaluations
    and -canEvaluatePolicy:error:, by putting a method in front of each on
    the class itself. A send to the general pasteboard is told
    noteGuestPasteboardSend in msgSend past every guest implementation and
    before the framework's method is looked up, behind a bit of the
    selector's cache that pasteboardSend's names set, so that -string and
    -image cost nothing more where they go to anything else. GKSession opens
    no Bluetooth window: nothing says today's GameKit asks about Bluetooth
    for it. The keychain's biometric read asks the system nothing, because
    the guest's keychain is a store of its own. IOS32_BIOMETRY is read in
    one place, and docs/debugging.md names it. The launcher's two Info.plists carry the same
    NSFaceIDUsageDescription, with its Japanese in InfoPlist.xcstrings beside
    Bluetooth's, and the device probe asks LocalAuthentication in both its
    builds.
    """
    print("\nthe other kinds are wired where the guest reaches them")
    binds = read_source("core/src/bridge/objc_bridge/bind_classes.mm")
    check("a bound class is watched once it is found, as a capture device is asked about",
          _in_order(binds, "if (!cls) continue;  // keep the trap so a missing class fails by name",
                    'if (strcmp(want, "AVCaptureDevice") == 0) {',
                    "watchClassForSystemPrompts(want, (void*)cls);"), True)
    entry = _between(read_source("core/src/bridge/objc_bridge/dispatch_objc_entry_points.mm"),
                     'if (sym == "_objc_getClass" || sym == "_objc_lookUpClass" ||', "    }\n    }")
    check("...and so is one asked for by name",
          _in_order(entry, "cls = objc_getClass(substitutedClassName(",
                    "if (cls) watchClassForSystemPrompts(class_getName(cls), (void*)cls);",
                    "returnToGuest(interpreter, cls ? handleFor((void*)cls) : 0u);"), True)
    part = read_source("core/src/bridge/objc_bridge/system_prompts.mm")
    watch = _between(part, "void watchClassForSystemPrompts(const char* name, void* cls) {", "\n}\n")
    check("the classes watched, once each for the process",
          ('strcmp(name, "CBCentralManager") == 0' in watch, 'strcmp(name, "CBPeripheralManager") == 0' in watch,
           'strcmp(name, "LAContext") == 0' in watch, "if (watched & which) return;" in watch),
          (True, True, True, True))
    bt = _between(part, "void watchBluetoothManager(Class cls, const char* name) {", "\n}\n")
    made = _between(part, "void bluetoothManagerMade(id manager, const char* by) {", "\n}\n")
    check("a Bluetooth manager's three initialisers open the window, sure while the system has not asked",
          ('"init", "initWithDelegate:queue:"' in bt, '"initWithDelegate:queue:options:"' in bt,
           bt.count("bluetoothManagerMade(self, by);"),
           _in_order(made, 'sel_registerName("authorization")',
                     "if (answer == 0 /* CBManagerAuthorizationNotDetermined */) {",
                     "guestMayRaiseSystemPrompt(SystemPrompt::Bluetooth, by, true);")),
          (True, True, 3, True))
    front = _between(part, "bool putInFront(Class cls, SEL sel, IMP* was, id block) {", "\n}\n")
    check("...each put in front of on the class itself: added over an inherited method, set on its own",
          _in_order(front, "*was = method_getImplementation(m);",
                    "if (!class_addMethod(cls, sel, now, method_getTypeEncoding(m))) method_setImplementation(m, now);"),
          True)
    la = _between(part, "void watchLocalAuthentication(Class cls) {", "\n}\n")
    check("LAContext's evaluations open the Face ID window, an access control's as one that may ask",
          ('"evaluatePolicy:localizedReason:reply:"' in la, '"evaluateAccessControl:operation:localizedReason:reply:"'
           in la, '"-[LAContext evaluatePolicy:localizedReason:reply:]",\n                                          true);'
           in la, '"-[LAContext evaluateAccessControl:operation:localizedReason:reply:]",\n                    false);'
           in la),
          (True, True, True, True))
    check("...and the biometric policy is an iPhone 5's where the guest may not use the host's biometry",
          ("if (policy == kLAPolicyBiometrics && !guestBiometryOn()) {" in la,
           "const bool withheld = policy == kLAPolicyBiometrics && !guestBiometryOn();" in la
           and "if (withheld && has_reason && reply) {" in la,
           "dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{" in la),
          (True, True, True))
    core = "".join(p.read_text() for p in sorted((ROOT / "core").rglob("*")) if p.suffix in (".mm", ".h", ".cpp"))
    check("IOS32_BIOMETRY is read in one place, through guestBiometryAvailable, and docs/debugging.md names it",
          (core.count('getenv("IOS32_BIOMETRY")'),
           'static const bool on = guestBiometryAvailable(getenv("IOS32_BIOMETRY"));' in part,
           "`IOS32_BIOMETRY=0`" in read_source("docs/debugging.md")),
          (1, True, True))
    body6 = read_source("core/src/bridge/objc_bridge/msgsend_body_6.mm")
    arm = _between(body6, "    if ((cs.more & CachedSel::kPasteboardSend) &&", "#endif")
    check("msgSend tells the part of a send to the general pasteboard, past the guest's methods and before "
          "the framework's is looked up",
          (_in_order(body6, "hostInitIfRaw(receiver, (const void*)cls, sel_name);",
                     "    if ((cs.more & CachedSel::kPasteboardSend) &&",
                     "Method m = class_getInstanceMethod(cls, sel);"),
           "classDescendsFrom((const void*)cls, [UIPasteboard class])" in arm,
           "receiver == (id)[UIPasteboard generalPasteboard]" in arm,
           "noteGuestPasteboardSend((void*)receiver, cs.name);" in arm),
          (True, True, True, True))
    sends = read_source("core/include/ios32/objc_bridge/sends_classes.h")
    more = _between(sends, "            kLateCase = 1u << 0,", "        uint32_t more = 0;")
    check("...behind a bit of the selector's second word, set from pasteboardSend's names",
          ("kPasteboardSend = 1u << 5," in more, more.count("1u << 5"),
           "if (pasteboardSend(c.name) != PasteboardSend::Neither) c.more |= CachedSel::kPasteboardSend;"
           in read_source("core/src/bridge/objc_bridge/selectors_slots_settings.mm")),
          (True, 1, True))
    gk = read_source("core/src/bridge/objc_bridge/msgsend_body_2.mm") + read_source(
        "core/src/bridge/objc_bridge/bonjour_types.mm")
    check("GKSession opens the local network's window and no Bluetooth one",
          ("SystemPrompt::Bluetooth" in gk, "noteGuestBonjourUse(\"-[GKSession setAvailable:]\"" in gk),
          (False, True))
    keychain = _between(read_source("core/src/bridge/objc_bridge/dispatch_ivars_methods_security.mm"),
                        'if (sym.compare(0, 8, "_SecItem") == 0) {', "    }\n    }")
    check("the keychain is the guest's own store, so a biometric item's read puts nothing up",
          ("Ios32KeychainCopy(query, &result)" in keychain, "SecItemCopyMatching(" in keychain),
          (True, False))
    import json
    import plistlib
    plists = [plistlib.loads((ROOT / p).read_bytes()) for p in ("ios32/Info.plist", "ios32/Info-JIT.plist")]
    strings = json.loads((ROOT / "ios32/InfoPlist.xcstrings").read_text())["strings"]
    face = strings.get("NSFaceIDUsageDescription", {}).get("localizations", {})
    check("both Info.plists say why Face ID is asked for, in the words Bluetooth's are said in",
          [p.get("NSFaceIDUsageDescription") for p in plists],
          ["A guest app has asked for Face ID. It is used only by that app, while it is running."] * 2)
    check("...and InfoPlist.xcstrings says it in Japanese as Bluetooth's is",
          (face.get("en", {}).get("stringUnit", {}).get("value") == plists[0].get("NSFaceIDUsageDescription"),
           face.get("ja", {}).get("stringUnit", {}).get("value", "")),
          (True, "起動したアプリがFace IDを使おうとしています。Face IDを使うのはそのアプリだけで、動いている間だけです。"))
    case = ROOT / "tools/devprobe/cases/fw_localauth.m"
    text = case.read_text() if case.exists() else ""
    build = read_source("tools/devprobe/build.py")
    check("the device probe asks LocalAuthentication: canEvaluatePolicy in every run, an evaluation only in a "
          "launch of its own, and a build that says an SDK before iOS 8's says it has none",
          ("DP_CASE(fw_localauth_canevaluate, behaviour)" in text,
           "DP_ALONE_CASE(fw_localauth_evaluate, behaviour)" in text,
           "DP_ALONE_CASE(fw_localauth_owner, behaviour)" in text,
           "programSDKBefore8()" in text, '"LocalAuthentication",' in build),
          (True, True, True, True, True))

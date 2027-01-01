#import "guest_runtime.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreText/CoreText.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <UserNotifications/UserNotifications.h>
#import <Security/Security.h>

#include <algorithm>
#include <cmath>
#include <CommonCrypto/CommonDigest.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <vector>

#include <dlfcn.h>
#include <execinfo.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <unistd.h>

#include <cstdlib>
#include <exception>

#include <mach/mach.h>
#include <malloc/malloc.h>
#include <zlib.h>

#include "ios32/audio_bridge.h"
#include "ios32/cpu.h"
#include "ios32/engine.h"
#include "ios32/framework_object.h"
#include "ios32/gl_diff.h"
#include "ios32/gpu_time.h"
#include "ios32/host_bundle.h"
#include "ios32/host_defaults.h"
#include "ios32/image.h"
#include "ios32/leaving.h"
#include "ios32/libc_bridge.h"
#include "ios32/rust/image.h"
#include "ios32/metal_gl.h"
#include "jit_probe.h"
#include "ios32/objc_bridge.h"
#include "ios32/turn_coordinator.h"
#include "ios32/al_bridge.h"
#include "ios32/al_engine.h"
#include "ios32/rust/unzip.h"
// The block JIT, in a build that has one: `xcodebuild ... IOS32_JIT=1`. The
// project says IOS32_JIT=0 or 1 to every file; a build that says nothing has
// none.
#ifndef IOS32_JIT
#define IOS32_JIT 0
#endif
#if IOS32_JIT
#include "ios32/jit.h"
#endif
// ...and such a build's own NSLog, before anything here calls one.
#if IOS32_JIT
#include "log_under_debugger.h"
#endif
#if IOS32_ADDON
// The add-on's, in Swift, which a build without it has none of (the project's
// IOS32_ADDON_NOT_BUILT_0): PurpleDecryption, an app as the store sold it,
// decrypted by the system; PurpleScreen, whether the screen went dark, for an app
// that is left; and PurpleTweaks, which of the jailbreak's tweaks are for the app.
#import "ios32-Swift.h"
#include "../../tweak/standalone/hostroot.h"
const char* (*PurpleAddonRootPath)(const char* path) = nullptr;
#endif

using namespace ios32;

// The question asked again at the moment the guest shows its window; see the
// definition, after +reconsiderGuestRotation.
static void onGuestWindowShown(void* window);
static void onGuestControllerViewInItsWindow(void* window, void* controller);
static void lookWhoIsLeftInTheWindow();
static void turnForAPage(void* page, void* presenter, bool up);

namespace {

constexpr uint32_t kStackTop = kGuestStackTop;
constexpr uint32_t kStackSize = kGuestStackSize;
constexpr uint32_t kInitialSp = kStackTop - 1024;

// The live session. Never deleted -- see the note in guest_runtime.h.
struct Session {
    Image* image = nullptr;
    // The app's own Frameworks, loaded beside it. Swift apps carry their whole
    // runtime this way; an app with no Frameworks has none of these and loads
    // exactly as it always did.
    std::vector<Image*> libraries;
    // Where each of those is in the app's bundle; nothing for one that is not
    // the app's. And how many, at the end, the app opens itself as it runs.
    // See LibcBridge::setOwnLibraries.
    std::vector<std::string> library_files;
    size_t later = 0;
    // How many of those, at the front, a person asked to be injected. See
    // userModsDylibDirectory.
    size_t injected = 0;
    GuestMemory* memory = nullptr;
    Loader* loader = nullptr;
    ObjCBridge* bridge = nullptr;
    Interpreter* interpreter = nullptr;
#if IOS32_JIT
    // The session's JIT, where it runs in one (IOS32_ENGINE=jit): made before
    // the first interpreter of the session, each of which takes it as it is
    // made -- the main context's, every callback's, every guest thread's --
    // and destroyed where the image is given back, and not before: its blocks
    // are of the image's records, and are run by whatever of the session can
    // still run. See reclaimSession.
    Jit* jit = nullptr;
#endif
    Ios32AppEntry* app = nil;
    // The app's bundle id, copied rather than read through `app`: that entry
    // is the launcher's and is not retained here, and a session held back at
    // its stop can outlive the list it came from. See retireSession.
    std::string identifier;
};

Session* g_session = nullptr;

// What the running guest last asked the status bar to be, as a mask, and the
// block the launcher left to be told when it changes. Zero until the guest
// says something: an app that never sets its own status bar orientation is one
// UIKit was rotating, and for that the Info.plist is still the answer.
UIInterfaceOrientationMask g_declared_mask = 0;
// The running app's declared orientation, read from its Info.plist once a
// session rather than at every question: the launcher's follower asks whether
// the guest turns itself twice a second. Cleared with g_declared_mask. See
// runningAppsOrientationName.
NSString* g_running_orientation_name = nil;
// The way the device was held as the next app was tapped -- the orientation
// the launcher's scene was in, as a UIInterfaceOrientation, 0 where it has not
// said -- and the orientation the running app is turned to at once after its
// launch, 0 for none: an app that starts upright and names a landscape is
// turned to the way the device is held, as UIKit of its day turned it. See
// +setHeldOrientation:, guestLaunchTurn and +turnWithTheDeviceAtTheLaunch.
NSInteger g_held_orientation = 0;
int g_launch_turn = 0;
// Whether the launcher follows the device for the running app, which is from its launch's
// end on, and what the app set its device to before that, a UIDeviceOrientation: 0 for
// nothing, which is left alone. See onGuestSetsItsDevice.
bool g_following_the_device = false;
int g_device_set_in_the_launch = 0;
// Where the app's own setting of its device last turned it, while the device is held
// another way: no turn of the scene. 0 for none.
int g_turned_by_the_guest = 0;
// The same where it was for a page that came or went, and the device is held as it was: see
// turnForAPage.
int g_turned_for_a_page = 0;
// The session whose app is in landscape for a controller that came after the first one's view had
// gone, 0 for none: see turnForTheControllerLeftInTheWindow.
uint64_t g_turned_for_a_later_one = 0;
void (^g_device_set_handler)(NSInteger) = nil;
// Set while a controller is asked, for the rule a guest is turned by, which
// orientations it accepts. A controller may turn its app itself as it is
// asked -- cocos2d's director does, and sets the status bar to the
// orientation asked -- and a question put for the rule's sake is no turn of
// the device: what the guest says inside it does not turn the host (see
// onGuestOrientation), and the orientation it is told is asked last, so that
// is where such a guest ends.
bool g_asking_the_turn = false;
void (^g_orientation_handler)(UIInterfaceOrientationMask) = nil;
void (^g_chrome_handler)(void) = nil;
void (^g_status_bar_handler)(BOOL) = nil;
void (^g_runs_in_launch_handler)(void) = nil;
void (^g_exited_handler)(int) = nil;
void (^g_upright_window_handler)(UIWindow*) = nil;

// Whether this session has already put the rotation question to the guest's own
// view controller. See +reconsiderGuestRotation, which asks it once and acts on
// the answer; until a controller exists there is nothing to ask, so the flag is
// set by the answer rather than by the attempt.
bool g_asked_controller_rotation = false;

// Whether an app that leaves its orientation to its controller has set the bar
// to a landscape itself, in the upright screen it was given: it turns its own
// world, and is still that app once it sets the bar upright for a page.
bool g_turned_by_its_own_word = false;

// ...and whether the last time it was put, the guest could not take it. A
// declined question is not an answer; see askGuestController. The count bounds
// how often it is put again, and the session number tells a retry that its
// session has gone.
bool g_rotation_unanswered = false;
int g_rotation_retries = 0;
uint64_t g_session_number = 0;
void (^g_settle_handler)(void) = nil;

// Whether a conversion is in flight. Read and written only on the main thread,
// which is where buildImageFor: is called from and where it answers.
BOOL g_building = NO;

// ...and whether an .ipa is being unpacked, on the same terms.
BOOL g_installing = NO;

// The guest's 4 GiB, reserved once and reused by every session.
//
// One per session was the obvious arrangement and it does not work on a phone:
// iOS charges the process for a reservation whether or not a page of it is
// committed, and it will not give out a second one on top of the first, so the
// second app to be launched failed at `mmap`. Freeing the old one instead
// turned that into something worse -- a session's objects outlive it, the
// launcher goes on taking the guest's views apart for turns afterwards, and
// reading a header out of memory that has been handed back faults into a
// handler with no guest left to receive it, which spins with the screen
// frozen. Deferring the free only moved which stop it happened on.
//
// Reserving once and emptying it between sessions answers both: there is never
// a second reservation, and a pointer left over from the session before still
// lands on mapped memory.
GuestMemory* g_space = nullptr;

GuestMemory* guestSpace(std::string* err) {
    if (!g_space) {
        auto* memory = new GuestMemory();
        if (!memory->reserve(err)) {
            delete memory;
            return nullptr;
        }
        g_space = memory;
    } else {
        // All but the object heap. Everything else the last session had is the
        // last session's business, but its instances are still registered with
        // things the process shares -- UIKit's weak table of every view
        // controller ever made is the one that bites -- and those tables read
        // an object's class out of the object. Emptying the heap under them
        // left a class pointer made of whatever the next app wrote there.
        g_space->reset(kGuestHeapBase, kGuestHeapSize);
    }
    return g_space;
}

// Which guest a crash record should name, formatted now because the place it
// is written from cannot format anything -- see hookSignalsOnce. Empty when
// no guest is running, which is how a crash in a launcher sitting idle avoids
// being filed against whichever app was last played.
char g_crash_prefix[512];

void noteRunningGuest(Ios32AppEntry* app) {
    if (!app) {
        g_crash_prefix[0] = '\0';
        return;
    }
    snprintf(g_crash_prefix, sizeof g_crash_prefix, "%s\t%s\t",
             app.identifier.UTF8String, app.title.UTF8String);
}

// Formatted by vasprintf and handed to NSLog as UTF-8. NSLogv reads a %s
// argument in the system's 8-bit encoding rather than as UTF-8, so a bundle
// name in Japanese -- every one of these lines names a file or an app --
// came out as "‰ø∫„Å§„Å∞.app".
void logf(const char* fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char* text = nullptr;
    const int n = vasprintf(&text, fmt, ap);
    va_end(ap);
    if (n < 0 || !text) return;
    NSString* line = [[NSString alloc] initWithBytes:text
                                              length:static_cast<NSUInteger>(n)
                                            encoding:NSUTF8StringEncoding];
    if (!line) {
        line = [[NSString alloc] initWithBytes:text
                                        length:static_cast<NSUInteger>(n)
                                      encoding:NSISOLatin1StringEncoding];
    }
    free(text);
    NSLog(@"%@", line);
    [line release];
}

// The image and the interpreter of a session that is over, given back.
//
// Not the bridge, and not the memory: shutdown()'s note says why the first
// stays and g_space's says why the second is emptied rather than freed. What
// is left is the image, which can be a hundred-megabyte private file mapping, and
// the interpreter that was reading it. Both are reachable only through the
// bridge and both are read only by guest code that is running, so what decides
// this is not whether anything points at them but whether anything can execute
// again -- which is ObjCBridge::releaseGuestCode's question, not this one's.
//
// The loader stays. It is held by reference rather than by pointer, by the
// bridge and by every parked thread's interpreter, so there is nowhere to put
// a null and no second refusal to be had. What it holds does not stay: the
// import names and bind sites were a few hundred KB a session, kept for the
// life of the process, and nothing reads them once the guest cannot run. See
// Loader::releaseTables.
//
// Answers whether it could, because the one case that refuses -- a callback
// still inside the guest at the stop -- is worth another try later.
// A session's JIT, destroyed, with what it came to said: a log of a session
// that ran in the JIT says what the JIT made, and one whose JIT made nothing
// says that.
void retireJit(Session* s) {
#if IOS32_JIT
    if (!s->jit) return;
    const Jit::Stats st = s->jit->stats();
    // And what it held of the process's memory beside its code, by part,
    // which the footprint and host heap lines around this one say the whole
    // of: see Jit::heldSaid.
    const Jit::Holding held = s->jit->holding();
    logf("ios32: %s's JIT is gone with its image: it compiled %llu blocks of %llu "
         "guest instructions into %llu bytes of code, in %.1f ms, and put %llu "
         "faults inside a block back to their instruction%s%s",
         s->identifier.c_str(), (unsigned long long)st.blocks,
         (unsigned long long)st.records, (unsigned long long)st.code_bytes,
         st.emit_ns / 1e6, (unsigned long long)st.faults, Jit::heldSaid(held).c_str(),
         Jit::ranSaid(st).c_str());
    delete s->jit;
    s->jit = nullptr;
#else
    (void)s;
#endif
}

bool reclaimSession(Session* s) {
    if (s->bridge && !s->bridge->releaseGuestCode()) return false;
    // And every object the guest was ever handed, which the handle table held
    // for good: a session's decoded textures, its views and their layers, its
    // data. See ObjCBridge::releaseHandles.
    if (s->bridge) {
        // The guest's own instances first, whose views and layers hold some of
        // what the handles do. See ObjCBridge::tearDownGuestInstances.
        if (const size_t torn = s->bridge->tearDownGuestInstances())
            logf("ios32: took apart the %zu instances of the guest's own classes "
                 "still alive",
                 torn);
        // Timed, because a give-back that runs long is a stop that hangs and
        // says nothing; see the bound in releaseHandles.
        const CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
        if (const size_t let_go = s->bridge->releaseHandles())
            logf("ios32: let go of the %zu objects the session's handles held "
                 "in %.2f s",
                 let_go, CFAbsoluteTimeGetCurrent() - began);
        // And what both let go of, for a crash that comes after; see noteLetGo.
        ios32::publishLetGo();
    }
    // The profile's count array, if this session's image is what it counts;
    // see releaseProfileCounts.
    if (s->interpreter) ios32::releaseProfileCounts(s->interpreter->codeCount());
    delete s->interpreter;
    s->interpreter = nullptr;
    // The JIT with the image, and before it: a block is of the image's
    // records, and the test that let the image go is the test that nothing
    // of the session can run a block again. A session held back at its stop
    // keeps both, and the next session's blocks go after its own in the
    // process's code buffer.
    retireJit(s);
    delete s->image;
    s->image = nullptr;
    for (Image* lib : s->libraries) delete lib;
    s->libraries.clear();
    if (s->loader) s->loader->releaseTables();
    return true;
}

// Every session that would not let go, oldest first, each kept for the next
// chance.
//
// A list and not one slot. The slot this replaced kept the newest refusal and
// stopped asking about the one before it, whose image, interpreter and guest
// heap books then stayed for the life of the process however soon its call
// came back -- and on a phone, address space is the thing a long run of
// sessions runs out of first. See ImageRoom in image.cpp, and take a guest
// which is held back at every stop of its own: its frame callback turns the
// run loop itself, so the launcher's close arrives inside that callback and
// the session is retired with it still on the stack. It lets go a moment
// later, and is asked again at the next launch.
//
// The cost of asking is one turn each, and a session whose calls have all
// lent their turn across a blocking wait answers at once.
std::vector<Session*> g_unreclaimed;

// Every finished session goes through here, whether it ended at a stop or gave
// up part way through its launch. Called again at the start of the next launch
// with nothing of its own to offer, which is what gives the refused case its
// second try -- and it happens before the next image is opened, so the two are
// never mapped at once.
void retireSession(Session* s) {
    for (auto it = g_unreclaimed.begin(); it != g_unreclaimed.end();) {
        Session* held = *it;
        if (!reclaimSession(held)) {
            ++it;
            continue;
        }
        // Said, because the line at its stop said the opposite and a log
        // that only ever reports the refusal reads as a leak.
        logf("ios32: %s's session, held back at its stop, has let go; its "
             "image is unmapped",
             held->identifier.c_str());
        delete held;
        it = g_unreclaimed.erase(it);
    }
    if (!s) return;
    if (reclaimSession(s)) {
        delete s;
        return;
    }
    logf("ios32: a guest call is still in flight; its image stays mapped");
    g_unreclaimed.push_back(s);
}

// The sessions +stop has closed and not yet taken apart.
//
// UIKit keeps work for after the next Core Animation commit, and a stop puts
// some there: taking the guest's views out of its windows queues the
// -viewDidDisappear: of their controllers, run from UIKit's own run loop
// observer once the commit is done. +stop took the guest's instances apart in
// the same turn, before that observer had run, and the queued
// -viewDidDisappear: then asked a guest controller for its window: a weak
// reference into ivars that were no longer there, and the launcher died in
// objc_retain with the session it belonged to already over.
//
// So a stopped session waits for two of UIKit's flushes, as an adopted root
// waits for its appearance (see GuestChrome.afterUIKitFlushes), and is retired
// after them. A launch that comes first retires it at its start, with the
// sessions held back at their stop, before its own image is opened.
std::vector<Session*> g_closing;

void retireClosing() {
    std::vector<Session*> closing;
    closing.swap(g_closing);
    retireSession(nullptr);
    for (Session* s : closing) retireSession(s);
}

// Runs `then` on the main queue once UIKit has run the blocks it keeps for
// after a Core Animation commit, `flushes` times over. UIKit's commit observer
// is ordered 2000000 and the one that runs those blocks just after it; this
// one comes after both, as the main run loop is about to wait.
void afterUIKitFlushes(int flushes, dispatch_block_t then) {
    dispatch_block_t done = [then copy];
    __block int left = flushes;
    CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
        kCFAllocatorDefault, kCFRunLoopBeforeWaiting | kCFRunLoopExit, true, 3000000,
        ^(CFRunLoopObserverRef o, CFRunLoopActivity) {
          if (--left > 0) return;
          CFRunLoopRemoveObserver(CFRunLoopGetMain(), o, kCFRunLoopCommonModes);
          dispatch_async(dispatch_get_main_queue(), done);
        });
    if (!observer) {
        dispatch_async(dispatch_get_main_queue(), done);
        [done release];
        return;
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
    CFRelease(observer);
    [done release];
}

// A launch that gives up part way leaves the same things behind that a
// finished one does, and the session pointer is one of them: left set, the
// next launch is refused for "another app is already running" -- an app that
// failed to open once would make every app after it unlaunchable.
//
// The session that never opened. Reached before g_session is published, or --
// when the guest dies between the bridge coming up and its delegate running --
// immediately after the caller has unpublished it again, so this frees rather than
// retires: nothing outside can be holding any of it, which is the difference
// between this and retireSession.
void abandonSession(Session* s) {
    if (!s) return;
    delete s->interpreter;
    retireJit(s);
    delete s->loader;
    delete s->memory;
    delete s->image;
    delete s;
}

// The guest's own word for which way up it is drawing. UIInterfaceOrientation
// numbers the four; the mask numbers them as bits, so the conversion is a
// shift -- and anything outside the four is a value this cannot act on and is
// left to the Info.plist.
// The guest has built chrome of its own; the launcher settles it. Already on
// the main thread -- the bridge dispatches it there -- and already the once per
// turn that the bridge bounded it to.
void onGuestChrome() {
    if (g_chrome_handler) g_chrome_handler();
}

// The guest has changed one of its windows so that whether it is kept upright
// has changed; the launcher places it again. Already on the main thread, on a
// turn of the main queue of its own -- the bridge asks there -- and only for a
// window whose answer changed. See ios32::reconsiderUprightWindow.
void onGuestUprightWindow(void* window) {
    if (g_session && g_upright_window_handler) g_upright_window_handler((__bridge UIWindow*)window);
}

// A window has lost the root the launcher gave it, and there is another
// controller's view in it: settled again, on a turn of its own.
void onGuestRootLetGo() {
    const uint64_t session = g_session_number;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_session && g_session_number == session && g_settle_handler) g_settle_handler();
    });
}

// The guest has hidden or shown its status bar, and that is not what it had
// said before. Called from inside the guest's -setStatusBarHidden:, on
// whatever thread it sent that from, so the launcher is told on the main queue
// and out of this call, as the orientation is. Said in the log whether or not
// anyone listens: whether the guest hides its bar decides whether the host's
// is hidden over a guest the display's shape, and a device's log is the only
// account of that there is.
void onGuestStatusBar(bool shows) {
    logf("ios32: the guest %s its status bar now", shows ? "shows" : "hides");
    if (!g_status_bar_handler) return;
    void (^handler)(BOOL) = g_status_bar_handler;
    dispatch_async(dispatch_get_main_queue(), ^{ handler(shows ? YES : NO); });
}

// The guest is turning the main run loop and its launch has not come back.
// On the main thread, inside the guest call that asked for the turn, and once
// for the launch -- the bridge keeps all three. Said in the log because it
// changes what the launch looks like from then on: the lines of a boot that
// never ends are otherwise the lines of one that is merely slow.
void onGuestRunsInLaunch() {
    logf("ios32: the guest turns the main run loop inside its launch; it is in "
         "use from here, whether or not the launch returns");
    if (g_runs_in_launch_handler) g_runs_in_launch_handler();
}

// The guest has exited with a failing status. Called from whichever context
// the guest was running on -- the render callback, a worker -- so the handler
// is handed the main queue rather than trusted to find it, and the session is
// still up when it runs: stopping is the launcher's to do, in its own order,
// and this is only the news.
void onGuestExited(int status) {
    if (!g_exited_handler) return;
    void (^handler)(int) = [g_exited_handler retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        handler(status);
        [handler release];
    });
}

// A status bar orientation the guest's root controller may refuse; see
// ios32::aRootRefusesTheBarOrientation for why, and for which guests.
//
// The orientation comes on whichever thread the guest set the bar from, and
// the root is UIKit's to name and the guest's to ask, so the question is put
// from the main queue, out of the guest's own send, with the guest turn held
// as every rotation question is (see askGuestController). Until it is
// answered nothing is recorded and the host is not turned: an orientation
// the root refuses never becomes the guest's statement, which a later settle
// would turn the host by.
//
// g_bar_asked is the mask whose question is queued or being put, so that a
// guest that sets the bar at every frame queues one; g_bar_refused is the one
// last refused and g_bar_refused_at when, in nanoseconds of uptime: the
// same orientation is not asked about again for a second, and is after that,
// since the guest may have given its window another root by then. All three
// g_bar_allowed is the one the root has just been found to allow, set for
// the call that hears it and taken by that call. All four are a launch's and
// are cleared with g_declared_mask.
std::atomic<unsigned long> g_bar_asked{0};
std::atomic<unsigned long> g_bar_refused{0};
std::atomic<uint64_t> g_bar_refused_at{0};
std::atomic<unsigned long> g_bar_allowed{0};

// What the root the guest gave its window answers
// -supportedInterfaceOrientations with: 1 and the mask where it answered, 0
// where there is nothing to ask -- no window with a root, a root the
// launcher adopted for a window the guest gave none (see
// GuestChrome.adoptGuestRoots), or one with no answer of the guest's own,
// for which UIKit's is today's -- and -1 where the guest was busy and the
// question was declined, which is not an answer. Main thread.
static int whatTheGuestsRootAllows(UIViewController** who, unsigned long* allows) {
    ObjCBridge* const b = g_session ? g_session->bridge : nullptr;
    if (!b || b->isShutDown()) return 0;
    for (UIWindow* w in [Ios32Runtime guestWindows]) {
        UIViewController* root = w.rootViewController;
        if (!root) continue;
        if (ios32::isARootTheLauncherAdopted((__bridge const void*)w,
                                             (__bridge const void*)root))
            return 0;
        if (!b->guestImplements((__bridge void*)root, "supportedInterfaceOrientations"))
            return 0;
        GuestTurn turn(*b, 0.25);
        if (!turn.held()) return -1;
        const uint64_t before = b->mainDeclinedCalls();
        const unsigned long said = ((NSUInteger (*)(id, SEL))objc_msgSend)(
            root, @selector(supportedInterfaceOrientations));
        if (b->mainDeclinedCalls() != before) return -1;
        *who = root;
        // A guest's NSUInteger is the low word; what is above it is whatever
        // the register held.
        *allows = said & 0x1eul;
        return 1;
    }
    return 0;
}

void onGuestOrientation(int orientation);
bool onGuestSetsItsDevice(int device);

// Puts the question and acts on the answer. `tries` bounds how often it is
// put again to a guest too busy to take it; after that its silence is no
// refusal, and the orientation is heard as it always was.
static void askTheRootAboutTheBar(int orientation, uint64_t session, int tries) {
    const UIInterfaceOrientationMask mask =
        static_cast<UIInterfaceOrientationMask>(1u << orientation);
    if (!g_session || g_session_number != session) return;
    UIViewController* root = nil;
    unsigned long allows = 0;
    const int answered = whatTheGuestsRootAllows(&root, &allows);
    if (answered < 0 && tries > 1) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            askTheRootAboutTheBar(orientation, session, tries - 1);
        });
        return;
    }
    unsigned long asked = mask;
    g_bar_asked.compare_exchange_strong(asked, 0);
    if (answered > 0 &&
        ios32::aRootRefusesTheBarOrientation(orientation, ios32::guestLinkedSdkTold() < 6.0,
                                             allows)) {
        // Said when the refused orientation changes, not at every second a
        // guest that repeats itself is asked again.
        if (g_bar_refused.exchange(mask) != mask) {
            logf("ios32: the guest set the status bar to orientation %d, which %s, the "
                 "root controller it gave its window, does not allow (0x%lx); from iOS 6 "
                 "that call did nothing, so the host is not turned",
                 orientation, object_getClassName(root), allows);
        }
        g_bar_refused_at.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
        return;
    }
    g_bar_refused.store(0);
    // Heard where every orientation is heard, which takes this word for it.
    g_bar_allowed.store(mask);
    onGuestOrientation(orientation);
    g_bar_allowed.store(0);
}

void onGuestOrientation(int orientation) {
    // Any of the four, and LandscapeLeft among them: it is 4 and
    // LandscapeRight 3, and for a long time this returned for anything above
    // LandscapeRight. A guest that set the bar to LandscapeLeft was told so
    // by the bridge and never heard here, so its host stayed where its plist
    // put it. A guest can set the bar to 4 and turn its own views a quarter
    // in an upright window under a plist that says nothing: it was no app
    // that turns its own world, and was shown on its side in an upright
    // host. Another can say 3 and then 4 as its overlay comes up, and the host
    // stayed in the first. Which numbers are heard is
    // aGuestOrientationIsHeard's to say.
    if (!ios32::aGuestOrientationIsHeard(orientation)) return;
    // Said inside a question put for the rule a guest is turned by, which
    // was no turn of the device. See g_asking_the_turn.
    if (g_asking_the_turn) {
        logf("ios32: the guest set the status bar to %d as its controller was asked "
             "which way up it turns; that is not heard", orientation);
        return;
    }
    // Upside down is a turn a phone of today does not make: the scene of an
    // iPhone without a home button never presents PortraitUpsideDown, and
    // asked for it alone it is left between two shapes -- the launcher's own
    // window upright inside a landscape scene, and the guest's drawn a window's
    // width off to the side. The guest is still answered with what it set (see
    // noteGuestOrientation); what it draws for is left to its own plist.
    //
    // A Unity 3 game is the case. Unity 3 draws it for the LandscapeRight its
    // plist names, whatever the bar says, and the PlayRing SDK inside it sets
    // the bar upside down from -applicationDidBecomeActive -- on an iPad of the
    // time a hidden bar turning, and nothing else.
    if (orientation == UIInterfaceOrientationPortraitUpsideDown &&
        UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone) {
        logf("ios32: the guest says it is drawing upside down, which this phone "
             "never turns to; its plist decides");
        return;
    }
    const UIInterfaceOrientationMask mask =
        static_cast<UIInterfaceOrientationMask>(1u << orientation);
    if (mask == g_declared_mask) return;
    // An orientation a root controller could refuse -- a guest linked from
    // iOS 6, and the switch not off -- is the root's to answer first, from
    // the main queue: asked here of a root that allows every orientation but
    // this one, which is the question "could any root". This call returns,
    // and the orientation comes here again from askTheRootAboutTheBar once
    // the root is found to allow it. Every other guest is heard here and
    // now, as before.
    if (ios32::aRootRefusesTheBarOrientation(orientation, ios32::guestLinkedSdkTold() < 6.0,
                                             0x1eul & ~(1ul << orientation)) &&
        g_bar_allowed.exchange(0) != mask) {
        if (g_bar_refused.load() == mask &&
            clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - g_bar_refused_at.load() < NSEC_PER_SEC)
            return;
        if (g_bar_asked.exchange(mask) == mask) return;
        const uint64_t session = g_session_number;
        dispatch_async(dispatch_get_main_queue(), ^{
            askTheRootAboutTheBar(orientation, session, 20);
        });
        return;
    }
    g_declared_mask = mask;
    logf("ios32: the guest says it is drawing for orientation %d", orientation);
    if (!g_orientation_handler) return;
    void (^handler)(UIInterfaceOrientationMask) = g_orientation_handler;
    // On the main thread and out of this call: the guest is inside a message
    // send, and turning the host runs layout, which sends the guest more.
    dispatch_async(dispatch_get_main_queue(), ^{ handler(mask); });
}

#include "guest_runtime/host_places.mm"

// The unified log drops and rate-limits; a plain file in the app container is
// what actually survives a run for inspection afterwards.
NSString* logFilePath() {
    return [hostStore() stringByAppendingPathComponent:@"ios32.log"];
}

// Beside the log, and for the same reason: what the next process finds is the
// only account of a run that ended without one.
NSString* crashFilePath() {
    return [hostStore() stringByAppendingPathComponent:@"ios32-crash.txt"];
}

// Where the record goes, resolved at the first launch: a signal handler may
// open, write and close and very little else, and NSSearchPath and the
// allocator under it are both things it can find already locked by the thread
// it interrupted.
char g_crash_path[1024];

// IOS32_HOLD_ON_FATAL=seconds: how long a fatal signal leaves the process
// standing before it goes, read when the handler is installed because the
// handler may not call getenv. Long enough to ask it something from outside:
// `malloc_history <pid> <address>` under MallocStackLogging names who freed
// the object NSZombieEnabled has just caught being released again, which is
// the one question a crash in an autorelease pool pop cannot answer itself.
unsigned g_hold_on_fatal = 0;

// A copy of the log as it stands, left where a session that has just ended can
// be read without ending the process it ran in.
//
// A file the app has open cannot be copied off the device: `devicectl device
// copy from` answers with nought bytes for the live log every time, so reading
// a run has meant force-quitting first -- which is a round trip through the
// person holding the phone, and one they have to be asked for at exactly the
// moment they are in the middle of testing something. The copy is closed the
// instant it is made, so it copies. Taken at the end of a session because that
// is the moment the whole of a run exists and nothing more will be added to
// it.
void snapshotLog() {
    fflush(stderr);
    NSString* attic = logAttic();
    NSString* snap =
        [attic stringByAppendingPathComponent:@"ios32.session.log"];
    NSFileManager* fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:snap error:nil];
    NSError* err = nil;
    if (![fm copyItemAtPath:logFilePath() toPath:snap error:&err]) {
        NSLog(@"ios32: could not leave a copy of the log at %@: %@", snap, err);
        return;
    }
    NSLog(@"ios32: this run so far is also at %@", snap);
}

// The file itself: the runs before this one moved along, stderr pointed at a
// new one, and its first two lines. Apart from redirectLogToFile because a
// build with the JIT does this much before main (logFromTheStart, below),
// and the rest when the JIT's state is first asked for.
void openLogFile() {
    static bool done = false;
    if (done) return;
    done = true;
    // Several runs are kept, not one, because the interesting failure is
    // usually the one nobody can reproduce. A fault appeared on the first run
    // after an install -- a stage that would not advance, a result screen that
    // came up red -- and never again; by the time the phone
    // could be reached the restarts that followed had pushed that run out of
    // a single-generation rotation, and there was nothing left to read. One
    // spare is enough for a crash, which is looked at immediately. It is not
    // enough for "it happened once yesterday".
    //
    // Only the live one sits in Documents. The history goes under Library,
    // because Documents is the person's -- it holds `apps` and `data`, it is
    // open in the Files app, and a pile of rotated logs in there is clutter in
    // a directory they were told is theirs to arrange. Both are reachable with
    // devicectl either way.
    NSString* path = logFilePath();
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* attic = logAttic();
    [fm createDirectoryAtPath:attic
        withIntermediateDirectories:YES
                         attributes:nil
                              error:nil];
    // Numbered rather than stamped: a signal handler cannot format a date, the
    // ordering has to survive a clock that moved, and "the run before last" is
    // the question actually being asked.
    constexpr int kKeepLogs = 8;
    NSString* (^generation)(int) = ^(int n) {
        return [attic stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"ios32.%d.log", n]];
    };
    [fm removeItemAtPath:generation(kKeepLogs) error:nil];
    for (int n = kKeepLogs - 1; n >= 1; --n)
        [fm moveItemAtPath:generation(n) toPath:generation(n + 1) error:nil];
    [fm moveItemAtPath:path toPath:generation(1) error:nil];
    // The single spare this replaced, so it stops being mistaken for the run
    // before this one once the numbered set has started.
    [fm removeItemAtPath:[path.stringByDeletingPathExtension
                             stringByAppendingPathExtension:@"prev.log"]
                   error:nil];
    freopen(path.UTF8String, "w", stderr);
    setvbuf(stderr, nullptr, _IONBF, 0);
#if IOS32_JIT
    // From here on a line NSLog would leave out of the file, because a
    // debugger is attached, is written to it: log_under_debugger.h.
    g_log_is_the_file.store(true, std::memory_order_release);
#endif
    NSLog(@"ios32: log at %@ (the %d runs before this one are in %@)", path,
          kKeepLogs, attic);
    // When this copy was compiled. A device log is evidence about the build
    // that produced it and nothing else, and twice now a fix has been read as
    // ineffective from a log written by a binary that predated it: a build
    // that failed to relink left the previous product in place, the install
    // reported success because it did install something, and the missing log
    // lines were taken for the fix not working rather than for the fix not
    // being there. The stamp is the compiler's own, so it cannot agree with a
    // source tree it was not built from.
    // Two dates, because one of them lies. __DATE__ and __TIME__ are when
    // *this file* was compiled, and this file is not the one usually being
    // changed -- edit the bridge, rebuild, and the stamp stays where it was
    // while the binary around it is new. The executable's own timestamp is
    // when it was last linked, which is the fact worth having: it moves for
    // any change that reached the binary at all.
    NSString* linked = @"?";
    NSString* exe = hostBundle().executablePath;
    if (exe) {
        NSDate* when = [NSFileManager.defaultManager
            attributesOfItemAtPath:exe error:nil][NSFileModificationDate];
        if (when) {
            NSDateFormatter* f = [[NSDateFormatter alloc] init];
            f.dateFormat = @"yyyy-MM-dd HH:mm:ss";
            linked = [f stringFromDate:when];
            [f release];
        }
    }
    NSLog(@"ios32: linked %@ (this file compiled " __DATE__ " " __TIME__ ")",
          linked);
}

#if IOS32_JIT
// In a build with the JIT the log is the file from before main, and not from
// the first thing that happens to ask for it. What such a build is asked to
// account for happens as the process starts -- it may have been launched
// under the debugger that enables its JIT, and the first question of the
// JIT's state begins the making of the code buffer -- and a line said before
// the file was opened is in no file. A build without the JIT opens it where
// it did: at the first launch of a guest, or the first thing before one that
// has something to say.
__attribute__((constructor)) void logFromTheStart() {
    @autoreleasepool {
        openLogFile();
    }
}
#endif

void redirectLogToFile() {
    static bool done = false;
    if (done) return;
    done = true;
    openLogFile();
    // Whether this process may run code it generates itself. Asked once, here,
    // because the answer is a property of how this copy was signed and
    // launched rather than of the build -- a debugger attaching latches
    // CS_DEBUGGED on for the life of the process, so two launches of the same
    // binary on the same phone can differ. It decides whether a JIT could ever
    // be the fast path for an app added on the device, which can never have
    // recompiled code; see jit_probe.c for the two ways the obvious probe
    // answers wrongly.
    //
    // The line is the state of the JIT with every signal it was read from,
    // and from here on each thing the making of that state does is a line
    // too, said before it is done: on a device the last of them is a
    // breakpoint for a debugger to answer, and a log that ends on the line
    // before one says which step it was.
    jitStateLog([](const char* line) { NSLog(@"%s", line); });
}

#include "guest_runtime/diagnostics.mm"

#include "guest_runtime/bundles_mods.mm"

#include "guest_runtime/executable_bytes.mm"

#include "guest_runtime/guest_info.mm"

// What a stop was, in enough detail to act on. The reason alone leaves out
// the part that identifies it -- which import went unanswered, which address
// faulted, which instruction the interpreter does not have.
std::string stopSummary(const Interpreter& interpreter, const Loader& loader,
                        StopReason r) {
    char buf[192];
    switch (r) {
        case StopReason::ImportTrap: {
            uint32_t idx = interpreter.stopImport();
            snprintf(buf, sizeof buf, "%s %s", stopReasonName(r),
                     idx < loader.imports().size()
                         ? loader.imports()[idx].symbol.c_str() : "?");
            break;
        }
        case StopReason::MemoryFault: {
            // A fault inside the trap page is not a wild pointer: it is a
            // symbol nothing answered, being used as data rather than called.
            // Which symbol, though, is exactly what the address does not say.
            // The trap page is one slot per import, so a guest that took a
            // trap for a structure and reached a field of it faults some way
            // along -- a static initialiser that holds the trap for a structure
            // and stores eight bytes in lands on a slot that belongs to another
            // import, which may be bound and have nothing to do with it. Saying
            // "the unbound" of that name sent a whole investigation after the
            // wrong symbol, so this names the slot as a slot and leaves the
            // inference to the reader.
            const uint32_t idx = loader.importIndexForTrap(interpreter.faultAddr());
            if (idx != UINT32_MAX) {
                snprintf(buf, sizeof buf, "%s at %#x touching %#x, trap slot %u (%s)",
                         stopReasonName(r), interpreter.stopPc(), interpreter.faultAddr(), idx,
                         loader.imports()[idx].symbol.c_str());
            } else {
                snprintf(buf, sizeof buf, "%s at %#x touching %#x%s", stopReasonName(r),
                         interpreter.stopPc(), interpreter.faultAddr(),
                         nullPoisonNote(interpreter.faultAddr()));
            }
            break;
        }
        case StopReason::UnsupportedOp:
        case StopReason::SimdNotLowered:
            snprintf(buf, sizeof buf, "%s at %#x (%s)", stopReasonName(r),
                     interpreter.stopPc(),
                     interpreter.stopRecord() ? irOpName(interpreter.stopRecord()->op) : "?");
            break;
        default: {
            // A budget can end with the guest at a call out of it, whose
            // address says nothing and whose name says what it was doing.
            const uint32_t idx = loader.importIndexForTrap(interpreter.stopPc());
            snprintf(buf, sizeof buf, "%s at %#x%s%s%s", stopReasonName(r), interpreter.stopPc(),
                     idx != UINT32_MAX ? " (" : "",
                     idx != UINT32_MAX ? loader.imports()[idx].symbol.c_str() : "",
                     idx != UINT32_MAX ? ")" : "");
            break;
        }
    }
    return buf;
}

// Runs one guest function to completion, servicing import traps as they come.
StopReason runGuest(uint32_t addr, uint64_t budget, Interpreter* out,
                    const std::vector<uint32_t>& args = {}) {
    // The launch path enters the guest the same way a callback does, and has
    // to hold the same turn: the guest's delegate registers its notification
    // observers from in here, so from the first of them onwards a framework
    // may already be calling back on a thread of its own. See
    // ObjCBridge::takeGuestTurn().
    GuestTurn turn(*g_session->bridge, -1.0);
    out->cpu().sp() = kInitialSp;
    return runServingTraps(*out, addr, args, budget, [&](uint32_t import) {
        BridgeResult br = g_session->bridge->dispatch(*out, import);
        if (!br.handled) logf("ios32: %s", br.error.c_str());
        return br.handled;
    });
}

}  // namespace

@implementation Ios32AppEntry {
    NSString* _identifier;
    NSString* _title;
    NSString* _iconFilePath;
    NSString* _directory;
    NSString* _architectureName;
    Ios32AppState _state;
}
@synthesize identifier = _identifier, title = _title, iconFilePath = _iconFilePath;
@synthesize directory = _directory;
@synthesize version = _version, architectureName = _architectureName, state = _state;

- (instancetype)initWithIdentifier:(NSString*)identifier
                             title:(NSString*)title
                      iconFilePath:(NSString*)iconFilePath
                         directory:(NSString*)directory
                           version:(NSString*)version
                  architectureName:(NSString*)architectureName
                             state:(Ios32AppState)state {
    if ((self = [super init])) {
        _identifier = [identifier copy];
        _title = [title copy];
        _iconFilePath = [iconFilePath copy];
        _directory = [directory copy];
        _version = [version copy];
        _architectureName = [architectureName copy];
        _state = state;
    }
    return self;
}

// Asked of the path rather than kept alongside it, so that there is nowhere
// for the name and the directory it names to drift apart.
- (NSString*)bundleFileName {
    return _directory.lastPathComponent;
}

- (NSString*)convertedImagePath {
    return imagePathFor(_directory);
}

- (BOOL)runsAsPad {
    return guestRunsAsPad(_directory);
}
@end

NSNotificationName const Ios32JitStateDidChangeNotification = @"Ios32JitStateDidChange";

@implementation Ios32JitState {
    Ios32JitStateKind _kind;
    Ios32JitWants _waitsFor;
    NSString* _runtimeWords;
}
@synthesize kind = _kind, waitsFor = _waitsFor, runtimeWords = _runtimeWords;

- (instancetype)initWithState:(const JitState&)state {
    if ((self = [super init])) {
        switch (state.kind) {
        case JitNotBuilt:
            _kind = Ios32JitStateKindNotBuilt;
            break;
        case JitNever:
            _kind = Ios32JitStateKindNever;
            break;
        case JitWaitingForDebugger:
            _kind = Ios32JitStateKindWaitingForDebugger;
            break;
        case JitReady:
            _kind = Ios32JitStateKindReady;
            break;
        case JitFailed:
            _kind = Ios32JitStateKindFailed;
            break;
        }
        switch (state.wants) {
        case JitWantsNothing:
            _waitsFor = Ios32JitWantsNothing;
            break;
        case JitWantsDebugger:
            _waitsFor = Ios32JitWantsDebugger;
            break;
        case JitWantsDebuggerToPrepare:
            _waitsFor = Ios32JitWantsDebuggerToPrepare;
            break;
        }
        _runtimeWords = [@(state.said) copy];
    }
    return self;
}

- (void)dealloc {
    [_runtimeWords release];
    [super dealloc];
}
@end

@implementation Ios32Crash {
    NSString* _identifier;
    NSString* _title;
    Ios32CrashKind _kind;
    NSString* _detail;
}
@synthesize identifier = _identifier, title = _title, kind = _kind;
@synthesize detail = _detail;

- (instancetype)initWithIdentifier:(NSString*)identifier
                             title:(NSString*)title
                              kind:(Ios32CrashKind)kind
                            detail:(NSString*)detail {
    if ((self = [super init])) {
        _identifier = [identifier copy];
        _title = [title copy];
        _kind = kind;
        _detail = [detail copy];
    }
    return self;
}
@end

namespace {

void (^g_crash_handler)(Ios32Crash*) = nil;

BOOL readImageHeader(NSString* path, ios32::PackedImageHeader* out);  // image_store.mm

// What the bridge calls the instant a guest run dies. Everything it does has
// to be safe from inside a UIKit callback that is still half way through, so
// it does the one thing that is: it says so later.
//
// The session is left standing. It has already stopped answering -- see
// ObjCBridge::noteGuestDeath -- and taking it apart is the launcher's, from a
// clean turn of the run loop, through the same +stop the back button uses.
// Doing it from here would mean hiding and releasing the guest's windows
// while UIKit is inside a method of one of them, which is a crash of exactly
// the kind this whole path exists to stop having.
// Whether a converted image is one this host can still open. The version in
// the header is a refusal, not a warning: a stale image fails at launch with
// nothing on that path offering to rebuild it, and the app sits there looking
// installed. Answering no here puts it back through conversion, which is the
// whole meaning of a version bump -- the lowering changed, so what was
// converted under the old one says something different now.
BOOL imageIsCurrent(NSString* path, NSString* binary) {
    // The whole header, because the lowering revision is its last word and the
    // format version its third. Both have to agree: one says the host can read
    // the image, the other says the IR inside it came from this lowering. An
    // image that only satisfies the first loads perfectly and then stops the
    // guest on an instruction the current converter would have lowered.
    ios32::PackedImageHeader packed;
    if (!readImageHeader(path, &packed)) return NO;
    const ios32::ImageHeader* hdr = &packed.image;
    if (hdr->version != ios32::kImageVersion ||
        hdr->lowering != ios32::kLoweringRevision) {
        return NO;
    }
    // And an image of a prebound binary converted before its self-binds were
    // read the way dyld reads them, which put each of those pointers at twice
    // its address. The narrow version of a lowering bump, like the stand-in
    // count below: only an image that lacks kFlagPrebindingAddends and whose
    // binary has such a pointer is converted again, and the header-only look
    // in ios32_image_prebinding_fixes_for keeps that cheap for every app that is not prebound.
    if (!(hdr->flags & ios32::kFlagPrebindingAddends) && binary.length) {
        NSData* mach = [NSData dataWithContentsOfFile:binary
                                              options:NSDataReadingMappedIfSafe
                                                error:nil];
        const uint32_t fixes = mach.length ? ios32_image_prebinding_fixes_for(
                                                 (const uint8_t*)mach.bytes, (size_t)mach.length)
                                           : 0;
        if (fixes) {
            NSLog(@"ios32: %@ was converted before %u pointer(s) of its prebound "
                  @"binary were read as dyld reads them; converting it again",
                  path.lastPathComponent, fixes);
            return NO;
        }
    }
    // And the third thing a stale image can be: one whose substitution table
    // is missing a name this host has since learned.
    //
    // Nothing else can see it. The format has not moved, the lowering has not
    // moved, the image loads perfectly -- and the stand-in is simply not
    // registered, so the app interprets a library this host answers for and
    // says nothing about it. A guest whose cascade evaluator is a third of
    // every instruction it runs is the case: the name reached the list after
    // the app had been converted, and two runs went by at the old speed.
    //
    // The alternative was raising kLoweringRevision, which answers this by
    // marking every app on the device as needing conversion and refusing to
    // launch any of them until a person presses a button. See the note beside
    // that constant: this is the narrow version of the same question, asked
    // per app, and it re-converts exactly the apps that would gain something.
    //
    // Skipped for an image from before the table existed -- that one is
    // already reported at boot and is not made worse by being left alone --
    // and for an app whose binary cannot be found or read, where the honest
    // answer is to leave the image as it is rather than to re-convert on the
    // strength of a file nobody could parse.
    if (!hdr->off_standin || !binary.length) return YES;
    NSData* mach = [NSData dataWithContentsOfFile:binary
                                          options:NSDataReadingMappedIfSafe
                                            error:nil];
    if (!mach.length) return YES;
    const uint32_t want = ios32_image_substitution_count_for(
        (const uint8_t*)mach.bytes, (size_t)mach.length);
    // A binary that does not parse is no reason to convert anything again.
    if (want == UINT32_MAX) return YES;
    const uint32_t have = packed.n_standin;
    if (have >= want) return YES;
    NSLog(@"ios32: %@ was converted when this host had %u stand-in(s) for it "
          @"and now has %u; converting it again",
          path.lastPathComponent, have, want);
    return NO;
}

// Kept out of iCloud and out of a computer's backup, both of which honour the
// same resource key and the same extended attribute behind it.
//
// An image is derived. It is rebuilt from the app's own binary by pressing one
// button, and it can be a good part of what this app keeps: tens of megabytes
// for a large guest, against a `.app` that is already in the backup. A backup that carries the image is carrying the app's
// code a second time, in a form only this host can read and only this version
// of this host can read.
//
// Per item, which is how the attribute works; a directory carries it for
// everything inside. The store, images -- each app's image in images/X_app,
// the libraries' in images/lib, images/mods/<id> and images/system -- is a
// plain directory and is excluded whole, by makeImagesRoot and nowhere else.
//
// Failures are silent. Being backed up is not a reason to refuse to run.
void excludeFromBackup(NSString* path) {
    if (!path.length) return;
    NSURL* url = [NSURL fileURLWithPath:path];
    [url setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
}

// Which slice the conversion took, out of the image the conversion wrote. Nil
// for an app that has no image yet, which is the honest answer: the rule that
// picks a slice is in macho.cpp and nothing runs it until a conversion does.
NSString* imageArch(NSString* path) {
    ios32::PackedImageHeader packed;
    if (!readImageHeader(path, &packed)) return nil;
    const ios32::ImageHeader* hdr = &packed.image;
    if (hdr->version != ios32::kImageVersion) return nil;
    switch (hdr->cpu_subtype) {
        case 6: return @"armv6";
        case 9: return @"armv7";
        case 11: return @"armv7s";
        default: break;
    }
    return [NSString stringWithFormat:@"arm?%u", hdr->cpu_subtype];
}

void onGuestDeath(ObjCBridge::Death kind, const char* detail) {
    Session* s = g_session;
    if (!s || !s->app) return;
    // A pool of its own, because a callback can arrive on a framework's own
    // thread and such a thread need not have one -- see noteOffMainCall. The
    // crash outlives the drain all the same: dispatch copies the block here
    // and now, and a copied block retains what it captured.
    @autoreleasepool {
        logf("ios32: %s died: %s", s->app.identifier.UTF8String, detail);
        Ios32Crash* crash =
            [[[Ios32Crash alloc] initWithIdentifier:s->app.identifier
                                              title:s->app.title
                                               kind:kind == ObjCBridge::Death::Exception
                                                        ? Ios32CrashKindException
                                                        : Ios32CrashKindMemoryFault
                                             detail:@(detail)] autorelease];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_crash_handler) g_crash_handler(crash);
        });
    }
}

#include "guest_runtime/migrations.mm"

#include "guest_runtime/image_store.mm"

#include "guest_runtime/leaving.mm"

}  // namespace

#include "guest_runtime/from_outside.mm"

@implementation Ios32Runtime

#include "guest_runtime/runtime_catalog_install.mm"

#include "guest_runtime/runtime_launch.mm"

#include "guest_runtime/runtime_rotation.mm"

// Defined below onGuestWindowShown, which is the one that calls it.
static void turnAWindowShownOnTheLandscapeScreen(UIWindow* w);
static UIView* glViewOfAWindowTheLandscapeScreenTurns(UIWindow* w, UIViewController* vc);
static bool theErasTurnIsOn(UIView* v);

// Whether the turn UIKit of the day made of the first controller's view, `v`, as
// it went into `w` is owed to one of another size or under another transform
// than a turn starts from: it set both outright (fw.turned.own.* on an iPhone 5;
// see ios32::aFirstViewIsSetOutright). Straight in the window, or its root's,
// whose size today's UIKit has seen to and whose transform it has not. A game can load its GL view from a nib in
// pixels, 960x640, and put a quarter turn on it, and draw 960x640 pixels into
// what it has after -addSubview:, which is 480x320 at two pixels a point; left
// alone, that was a quarter of its surface, on its side.
static bool theTurnSetsItOutright(UIWindow* w, UIView* v) {
    if (!v || (v.superview != w && w.rootViewController.viewIfLoaded != v) || theErasTurnIsOn(v))
        return false;
    const CGAffineTransform t = v.transform;
    const CGSize had = v.bounds.size, around = w.bounds.size;
    return ios32::aFirstViewIsSetOutright(t.a, t.b, t.c, t.d, t.tx, t.ty, had.width, had.height,
                                          around.width, around.height);
}

// Makes such a view the window's own, level: upright in an upright window, for
// the turn to be made from there, and in one that is the long side across
// already that is the turn. For a controller that has said yes to the landscape
// and whose view takes a transform.
static void makeItTheWindowsOwnLevel(UIWindow* w, UIViewController* vc) {
    UIView* const v = vc.viewIfLoaded;
    const CGSize had = v.bounds.size;
    const bool level = CGAffineTransformIsIdentity(v.transform);
    v.transform = CGAffineTransformIdentity;
    v.frame = w.bounds;
    logf("ios32: %s's %s was %s, %s, as it went into its window; UIKit's turn set both "
         "outright, and it is %s", object_getClassName(vc), object_getClassName(v),
         NSStringFromCGSize(had).UTF8String, level ? "level" : "turned by the app",
         NSStringFromCGSize(v.bounds.size).UTF8String);
}

// The controller whose view has just gone into a window of an app whose
// window the launcher turns.
//
// Such an app has the upright screen and an upright window, turned as a
// whole by the launcher the way the device was held, and nothing is left to
// decide about either. What UIKit of its day did was turn the view of the
// window's controller, where that controller accepted the landscape:
// -willRotate, the bounds the long side across with a quarter rotation,
// -willAnimateRotation and -didRotate. The bridge makes that turn
// (ObjCBridge::tellControllerWhichWayUp), and made it on the next turn of
// the main queue -- which, for a window filled from the launch callback, is
// after the callback has returned.
//
// When UIKit made it is the whole of this. It was not as the window was
// shown. One engine of 2011 makes its GL view 320x480, gives it to its
// controller with -setView:, adds it to the window, and only then makes its
// GL context and its surface, from the view's layer as it stands; it shows
// the window after that and goes on, in the same callback, to load its
// first scene. Its controller's -didRotate makes the surface again only
// once a flag is up that the launch sets at its very end, after
// -makeKeyAndVisible -- a guard for a -didRotate that comes while the engine
// is still being made -- and its -willRotate
// writes the new orientation down as the one the engine is in, which stops
// the turn the engine makes by itself at its first frame. So the scene was
// laid out for a landscape surface on a device only if the view was already
// 480x320 when the surface was made: turned inside -[UIWindow addSubview:],
// as the window took the first controller's view. Made as the window was
// shown instead -- tried, and taken back out -- the telling came after the
// surface: -didRotate found the flag down and left the 640x960 one, the
// engine believed itself turned and never turned, and guests of that
// engine drew a portrait surface into a landscape view from then on. Left to
// the queue, as before that, the engines that turn themselves at their first
// frame were right and the one that leaves its turn to the controller laid
// its first scene out for 640x960.
//
// So the telling is made here, as the send that put the view into the
// window comes back and before the guest goes on, with the guest turn held,
// for the one shape the bridge's turn is the swap and the quarter rotation
// for:
//  - the controller the window of the day turned -- its root, or with no
//    root the controller of the first controller-backed view put into it --
//    and no other: `entered` is that one or nothing is done;
//  - with a -shouldAutorotateToInterfaceOrientation: of the guest's own;
//  - its view in that window, level and upright in an upright window, or of
//    the landscape's own size there (ios32::aLevelViewLiesAcross), whether or
//    not anything in it draws with GL yet: on an iPhone 5 that made no
//    difference (fw.turned.*). An app can put its GL view, turned by hand and
//    placed by the landscape shape, into the controller's view on the next
//    line, and into an upright one it was resized with it at the settle, its
//    1029x768 picture 1285x512;
//  - an interface in a landscape.
// Whether the controller accepts it, and every other reason the bridge has
// to tell a controller nothing -- one whose view is kept upright because the
// guest turns its own picture in it, a second controller whose view the
// guest turned by hand -- is the telling's own to decide, here as later: see
// ObjCBridge::tellControllerAsItsViewGoesIntoItsWindow. A controller that
// was told nothing, or a guest too busy to be asked, is left exactly as it
// was, and the telling that was queued comes round as before. The turned view
// is laid out inside the telling, as it was on the iPhone 5
// (fw.shown.layout.*).
//
// And an app whose landscape is a `guess`: the older UIInterfaceOrientation
// names one and no array does, so the settle asks the controller and gives an
// app it accepts for the landscape screen. The answer is no different here,
// and what the launch callback does after the send counts on the turn having
// been made: an app puts a 480x320 view with a flexible width and height into
// its controller's, 480x320 by then on a device. Into a 320x480 one, made
// 480x320 by the settle, that view is resized once more than it ever was and
// comes out 640x160, its picture four times as wide as it is high. So the
// controller is asked now, and one that accepts the landscape is turned now.
// One that refuses it and is held in the other (otherLandscapeARefusalIsHeldIn)
// is turned to that one, and the host with it. The screen, and the window the
// app may read the frame of next, stay upright until the settle, which gives
// the app the landscape screen and takes this turn off again; the bounds it
// leaves are the ones the view has.
//
// A view that draws with GL is turned here like any other: on an iPhone 5
// (tools/devprobe's fw.turned.*.gl, of a plist with the older key) it was
// 568x320 as -addSubview: came back, whatever else its controller accepts. A
// game sets itself up between that send and the one that shows its window: it
// reads its view's height once, to turn a touch the right way up by, and with
// 1024 for 768 every touch was 120 points from its button for good. That
// guess is settled as the window is shown, which finds the turn made and takes
// the quarter rotation off, see onGuestWindowShown. Not a view that drops the
// turn (guestViewRefusingTheTurn), which the question then finds upright.
//
// And an app that names no orientation at all, `unnamed`, whose bar began
// upright: UIKit asked for that first, and a controller that refused both ways
// up was asked for the landscapes and turned to one there and then
// (ios32::aViewIsTurnedUnlessItTakesPortrait). The landscape it takes is what
// the guest is told from here on, ahead of the scene, as the arm of the settle
// that holds such an app sideways tells it a little later; that arm gives the
// app the landscape screen and takes this turn off, as for a guess, and where
// it finds a GL view of the window's own beside the controller it takes the
// answer back.
//
// A navigation or a tab bar controller of UIKit's own is turned like any other,
// by what its page answers (fw.holder.in.* in tools/devprobe).
//
// Which apps is ios32::aViewIsTurnedAsItGoesIntoItsWindow's to say, and
// IOS32_TURN_AS_SHOWN=0 leaves these to the queue.
static void turnTheControllerWhoseViewWentIntoItsTurnedWindow(UIWindow* w,
                                                              UIViewController* entered,
                                                              bool guess, bool unnamed) {
    ObjCBridge* const b = g_session->bridge;
    if (!b || ![w isKindOfClass:UIWindow.class] || !NSThread.isMainThread) return;
    UIViewController* const vc =
        w.rootViewController ?: (__bridge UIViewController*)b->firstControllerIn((__bridge void*)w);
    if (!vc || vc != entered) return;
    UIView* const v = vc.viewIfLoaded;
    if (!v || v.window != w) return;
    if (!theGuestAnswersForItsTurn(b, vc)) return;
    const CGSize around = w.bounds.size;
    const CGSize inside = v.bounds.size;
    if (around.width > around.height) return;
    const bool outright = theTurnSetsItOutright(w, v);
    if (!outright && (!CGAffineTransformIsIdentity(v.transform) ||
                      (inside.width >= inside.height &&
                       !ios32::aLevelViewLiesAcross(inside.width, inside.height, around.width,
                                                    around.height))))
        return;
    static Class const metal_layer = NSClassFromString(@"CAMetalLayer");
    static Class const eagl_layer = NSClassFromString(@"CAEAGLLayer");
    __block bool (^gl)(UIView*, int) = nil;
    gl = ^bool(UIView* u, int depth) {
        if (!u) return false;
        if ((metal_layer && [u.layer isKindOfClass:metal_layer]) ||
            (eagl_layer && [u.layer isKindOfClass:eagl_layer]))
            return true;
        if (depth >= 4) return false;
        for (UIView* sub in u.subviews)
            if (gl(sub, depth + 1)) return true;
        return false;
    };
    const bool draws = gl(v, 0);
    if (guess && !unnamed && guestGLViewBesideTheController(vc)) return;
    long now = ios32::hostInterfaceOrientation();
    if (!unnamed && now != UIInterfaceOrientationLandscapeLeft &&
        now != UIInterfaceOrientationLandscapeRight)
        return;
    {
        // The telling is three sends to the guest and a question before
        // them; a guest too busy to take them is told by the queue, later.
        GuestTurn turn(*b, 0.25);
        if (!turn.held()) return;
        if (unnamed) {
            const bool pending = g_rotation_unanswered;
            g_rotation_unanswered = false;
            now = landscapeOfAControllerThatRefusesPortrait(
                vc, @selector(shouldAutorotateToInterfaceOrientation:));
            g_rotation_unanswered = pending;
            if (!now) return;
        }
        if (guess || outright) {
            // The mark a declined question leaves is for the settle's own
            // asking and is put back as it was.
            SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);
            const bool pending = g_rotation_unanswered;
            g_rotation_unanswered = false;
            const BOOL accepts = askGuestController(vc, asks, now);
            const long held_in = accepts || g_rotation_unanswered || !guess
                                     ? 0
                                     : otherLandscapeARefusalIsHeldIn(vc, asks, now);
            const bool unanswered = g_rotation_unanswered;
            g_rotation_unanswered = pending;
            if (unanswered || (!accepts && !held_in)) return;
            if (draws || outright) {
                const uint64_t before = b->mainDeclinedCalls();
                if (guestViewRefusingTheTurn(vc) || b->mainDeclinedCalls() != before) return;
            }
            if (outright) makeItTheWindowsOwnLevel(w, vc);
            if (held_in) turnTheHostToTheOtherLandscape(vc, now, held_in);
        }
        if (unnamed) ios32::noteTheHostIsBeingTurnedTo((int)now);
        b->tellControllerAsItsViewGoesIntoItsWindow((__bridge void*)vc);
        // Told nothing, or told and not turned: as it was.
        if (CGAffineTransformIsIdentity(v.transform)) {
            if (unnamed) ios32::forgetTheTurnOnItsWay();
            return;
        }
        if (guess) [v.layer setValue:@YES forKey:@"ios32TurnedInItsWindow"];
    }
    logf("ios32: %s was turned as its view went into its window, as UIKit turned it "
         "there, so its %s is %s before the app makes anything from it",
         object_getClassName(vc), object_getClassName(v),
         NSStringFromCGSize(v.bounds.size).UTF8String);
}

// And the same moment for an app the boot put on the landscape screen, whose
// plist names landscape and nothing else: which of the two landscapes its first
// controller has, and the turn of that controller's view.
//
// Which landscape. The plist's first is where the status bar began. On an
// iPhone 5 (tools/devprobe's fw.turned.only3.gl) UIKit asked a controller that
// refuses portrait for LandscapeLeft and then for LandscapeRight as its view
// went into the window, whatever the plist named and in whatever order, and
// turned the view and the status bar to the first it accepted. Told the
// plist's here and refusing it, such a controller was heard as one UIKit never
// turned: a guest whose controller accepts LandscapeRight alone, under a plist
// that names LandscapeLeft first, was told of no turn, drew its menu upright
// and had it laid on its side. A controller that accepts portrait too stayed
// upright and is left as it was (see otherLandscapeARefusalIsHeldIn).
//
// And the turn. The window is laid the long side across as it is shown (see
// turnAWindowShownOnTheLandscapeScreen), which was the first the guest saw of
// a landscape view. On the iPhone 5 the view was 568x320 as -addSubview: came
// back, the window upright still and not shown. The same guest shows its
// window only once its engine runs, and before that hears the device's
// orientation, reads its controller's view and makes its surface by it: made
// 640x960, the landscape menu was drawn into it and cut off a third of the way
// across. So the bridge makes the era's turn here, in the upright window, for
// the views that arm turns -- drawn with GL, in a window that is the screen's
// transpose -- and the arm takes the quarter rotation off as it lays the window
// out. The bounds are the turned ones from here on. Not for a controller that
// accepts portrait as well, whose view went in upright (fw.turned.every.gl) and
// is turned as its window is shown.
//
// Whatever size and turn the app had given the view: see theTurnSetsItOutright.
//
// An app on the landscape screen can stand upright all the same: it sets the bar
// so before it puts the view in, or its plist names nothing and its nib's shape
// gave it that screen. The device went by the bar: it asked for portrait first,
// and for the landscapes after a no (fw.asked.said), and view and bar were turned
// as those of an app that began upright. Left as it was, the picture of such an
// app lay small across the middle of an upright host.
//
// Of the first controller of the session alone, which is the one the window
// turned by, and before the telling that is queued for it. A guest too busy to
// be asked is asked the next time. An app given the landscape screen after its
// launch has its first controller behind it (onGuestControllerViewInItsWindow):
// taken for one, a library's page that a game put up as the scene was turning,
// turned a quarter by the library in a window upright in passing, was made
// 320x480 and level, and what it held came out 640x160.
static uint64_t decided_in = 0;  // the session whose first controller is settled

static void turnTheFirstControllerOfTheLandscapeScreen(UIWindow* w, UIViewController* vc) {
    ObjCBridge* const b = g_session->bridge;
    if (decided_in == g_session_number || !b || !vc || !NSThread.isMainThread ||
        ![w isKindOfClass:UIWindow.class] || !guestLinkedBefore(g_session->app.directory, 6.0) ||
        !theGuestAnswersForItsTurn(b, vc))
        return;
    if (getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;
    const long now = ios32::hostInterfaceOrientation();
    const bool across = now == UIInterfaceOrientationLandscapeLeft ||
                        now == UIInterfaceOrientationLandscapeRight;
    GuestTurn turn(*b, 0.25);
    if (!turn.held()) return;
    SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);
    // As in turnTheControllerWhoseViewWentIntoItsTurnedWindow, the mark is the
    // settle's own.
    const bool pending = g_rotation_unanswered;
    g_rotation_unanswered = false;
    const BOOL accepts = across && askGuestController(vc, asks, now);
    const long held_in = accepts || g_rotation_unanswered ? 0
                         : across ? otherLandscapeARefusalIsHeldIn(vc, asks, now)
                                  : landscapeOfAControllerThatRefusesPortrait(vc, asks);
    // Portrait first of all, on the device: a controller that takes it stayed
    // upright as its view went in, and its turn came after the launch.
    const BOOL upright = accepts && !g_rotation_unanswered &&
                         askGuestController(vc, asks, UIInterfaceOrientationPortrait);
    const bool unanswered = g_rotation_unanswered;
    g_rotation_unanswered = pending;
    if (unanswered) return;
    decided_in = g_session_number;
    if (held_in) turnTheHostToTheOtherLandscape(vc, now, held_in);
    if (upright || (!accepts && !held_in)) return;
    if (theTurnSetsItOutright(w, vc.viewIfLoaded)) {
        const uint64_t before = b->mainDeclinedCalls();
        if (guestViewRefusingTheTurn(vc) || b->mainDeclinedCalls() != before) return;
        makeItTheWindowsOwnLevel(w, vc);
    }
    if (!glViewOfAWindowTheLandscapeScreenTurns(w, vc)) return;
    const uint64_t before = b->mainDeclinedCalls();
    if (guestViewRefusingTheTurn(vc) || b->mainDeclinedCalls() != before) return;
    b->tellControllerAsItsViewGoesIntoItsWindow((__bridge void*)vc);
    UIView* const v = vc.viewIfLoaded;
    if (CGAffineTransformIsIdentity(v.transform)) return;
    logf("ios32: %s was turned as its view went into its window, as UIKit turned it "
         "there, so its %s is %s before the app makes anything from it",
         object_getClassName(vc), object_getClassName(v),
         NSStringFromCGSize(v.bounds.size).UTF8String);
    // Into a window that is on the screen already, whose showing is over.
    if (!w.hidden) turnAWindowShownOnTheLandscapeScreen(w);
}

// A controller's view has just gone into one of the guest's windows: the
// send is done and the guest has not gone on. See
// setGuestControllerViewInWindowHook.
//
// The one thing decided here is the turn UIKit of the day made at that
// moment for an app whose window the launcher turns, for good or until the
// settle has asked, and which landscape an app on the landscape screen is in
// (turnTheFirstControllerOfTheLandscapeScreen); every other app's turn is
// decided where it was. What keeps onGuestWindowShown out keeps this out: a
// rotation question already put, the debugging switches. Not a guest found to
// turn itself after all, by a main nib of a window and a GL view: that says
// which screen it has. It can put its GL view into the view of a controller it
// makes as it launches, and UIKit turned that one like any other.
static void onGuestControllerViewInItsWindow(void* window_ptr, void* controller_ptr) {
    if (!g_session || !window_ptr || !controller_ptr) return;
    lookWhoIsLeftInTheWindow();
    if (screenFollowsOrientation()) {
        turnTheFirstControllerOfTheLandscapeScreen((__bridge UIWindow*)window_ptr,
                                                (__bridge UIViewController*)controller_ptr);
        return;
    }
    decided_in = g_session_number;
    if (g_asked_controller_rotation) return;
    if (getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;
    NSString* const directory = g_session->app.directory;
    const bool guess = !guestTurnedItselfAfterAll() && guestLandscapeIsAGuess(directory);
    const bool turns_itself = [Ios32Runtime guestTurnsItself];
    const bool none = guestDeclaresNoOrientation(directory);
    const bool before_6 = guestLinkedBefore(directory, 6.0);
    // Of the launch alone: put in half a second later, on the iPhone 5, such a
    // view was asked for and left as it was (fw.turned.own.upafter), and the
    // settle asks the one that is there then.
    const bool unnamed = g_session->bridge && g_session->bridge->launchIsOpen() &&
                         ios32::aViewIsTurnedUnlessItTakesPortrait(turns_itself, none, before_6);
    if (!unnamed &&
        !ios32::aViewIsTurnedAsItGoesIntoItsWindow(turns_itself, guess, none, before_6))
        return;
    turnTheControllerWhoseViewWentIntoItsTurnedWindow(
        (__bridge UIWindow*)window_ptr, (__bridge UIViewController*)controller_ptr,
        guess || unnamed, unnamed);
}

// The rotation question again, at the moment the guest shows its window.
//
// +reconsiderGuestRotation is asked at the launch's first settle, after
// -application:didFinishLaunching: has returned. A UIKit interface moved to
// the landscape screen then lays itself out again; an engine that measured
// its GL view during the launch does not. A guest can name all four
// orientations, so its landscape is a guess the running app has to confirm,
// with cocos2d-x's EAGLView as its root controller's view. Its delegate
// shows the window and goes straight on to applicationDidFinishLaunching,
// whose CCEGLView reads the view's bounds once: 320x568 here, so the viewport
// stayed 640x1136 and the landscape menu was drawn squeezed into the left of
// a 1136x640 surface. On a device UIKit turned the controller's view inside
// -makeKeyAndVisible, and the engine measured the turned shape.
//
// So, for that case alone -- a landscape guess not yet settled, a controller
// whose own view draws with GL -- the question is put here, and a yes lays
// the window and the controller's view out the long side across before the
// send returns. Where the plist names the landscape by the older key the view
// was turned already, as it went into the window. Everything else waits for the settle as before, which finds
// the question answered and places the window as it always has.
//
// And the same moment for an app that is no guess at all: one whose plist
// names landscape and nothing else, which the boot put on the landscape
// screen. Nothing is left to ask about its screen, but its window is still
// the upright one it made from UIScreen's bounds, and the settle that lays it
// the long side across comes after the launch. See
// turnAWindowShownOnTheLandscapeScreen.
//
// And for an app held sideways: no orientation in its plist, linked before
// iOS 6, a root controller that refuses portrait and accepts a landscape. The
// settle gives that app the landscape screen and turns the host (see the
// held-sideways arm of +reconsiderGuestRotationWithTurnedFurniture:), and it
// did so only after -application:didFinishLaunching: had returned. On its
// device the turn was made here too, and the turned view was laid out before
// the send returned. A guest of a cocos2d 1.0 template shows its window and
// then, in the same callback, runs its first scene, whose -init reads the
// director's winSize once and keeps the height to flip every y it draws by.
// The director has that size from its GL view's -layoutSubviews and from
// nowhere else, so it read 320x480 and drew a 480x320 scene 160 points too
// high for the rest of the run. So where the controller's own view draws
// with GL that arm is run here, and on a yes the window is laid out as well
// as turned: the GL view's -layoutSubviews runs with the turned size before
// the guest is back from the send. The guess gets no layout it did not have.
//
// Nothing is done here for an app whose window the launcher turns and whose
// landscape is no guess, linked before iOS 6. Nothing is asked about its
// screen, and the turn of its controller's view was UIKit's to make earlier
// than this: as the view went into the window. Made here it came after the
// engine had made its surface, and was worse than none. See
// turnTheControllerWhoseViewWentIntoItsTurnedWindow.
// Which of the three a shown window is, or none, is
// ios32::aShownWindowIsTurnedNow's to say; IOS32_TURN_AS_SHOWN=0 leaves the
// app held sideways to the settle and the turned window's controller to the
// queue, as before.
static void onGuestWindowShown(void* window_ptr) {
    if (g_session && window_ptr && screenFollowsOrientation() && !guestTurnedItselfAfterAll()) {
        // Of a root the guest gave its window with -setRootViewController:,
        // whose view goes in only as the window is shown.
        UIWindow* const w = (__bridge UIWindow*)window_ptr;
        if ([w isKindOfClass:UIWindow.class])
            turnTheFirstControllerOfTheLandscapeScreen(w, w.rootViewController);
        turnAWindowShownOnTheLandscapeScreen(w);
        return;
    }
    if (g_session && window_ptr && !screenFollowsOrientation() &&
        [(__bridge id)window_ptr isKindOfClass:UIWindow.class] &&
        ((__bridge UIWindow*)window_ptr).rootViewController)
        decided_in = g_session_number;
    if (!g_session || g_asked_controller_rotation || !window_ptr) return;
    if (screenFollowsOrientation() || guestTurnedItselfAfterAll()) return;
    if (getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;
    NSString* const directory = g_session->app.directory;
    const ios32::ShownTurn shown = ios32::aShownWindowIsTurnedNow(
        [Ios32Runtime guestTurnsItself], guestLandscapeIsAGuess(directory),
        guestDeclaresNoOrientation(directory), guestLinkedBefore(directory, 6.0));
    if (shown == ios32::ShownTurn::kWaits) return;
    // Turned already, as its controller's view went into the window, or left
    // to the queue: see onGuestControllerViewInItsWindow.
    if (shown == ios32::ShownTurn::kInItsTurnedWindow) return;
    const bool held_sideways = shown == ios32::ShownTurn::kHeldSideways;
    UIWindow* w = (__bridge UIWindow*)window_ptr;
    if (![w isKindOfClass:UIWindow.class]) return;
    UIViewController* vc = w.rootViewController ?: guestRootController();
    UIView* v = vc.viewIfLoaded;
    if (!v || !(w.rootViewController == vc || v.window == w)) return;
    // The held-sideways arm asks the controller it finds itself, and the
    // window laid out below has to be that controller's.
    if (held_sideways && guestRootController() != vc) return;
    // Level, or turned by the bridge as it went into this window, for just
    // such a guess: see onGuestControllerViewInItsWindow.
    const bool turned_in_it =
        theErasTurnIsOn(v) && [[v.layer valueForKey:@"ios32TurnedInItsWindow"] boolValue];
    if (!CGAffineTransformIsIdentity(v.transform) && !turned_in_it) return;
    static Class const metal_layer = NSClassFromString(@"CAMetalLayer");
    static Class const eagl_layer = NSClassFromString(@"CAEAGLLayer");
    __block bool (^gl)(UIView*, int) = nil;
    gl = ^bool(UIView* u, int depth) {
        if (!u) return false;
        if ((metal_layer && [u.layer isKindOfClass:metal_layer]) ||
            (eagl_layer && [u.layer isKindOfClass:eagl_layer]))
            return true;
        if (depth >= 4) return false;
        for (UIView* sub in u.subviews)
            if (gl(sub, depth + 1)) return true;
        return false;
    };
    if (!gl(v, 0)) return;
    [Ios32Runtime reconsiderGuestRotationWithTurnedFurniture:NO];
    if (!screenFollowsOrientation()) return;
    if (turned_in_it) {
        // The window lies the long side across from here on, and the quarter
        // rotation is one too many in it. The bounds are the turned ones.
        [v.layer setValue:nil forKey:@"ios32EraTurned"];
        v.transform = CGAffineTransformIdentity;
    }
    const CGSize had = w.bounds.size;
    if (had.width < had.height) w.bounds = CGRectMake(0, 0, had.height, had.width);
    v.frame = w.bounds;
    // And laid out, where the app is one held sideways: UIKit's turn inside
    // -makeKeyAndVisible laid the turned view out, and an engine that has its
    // size from its GL view's -layoutSubviews alone is asked for it before
    // the launch callback is over. With the guest turn held, as the question
    // was: a guest too busy to take the layout is laid out when UIKit next
    // comes to it, as before.
    bool laid_out = false;
    if (held_sideways && g_session->bridge) {
        GuestTurn turn(*g_session->bridge, 0.25);
        if (turn.held()) {
            [w layoutIfNeeded];
            laid_out = true;
        }
    }
    logf("ios32: %s's window was turned as it was shown, as UIKit turned it, so "
         "%s is %s%s before the app measures it",
         g_session->app.identifier.UTF8String, object_getClassName(v),
         NSStringFromCGSize(v.bounds.size).UTF8String, laid_out ? " and laid out" : "");
}

// Whether the quarter turn UIKit of the day made is on `v`, made by the bridge
// in an upright window and not taken off yet. See
// ObjCBridge::tellControllerWhichWayUp and GuestTransition.undoEraTurns.
static bool theErasTurnIsOn(UIView* v) {
    const CGSize size = v.bounds.size;
    return [[v.layer valueForKey:@"ios32EraTurned"] boolValue] && size.width > size.height;
}

// The GL view of a window the landscape screen turns, or nil for any other
// window: one that is the screen's transpose, to half a point as every such
// comparison is, with `vc` its root or the controller of a view on screen in
// it, that view level -- or turned as the era turned it -- and drawn with GL,
// itself or a few levels down, and no GL view of the window's own beside it.
static UIView* glViewOfAWindowTheLandscapeScreenTurns(UIWindow* w, UIViewController* vc) {
    unsigned sw = 0, sh = 0;
    if (const char* spec = ios32::screenOverride()) sscanf(spec, "%ux%u", &sw, &sh);
    if (sw <= sh) return nil;
    const CGSize had = w.bounds.size;
    if (fabs(had.width - sh) >= 0.5 || fabs(had.height - sw) >= 0.5) return nil;
    UIView* const v = vc.viewIfLoaded;
    if (!v || !(w.rootViewController == vc || v.window == w)) return nil;
    if (!CGAffineTransformIsIdentity(v.transform) && !theErasTurnIsOn(v)) return nil;
    static Class const metal_layer = NSClassFromString(@"CAMetalLayer");
    static Class const eagl_layer = NSClassFromString(@"CAEAGLLayer");
    __block UIView* (^gl)(UIView*, int) = nil;
    gl = ^UIView*(UIView* u, int depth) {
        if (!u) return nil;
        if ((metal_layer && [u.layer isKindOfClass:metal_layer]) ||
            (eagl_layer && [u.layer isKindOfClass:eagl_layer]))
            return u;
        if (depth >= 4) return nil;
        for (UIView* sub in u.subviews)
            if (UIView* found = gl(sub, depth + 1)) return found;
        return nil;
    };
    UIView* const drawn = gl(v, 0);
    return drawn && !guestGLViewBesideTheController(vc) ? drawn : nil;
}

// Lays such a window the long side across, with the controller's view `v` in
// it and the view it draws in, `drawn`.
static void layTheWindowTheLongSideAcross(UIWindow* w, UIView* v, UIView* drawn) {
    const CGSize had = w.bounds.size;
    w.bounds = CGRectMake(0, 0, had.height, had.width);
    v.frame = w.bounds;
    // And the view it draws in, where that is not the controller's own and
    // did not follow it: still the window's transpose, level, under nothing
    // turned. The settle gives such a view the window's shape -- see
    // GuestTransition.turnToTheWindow -- and an engine that measures it
    // before then measures it upright.
    if (drawn != v && CGAffineTransformIsIdentity(drawn.transform)) {
        bool level = true;
        for (UIView* above = drawn.superview; above && above != v; above = above.superview)
            if (!CGAffineTransformIsIdentity(above.transform)) level = false;
        const CGSize inside = drawn.bounds.size;
        const CGSize around = w.bounds.size;
        if (level && fabs(inside.width - around.height) < 0.5 &&
            fabs(inside.height - around.width) < 0.5)
            drawn.frame = CGRectMake(0, 0, around.width, around.height);
    }
    logf("ios32: %s's window was turned as it was shown, as UIKit turned it for a "
         "plist that names landscape alone, so %s is %s and %s is %s before the app "
         "measures it",
         g_session->app.identifier.UTF8String, object_getClassName(v),
         NSStringFromCGSize(v.bounds.size).UTF8String, object_getClassName(drawn),
         NSStringFromCGSize(drawn.bounds.size).UTF8String);
}

// A window shown upright by an app that is already on the landscape screen.
//
// An app whose plist names landscape alone, linked before iOS 8, is given the
// landscape screen at the boot and still reads UIScreen's bounds upright, as
// it did on its device. So it makes its window 320x568 on a 568x320 screen,
// and on the device UIKit turned its root controller's view inside
// -makeKeyAndVisible: the view was 568x320 by the time the send returned.
// Here the window was only laid the long side across by the settle after
// -application:didFinishLaunching: had returned, and that is too late for an
// engine that measures once. A guest can make cocos2d-x's EAGLView from the
// window's bounds, make it its root controller's view with no autoresizing
// mask, show the window and go straight on to the engine's run, whose
// CCEGLView reads the view's bounds once and keeps them. It read 320x568; the
// later layout gave the view a 1136x640 surface, the projection stayed
// 640x1136, and the guest was drawn into a square at the left of the screen.
//
// So the window and the controller's view are laid out the long side across
// here, before the send returns, exactly as the guess above is on a yes. Only
// for what UIKit would have turned and the settle is about to turn anyway:
//  - a window that is the landscape screen's transpose, of a binary from
//    before iOS 8 -- a later one's window followed its screen round;
//  - a root controller whose view is on screen in it, level, and drawn with
//    GL, itself or a few levels down. A UIKit interface lays itself out
//    again at the settle and is left to it;
//  - a controller that accepts the orientation the interface is in, asked
//    the way every rotation question is. Before iOS 6 that answer was the
//    whole of the decision and a controller without the method stayed
//    upright; from iOS 6 a controller without it was turned by the plist
//    where it was the root the guest had set on the window, and not at all
//    where its view was only added to a window with no root -- or to one
//    whose root is the launcher's doing. See
//    ios32::whoseTurnAControllersViewIs;
//  - no GL view of the window's own beside the controller, and no view that
//    drops the quarter turn: those turn their own world, and the settle's
//    question finds them as it always has. See
//    +reconsiderGuestRotationWithTurnedFurniture:.
//
// Nothing is decided here that the settle decides. The screen is the one the
// boot gave, g_asked_controller_rotation is left as it was, and a question
// the guest could not take changes nothing: the settle finds an upright
// window and turns it, as before. A window turned here is the shape the
// settle would have given it, so the fit finds nothing to resize, and the
// bridge's own turn for the controller finds a view that is not upright and
// leaves it. See ObjCBridge::tellControllerWhichWayUp.
static void turnAWindowShownOnTheLandscapeScreen(UIWindow* w) {
    if (getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;
    ObjCBridge* const b = g_session->bridge;
    if (!b || ![w isKindOfClass:UIWindow.class]) return;
    if (!guestLinkedBefore(g_session->app.directory, 8.0)) return;
    UIViewController* vc = w.rootViewController ?: guestRootController();
    UIView* v = vc.viewIfLoaded;
    UIView* const drawn = glViewOfAWindowTheLandscapeScreenTurns(w, vc);
    if (!drawn) return;
    // A view the era's turn was made on already, as it went into this window:
    // it is asked nothing again, and only the quarter rotation is one too many
    // in a window the long side across. See
    // turnTheFirstControllerOfTheLandscapeScreen.
    if (theErasTurnIsOn(v)) {
        [v.layer setValue:nil forKey:@"ios32EraTurned"];
        v.transform = CGAffineTransformIdentity;
        layTheWindowTheLongSideAcross(w, v, drawn);
        return;
    }
    SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);
    const long now = ios32::hostInterfaceOrientation();
    if (now != UIInterfaceOrientationLandscapeLeft && now != UIInterfaceOrientationLandscapeRight)
        return;
    if ([vc respondsToSelector:asks]) {
        // A declined question is no answer, and none is needed here: the mark
        // askGuestController leaves is for the settle's own asking, so it is
        // put back as it was and the window waits for the settle.
        const bool pending = g_rotation_unanswered;
        const BOOL accepts = askGuestController(vc, asks, now);
        const bool unanswered = g_rotation_unanswered && !pending;
        g_rotation_unanswered = pending;
        if (unanswered || !accepts) return;
    } else if (guestLinkedBefore(g_session->app.directory, 6.0)) {
        return;
    } else if (w.rootViewController != vc ||
               ios32::isARootTheLauncherAdopted((__bridge const void*)w,
                                                (__bridge const void*)vc)) {
        // From iOS 6 the plist turned the root the guest set, and no other
        // controller: see ios32::whoseTurnAControllersViewIs.
        return;
    }
    // The trial turn is a send to the guest's own -setTransform:, so it is
    // made with the guest turn held, and one the guest was too busy to take
    // is no answer either.
    {
        GuestTurn turn(*b, 0.25);
        if (!turn.held()) return;
        const uint64_t before = b->mainDeclinedCalls();
        UIView* const stays = guestViewRefusingTheTurn(vc);
        if (stays || b->mainDeclinedCalls() != before) return;
    }
    layTheWindowTheLongSideAcross(w, v, drawn);
}

+ (void)setOrientationHandler:(void (^)(UIInterfaceOrientationMask))handler {
    [g_orientation_handler release];
    g_orientation_handler = [handler copy];
}

+ (void)setDeviceSetHandler:(void (^)(NSInteger))handler {
    [g_device_set_handler release];
    g_device_set_handler = [handler copy];
}

+ (void)setChromeHandler:(void (^)(void))handler {
    [g_chrome_handler release];
    g_chrome_handler = [handler copy];
}

+ (void)setStatusBarHandler:(void (^)(BOOL))handler {
    [g_status_bar_handler release];
    g_status_bar_handler = [handler copy];
}

+ (void)setRunsInLaunchHandler:(void (^)(void))handler {
    [g_runs_in_launch_handler release];
    g_runs_in_launch_handler = [handler copy];
}

+ (void)setSettleHandler:(void (^)(void))handler {
    [g_settle_handler release];
    g_settle_handler = [handler copy];
}

+ (void)setUprightWindowHandler:(void (^)(UIWindow*))handler {
    [g_upright_window_handler release];
    g_upright_window_handler = [handler copy];
}

+ (void)setGuestExitedHandler:(void (^)(int))handler {
    [g_exited_handler release];
    g_exited_handler = [handler copy];
}

+ (Ios32AppEntry*)runningApp {
    return g_session ? g_session->app : nil;
}

+ (UIInterfaceOrientationMask)guestStatedOrientation {
    return g_declared_mask;
}

+ (NSInteger)guestInterfaceOrientation {
    return ios32::hostInterfaceOrientation();
}

+ (BOOL)guestWasTurned {
    return ios32::turnsOfTheGuestSoFar() != 0;
}

+ (BOOL)guestSaysUprightOverItsLandscape {
    return g_session && g_declared_mask == UIInterfaceOrientationMaskPortrait &&
           ios32::hostInterfaceOrientation() == UIInterfaceOrientationPortrait &&
           ios32::guestLinkedSdkTold() < 6.0 && ios32::screenFollowsOrientation() &&
           ![self guestTurnsItself];
}

+ (void)guestIsBackInItsLandscape:(NSInteger)landscape {
    if (!g_session || (landscape != UIInterfaceOrientationLandscapeRight &&
                       landscape != UIInterfaceOrientationLandscapeLeft))
        return;
    // The guest's next word for the upright screen is news again.
    g_declared_mask = static_cast<UIInterfaceOrientationMask>(1u << landscape);
    ios32::noteTheGuestWasTurnedTo((int)landscape);
}

+ (CGFloat)insetForTheBarOf:(UIViewController*)controller {
    return ios32::insetKeptForABar((const void*)controller);
}

+ (void)settleTheFootOf:(UINavigationController*)controller {
    ios32::settleTheFootOfAPage((const void*)controller);
}

+ (CGSize)turnedBoundsOfView:(UIView*)view inWindow:(UIWindow*)window {
    if (!view || !window) return CGSizeZero;
    static const bool off = [] {
        const char* v = getenv("IOS32_TURNED_BOUNDS");
        return v && *v == '0';
    }();
    if (off) return CGSizeZero;
    const CGAffineTransform t = view.transform;
    const CGSize had = view.bounds.size;
    const CGSize around = window.bounds.size;
    const ios32::TurnedViewBounds to = ios32::boundsOfAViewTurnedInItsWindow(
        t.a, t.b, t.c, t.d, t.tx, t.ty, had.width, had.height, around.width, around.height,
        ios32::hostInterfaceOrientation());
    return to.transposed ? CGSizeMake(to.width, to.height) : CGSizeZero;
}

+ (BOOL)reconsiderUprightWindows {
    if (!g_session) return NO;
    BOOL changed = NO;
    for (UIWindow* w in [self guestWindows]) {
        if (ios32::reconsiderUprightWindow((__bridge void*)w)) changed = YES;
    }
    return changed;
}

+ (BOOL)guestWindowsLieUpright {
    return g_session && screenFollowsOrientation() && screenBoundsUpright() ? YES : NO;
}

+ (BOOL)turnOneTooManyOfView:(UIView*)view inWindow:(UIWindow*)window {
    if (!view || !window) return NO;
    const CGAffineTransform t = view.transform;
    const CGSize had = view.bounds.size;
    const CGSize around = window.bounds.size;
    return ios32::isAQuarterTurnOneTooMany(t.a, t.b, t.c, t.d, t.tx, t.ty, had.width,
                                           had.height, around.width, around.height)
               ? YES : NO;
}

+ (void)layFilmsOutAgain {
    ios32::layFilmsOutAgain();
}

+ (UIInterfaceOrientationMask)declaredOrientationsFor:(Ios32AppEntry*)app {
    if (!app) return UIInterfaceOrientationMaskPortrait;
    NSString* info =
        [app.directory stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary* d = [NSDictionary dictionaryWithContentsOfFile:info];
    NSArray* want = guestSupportedOrientations(d);
    // An array that names all four says nothing, and the launcher has to take
    // the same view of that as guestIsLandscapeOnly does. A guest's array can
    // be the template's -- all four, in order -- with an UIInterfaceOrientation
    // of LandscapeRight, which is what the app draws and what iOS started it in.
    // Read the array literally and the app "supports everything", so the mask
    // below comes out as everything and HostOrientation.mask(for:) takes its
    // both-ways branch: portrait unless the phone is already turned. The guest
    // then ran as a landscape band across the middle of an upright screen for
    // ever, where a 32-bit phone gives it the whole screen on its side.
    if (guestOrientationArraySaysNothing(want)) want = nil;
    UIInterfaceOrientationMask mask = 0;
    if (want) {
        for (id o in want) {
            if (![o isKindOfClass:NSString.class]) continue;
            NSString* name = o;
            if ([name hasSuffix:@"LandscapeLeft"])
                mask |= UIInterfaceOrientationMaskLandscapeLeft;
            else if ([name hasSuffix:@"LandscapeRight"])
                mask |= UIInterfaceOrientationMaskLandscapeRight;
            else if ([name hasSuffix:@"PortraitUpsideDown"])
                mask |= UIInterfaceOrientationMaskPortraitUpsideDown;
            else if ([name hasSuffix:@"Portrait"])
                mask |= UIInterfaceOrientationMaskPortrait;
        }
    }
    // And the one it says it *starts* in, when the array does not name a
    // landscape at all.
    //
    // The two keys disagree in apps of this era and the starting one is the
    // truth. A guest can list UIInterfaceOrientationPortrait alone under
    // UISupportedInterfaceOrientations and declare
    // UIInterfaceOrientationLandscapeRight, which is what it draws; read the
    // array alone it is a portrait app, and the launcher turned upright for it
    // and left the guest on its side. iOS never had to resolve that -- the app
    // does not rotate, so the only orientation anything could observe was the
    // status bar's, which is the key it set -- and orientationsFor: below has
    // always taken the same view of the same pair.
    NSString* starts = guestOrientationName(app.directory);
    if ([starts rangeOfString:@"Landscape"].location != NSNotFound
        && !(mask & UIInterfaceOrientationMaskLandscape)) {
        mask = [starts hasSuffix:@"LandscapeLeft"]
                   ? UIInterfaceOrientationMaskLandscapeLeft
                   : UIInterfaceOrientationMaskLandscapeRight;
    }
    // An app of this era very often names only UIInterfaceOrientation, which
    // is the single one it starts in and the only one many of them ever had.
    if (!mask) {
        NSString* one = guestOrientationName(app.directory);
        if ([one hasSuffix:@"LandscapeLeft"])
            mask = UIInterfaceOrientationMaskLandscapeLeft;
        else if ([one rangeOfString:@"Landscape"].location != NSNotFound)
            mask = UIInterfaceOrientationMaskLandscapeRight;
        else
            mask = UIInterfaceOrientationMaskPortrait;
    }
    return mask;
}

+ (NSInteger)launchOrientationFor:(Ios32AppEntry*)app {
    if (!app) return UIInterfaceOrientationPortrait;
    // The plist's own word and nothing said since: a launch image and a
    // picture in a main nib's window were drawn for this, once, whatever the
    // app or the scene did afterwards. Read from the file, as before any boot.
    return ios32::interfaceOrientationNamed(guestOrientationName(app.directory).UTF8String);
}

+ (BOOL)guestHidesTheStatusBarFor:(Ios32AppEntry*)app {
    if (!app) return NO;
    NSDictionary* info = [NSDictionary
        dictionaryWithContentsOfFile:[app.directory stringByAppendingPathComponent:@"Info.plist"]];
    id hidden = guestInfoValue(info, @"UIStatusBarHidden");
    return [hidden respondsToSelector:@selector(boolValue)] && [hidden boolValue] ? YES : NO;
}

+ (NSInteger)guestStatusBarStyleFor:(Ios32AppEntry*)app {
    if (!app) return 0;
    NSDictionary* info = [NSDictionary
        dictionaryWithContentsOfFile:[app.directory stringByAppendingPathComponent:@"Info.plist"]];
    id named = guestInfoValue(info, @"UIStatusBarStyle");
    return ios32::statusBarStyleNamed([named isKindOfClass:NSString.class] ? [named UTF8String]
                                                                         : nullptr);
}

+ (BOOL)guestDrawsBehindItsBarsFor:(Ios32AppEntry*)app {
    if (!app) return NO;
    NSDictionary* info = [NSDictionary
        dictionaryWithContentsOfFile:[app.directory stringByAppendingPathComponent:@"Info.plist"]];
    return ios32::linkedSdkOf(info) >= 7.0 ? YES : NO;
}

// guestOrientationName for the app that is running, kept for the session; on
// the main thread, which is where it is asked twice a second. Any other app,
// or another thread, reads the file as it always did.
static NSString* runningAppsOrientationName(Ios32AppEntry* app) {
    if (!g_session || g_session->app != app || ![NSThread isMainThread])
        return guestOrientationName(app.directory);
    if (!g_running_orientation_name)
        g_running_orientation_name = [guestOrientationName(app.directory) copy];
    return g_running_orientation_name;
}

+ (UIInterfaceOrientationMask)orientationsFor:(Ios32AppEntry*)app {
    // The guest's own statement first, when it has made one. See
    // noteGuestOrientation.
    if (g_declared_mask) return g_declared_mask;
    if (!app) return UIInterfaceOrientationMaskPortrait;
    NSString* declared = runningAppsOrientationName(app);
    if ([declared rangeOfString:@"Landscape"].location == NSNotFound)
        return UIInterfaceOrientationMaskPortrait;
    // The one it declared, not both.
    //
    // Offering both looked generous -- the app named one because in its day
    // that was the only way to say "landscape" -- and it is wrong, because the
    // guest does not rotate. Its scene is drawn in its own fixed coordinates
    // and nothing tells it the phone turned, so if the host settles on the
    // other landscape the picture is upside down: guests that declare one
    // came up rotated a further 90° from the host's, which is 180° from
    // where they belong.
    //
    // LandscapeRight is the default for a landscape app that named something
    // this does not recognise, because that is what an app of this era meant
    // by turning the phone: the home button on the right.
    return [declared hasSuffix:@"LandscapeLeft"] ? UIInterfaceOrientationMaskLandscapeLeft
                                                 : UIInterfaceOrientationMaskLandscapeRight;
}

+ (CGSize)guestScreenSize {
    unsigned w = 0, h = 0;
    const char* spec = screenOverride();
    if (spec && sscanf(spec, "%ux%u", &w, &h) == 2) return CGSizeMake(w, h);
    return CGSizeZero;
}

+ (BOOL)guestIsPad {
    return ios32::guestIsPad();
}

+ (NSArray<UIWindow*>*)guestWindows {
    if (!g_session) return @[];
    NSMutableArray<UIWindow*>* out = [NSMutableArray array];
    for (void* w : g_session->bridge->guestWindows()) [out addObject:(__bridge UIWindow*)w];
    return out;
}

+ (NSArray<UIViewController*>*)guestPopoverContents {
    return g_session ? (__bridge NSArray*)ios32::guestPopoverContents() ?: @[] : @[];
}

// Whether a presentation or a dismissal is under way in one of the guest's
// windows, asked of UIKit itself: of each window's root controller and the
// controllers its subviews belong to, and of whatever each has presented, all
// the way up. The same test as the bridge's modalChangeUnderWay, and not the
// bridge's modal queue, because a change the bridge makes on its own account
// -- the film stand-in taking itself down -- goes to UIKit without it. See
// HostTurnWait in the launcher, which holds a turn of the host while this
// answers YES.
+ (BOOL)guestModalChangeUnderWay {
    if (!g_session) return NO;
    NSMutableArray<UIViewController*>* from = [NSMutableArray array];
    for (void* p : g_session->bridge->guestWindows()) {
        UIWindow* w = (__bridge UIWindow*)p;
        if (UIViewController* root = w.rootViewController) [from addObject:root];
        for (UIView* v in w.subviews) {
            UIResponder* next = v.nextResponder;
            if ([next isKindOfClass:[UIViewController class]])
                [from addObject:(UIViewController*)next];
        }
    }
    for (UIViewController* first in from) {
        // Bounded, so a chain that came round to itself ends.
        int depth = 0;
        for (UIViewController* vc = first; vc && depth < 16;
             vc = vc.presentedViewController, ++depth) {
            if (vc.transitionCoordinator || vc.isBeingPresented || vc.isBeingDismissed)
                return YES;
        }
    }
    return NO;
}

// Whether a turn of the host that has waited this long for a modal change in
// the guest's windows is made regardless: the bound a queued modal change
// waits by, kModalTurnWaitMs. See modalTurnHasWaitedLongEnough.
+ (BOOL)hostTurnHasWaitedLongEnough:(uint64_t)waitedMs {
    return ios32::modalTurnHasWaitedLongEnough(waitedMs);
}

+ (void)layOutGuestWindows {
    if (g_session) g_session->bridge->layOutGuestWindows();
    // And drawn, which is the rest of the commit the launch's pass of the run
    // loop ended with on a device. See ObjCBridge::displayGuestWindows.
    if (g_session) g_session->bridge->displayGuestWindows();
    // And what the next pass began with. See
    // ObjCBridge::tellTheOrientationTheLaunchAskedFor.
    if (g_session) g_session->bridge->tellTheOrientationTheLaunchAskedFor();
}

+ (void)quietGuestDisappearance:(BOOL)on {
    if (g_session && g_session->bridge) g_session->bridge->setQuietDisappearance(on);
}

+ (BOOL)guestHasLetGoOf:(UIViewController*)controller {
    return g_session && g_session->bridge->rootIsLetGo((__bridge void*)controller);
}

+ (uint64_t)whenTheGuestPutIn:(UIViewController*)controller {
    return g_session && g_session->bridge
               ? g_session->bridge->whenAControllerCame((__bridge const void*)controller) : 0;
}

+ (void)controllersAreMovedIn:(UIWindow*)window {
    if (g_session && g_session->bridge) g_session->bridge->controllersAreMoved((__bridge void*)window);
}

+ (void)tellAdoptedRootWhichWayUp:(UIViewController*)controller {
    if (controller && g_session && g_session->bridge)
        g_session->bridge->tellAdoptedRootWhichWayUp((__bridge void*)controller);
}

+ (void)noteAdoptedRoot:(UIViewController*)controller inWindow:(UIWindow*)window {
    ios32::noteARootTheLauncherAdopted((__bridge const void*)window,
                                       (__bridge const void*)controller);
}

+ (NSString*)userAppsRoot {
    return userAppsRoot();
}

+ (BOOL)hasModDirectoryFor:(Ios32AppEntry*)app {
    return hasModDirectory(app.identifier);
}

+ (BOOL)makeModDirectoryFor:(Ios32AppEntry*)app error:(NSString**)error {
    return makeModDirectory(app.identifier, error);
}

+ (NSArray<NSString*>*)logPaths {
    NSMutableArray<NSString*>* out = [NSMutableArray array];
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* live = logFilePath();
    if ([fm fileExistsAtPath:live]) [out addObject:live];
    // The same names redirectLogToFile rotates through, in the same order it
    // numbers them: 1 is the run before this one.
    NSString* attic = logAttic();
    for (int n = 1; n <= 8; ++n) {
        NSString* one = [attic stringByAppendingPathComponent:
                                   [NSString stringWithFormat:@"ios32.%d.log", n]];
        if ([fm fileExistsAtPath:one]) [out addObject:one];
    }
    return out;
}

+ (NSString*)runGlDiffIfRequested {
    // Refused while a guest is up. The harness makes a guest address space of
    // its own and takes both backends through a reset apiece, and doing either
    // under a running app would take that app's textures with it.
    if (g_session && !g_session->bridge->isShutDown()) return nil;
    // Into the session log rather than only the system one, because that is the
    // file a run on a phone can actually be fetched from -- see the note on
    // redirectLogToFile.
    if (getenv("IOS32_GLDIFF")) redirectLogToFile();
    std::string path = ios32::glDiffRunIfAsked();
    return path.empty() ? nil : @(path.c_str());
}

@end

// After the class rather than inside it, as its methods are a category of
// their own: the script it runs is m32run's, whole, and a C++ namespace cannot
// open inside an @implementation.
#include "guest_runtime/aldiff_in_app.mm"

// The guest -> native Objective-C boundary.
//
// Guest code is 32-bit and holds 32-bit object pointers; the host runtime is
// 64-bit and uses tagged pointers and non-pointer isa. Nothing about an object
// can be shared directly, so every native object the guest sees is represented
// by a token in a reserved guest address range. The tokens are deliberately
// left unmapped: guest code that dereferences one instead of sending it a
// message faults visibly rather than reading garbage.
//
// Argument marshalling is driven by the *native* method's type encoding, which
// is what makes the boundary mechanical rather than per-selector: the encoding
// says exactly how many arguments there are and what each one is, on both
// sides of the pointer-width difference.
#pragma once

#include <array>
#include <atomic>
#include <climits>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <deque>
#include <functional>
#include <map>
#include <list>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <thread>
#include <tuple>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include <CoreFoundation/CFBase.h>

#include "ios32/cpu.h"
#include "ios32/guest_memory.h"
#include "ios32/image.h"
#include "ios32/al_bridge.h"
#include "ios32/audio_bridge.h"
#include "ios32/cg_bridge.h"
#include "ios32/gles_bridge.h"
#include "ios32/libc_bridge.h"
#include "ios32/generated_bridge.h"
#include "ios32/keyboard_told.h"
#include "ios32/main_rests.h"

#ifdef __OBJC__
@class NSString;
@class NSArray;
#endif

namespace ios32 {

// What the session's teardown is taking apart, for the fatal-signal handler:
// a host fault there is one nothing can recover, and the frames alone name
// UIKit and never the object. Set before each piece and cleared after; read
// with a load and printed with snprintf, which is what the handler does.
extern const void* volatile g_teardown_object;
extern const char* volatile g_teardown_class;
// And the send this thread is in the middle of, for the same handler: the
// selector, the guest's word for the receiver and what it resolved to. A
// guest that goes down in class_isMetaClass inside msgSendBody leaves frames
// that cannot say whether the receiver was the button the guest had just made
// or something it had become.
extern thread_local const char* g_send_selector;
extern thread_local uint32_t g_send_word;
extern thread_local const void* g_send_object;
// And what the last session's teardown let go of, by address: every object
// its handles held and every instance of the guest's own classes, each with
// the name of its class read while it was alive. A crash after the stop names
// the dead receiver's address and nothing else, and an address is not something
// the log can be searched for. noteLetGo collects during the teardown,
// publishLetGo makes the sorted table the one letGoClassOf answers from;
// letGoClassOf takes no lock and allocates nothing, which is what the signal
// handler needs of it. `adding` keeps what the table already had: what a
// stop left for later turns is the same session's. noteLetGoCorpse says an
// instance noted was taken apart and marked as a corpse (rather than left
// whole), and letGoClassOf says so through `corpse`: a corpse does not name
// the class it was, and a framework that casts one says only "Ios32Corpse".
void noteLetGo(const void* obj);
void noteLetGoCorpse(const void* obj);
void publishLetGo(bool adding = false);
const char* letGoClassOf(const void* obj, bool* corpse = nullptr);

// Declared rather than included: bridge_sym.h is what the bridges' own chains
// use and nothing in this header needs its body.
class Sym;

// The device the guest is told it is running on.
//
// Here, and nowhere else, because there are five routes to these four facts --
// uname, sysctl by name, sysctl by number, NSProcessInfo and gethostname --
// and an app that reads one machine from one query and a different one from
// the next takes the branch meant for neither. A simulator's own answer for
// the machine is "arm64", which no 2013 device table contains; a Mac's answer
// for the node name is what its owner called it; and a Mac's core count and
// memory belong to no phone that has ever existed.
inline constexpr char kGuestMachine[] = "iPhone6,1";
// The machine the running guest is told: a device of the guest's own era --
// see guestMachineFor, which chooses it -- that agrees with the idiom, the
// model name and the screen the guest is shown. Set per launch; every route
// above reads this rather than the constant.
const char* guestMachine();
void setGuestMachine(const char* machine);
// The machine an app is told, from what its bundle says of itself: whether it
// runs as an iPad (see guestRunsAsPadFor), the SDK it was built against
// (linkedSdkNamed; zero for a bundle that names none, which predates the
// keys) and whether it declares the 568-point screen.
//
// An app looks its machine up in a table it shipped with, and the table ends
// where the app's own year did. An engine of 2011 maps hw.machine to a device
// generation through a list that stops at the iPad 2; "iPhone6,1" is not in
// it, the generation is unknown, and what the engine does with an unknown
// device is not what it does with a phone. So the answer is a device the app
// could have been written against:
//
//   as an iPad    iPad1,1 before SDK 4.3, iPad2,1 before 5.1, iPad3,1 after
//   a phone app   before SDK 7.0, iPhone5,1 if it declares the 568-point
//                 screen -- the first phone to have one -- and iPhone3,1 if
//                 not; kGuestMachine from 7.0 on
//
// The phone's choice is by the screen and not by the SDK alone so that the
// machine and UIScreen name one device: an app told 320x480 at twice the
// scale is on an iPhone 4, and one told 320x568 is on an iPhone 5.
//
// IOS32_ERA_MACHINE=0 answers kGuestMachine for every phone app, as before.
const char* guestMachineFor(bool as_pad, double sdk, bool supports_568);
inline constexpr char kGuestHostname[] = "iPhone";

// The hardware under whichever machine is named: the iPhone 5's, whose A6 is
// the processor this emulates -- 32-bit, armv7s (the hardware divide and
// VFPv4's fused multiply-add, which the loader picks a universal binary's
// armv7s slice for), two cores. Every number below is what an iPhone 5 on
// iOS 9.0.2 answered (tools/devprobe, os_machine.m: sysctl, host_info,
// NXGetLocalArchInfo, sysconf, NSProcessInfo). The names follow the machine
// told -- see guestBoardFor -- and the hardware does not: what an A7 answers a
// 32-bit process was never measured, an iPhone 4's single core and half a
// gigabyte would change how a game of 2010 threads its loading, and the
// emulated processor is an A6 whichever phone the guest was written for.
inline constexpr uint32_t kGuestCpuCount = 2;
// hw.memsize and hw.physmem: a gigabyte less what the kernel kept, as the
// device counts it; and hw.usermem, what was left after the kernel's own.
inline constexpr uint64_t kGuestMemoryBytes = 1064304640;
inline constexpr uint32_t kGuestUserMemoryBytes = 918822912;
// The line of that processor's data cache, in bytes, and its caches.
inline constexpr uint32_t kGuestCacheLineBytes = 64;
inline constexpr uint32_t kGuestL1CacheBytes = 32u << 10;  // instruction and data alike
inline constexpr uint32_t kGuestL2CacheBytes = 1u << 20;
// CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7S and CPUFAMILY_ARM_SWIFT.
inline constexpr uint32_t kGuestCpuType = 12;
inline constexpr uint32_t kGuestCpuSubtype = 11;
inline constexpr uint32_t kGuestCpuFamily = 0x1e2d6381;
// The timebase mach_absolute_time counts in, which is also this host's.
inline constexpr uint64_t kGuestTimebaseHz = 24000000;

// The board a machine is built on, as hw.model and hw.targettype name it:
// "N42AP" and "N42" for "iPhone5,2". hw.model is not the machine's identifier
// on a phone -- that is hw.machine -- and an app that matches hw.model against
// a table of identifiers matched nothing on a device either. Null for a
// machine this has no board for.
struct GuestBoard {
    const char* machine;
    const char* model;
    const char* target;
};
const GuestBoard* guestBoardFor(const char* machine);

// The kernel and the build of a system version the guest is told, as
// kern.osrelease, kern.osversion, kern.version and uname name them. Null for a
// version this has no row for, which is answered with the host's own, as every
// version was before. The rows are in selectors_slots_settings.mm, with where
// each came from.
struct GuestRelease {
    const char* version;   // "9.3.5", as UIDevice says it
    const char* build;     // kern.osversion, and NSProcessInfo's "(Build ...)"
    const char* darwin;    // kern.osrelease and uname's release
    const char* kernel;    // kern.version and uname's version
};
const GuestRelease* guestReleaseFor(const char* version);
// The row for the version the running guest is told (systemVersionOverride),
// or null when it is told the host's own.
const GuestRelease* guestRelease();

// What a page of the guest's is told the browser is, navigator.userAgent and the
// header alike: UIWebView's words for the version the guest is told, or, told none
// of the era's, for the host's as its own WebKit writes them. `pad` is the device
// the guest is told it is on.
std::string webUserAgentFor(const char* told_version, const char* host_version, bool pad);

// A counter raised by the context it belongs to and lowered by whichever other
// host thread takes that context's mutex away from it -- a destroy over a held
// mutex, or the main context's takeover. Both of ObjCBridge's critical-section
// counters are that shape, and since the uncontended acquire stopped taking
// the bridge, the raise happens outside every lock in the process.
//
// A bare std::atomic would be the whole of it, except that one of the two
// lives in GuestThread, and GuestThread lives in a vector whose slots are
// recycled by move-assignment -- which an atomic member deletes. So the copy
// is written out: it is made only for a dead slot being reused, under the
// bridge, with nothing else looking at either side, and the relaxed load in it
// is not a synchronisation point and is not meant to be one.
class LockCount {
public:
    LockCount() = default;
    LockCount(const LockCount& o) : n_(o.n_.load(std::memory_order_relaxed)) {}
    LockCount& operator=(const LockCount& o) {
        n_.store(o.n_.load(std::memory_order_relaxed), std::memory_order_relaxed);
        return *this;
    }
    operator std::atomic<uint32_t>&() { return n_; }
    uint32_t load(std::memory_order m) const { return n_.load(m); }
    void store(uint32_t v, std::memory_order m) { n_.store(v, m); }
    uint32_t exchange(uint32_t v, std::memory_order m) { return n_.exchange(v, m); }
    uint32_t fetch_add(uint32_t v, std::memory_order m) { return n_.fetch_add(v, m); }
    uint32_t fetch_sub(uint32_t v, std::memory_order m) { return n_.fetch_sub(v, m); }

private:
    std::atomic<uint32_t> n_{0};
};

// Whether Mach's thread calls name and stop guest contexts for real.
//
// Decided per app, by what its own image carries (see setMachThreadsForGuest),
// and IOS32_MACHTHREADS=0/1 overrides it either way. See the thread_get_state
// shim in libc_bridge for what "honest" means here and what it bought. A
// collector given a stop-the-world it can use will use it, and this side
// cannot yet be stopped safely everywhere it can be asked to stop, so it is
// turned on only for a guest whose own collector stops its threads by port.
//
// The constant port is not a neutral default for a Boehm collector, though: it
// makes every registered thread look like the one collecting, so each thread's
// stack bound is paired with the collector's own sp. A guest can die of
// exactly that -- see setMachThreadsForGuest -- and one that did was for a
// while the reason this stayed off.
bool machThreadsHonest();
// Whether the app about to run stops its threads by port, which is what
// decides machThreadsHonest; `bundle_id` names it in the log and decides
// nothing. Called once per launch, before any guest code; see
// setMachThreadsForGuest for why it is per app.
void setMachThreadsForGuest(const char* bundle_id, bool stops_threads_by_port);

// The screen geometry the guest is shown, as "WxH", or nullptr for the real
// one. Defaults to the size this app era was written for rather than being
// opt-in: launched from the home screen there is nowhere to set an environment
// variable, and without the override the guest hit-tests hundreds of points
// away from where its buttons are. IOS32_SCREEN=off asks for the real screen.
const char* screenOverride();

// The rectangle `-[UIScreen bounds]` answers, which is not always the shape of
// the surface the guest draws into.
//
// iOS drew that line by link time: an app linked before iOS 8 was told the
// fixed *portrait* bounds whatever orientation it was running in, and one
// linked on or after got the scene's. A landscape-only app of 2013 therefore
// read 320x568 and drew into a 568x320 view UIKit had turned for it, and the
// two numbers were allowed to disagree. Here they are the same string, so an
// app handed the landscape screen -- see setScreenFollowsOrientation -- is
// also told its screen is landscape, and every "is this the tall phone"
// test it makes on the height answers no.
//
// A guest that asks for the bounds and compares `size.height == 568` is the
// case. Told 568x320 it concludes it is on a 3:2 phone, lays a 480-point
// world out in a 568-point view and leaves eighty-eight points of black down
// one side -- the ortho, the viewport and
// its own touch offset all agreeing with each other and with nothing the
// player sees.
//
// So this answers the upright rectangle where iOS would have, and
// screenOverride goes on answering the shape of the surface for everything
// that frames a window or a view against it.
const char* screenBoundsOverride();
// Whether the guest about to run is one of those: handed the turned screen,
// and linked before iOS 8 so that iOS would still have told it the portrait
// bounds. Per launch, cleared by setScreenOverride like the rest.
void setScreenBoundsUpright(bool upright);
bool screenBoundsUpright();

// Whether a file URL is spelled to the guest the way the systems before iOS 7
// spelled it: "file://localhost/var/..." where today's say "file:///var/...".
// A guest can take its path out of CFURLGetString's answer by skipping
// strlen("file://localhost") characters; from today's spelling that is one
// character too many, the path begins "ar/..." and nothing opens. Set by the
// launcher from the guest's link date, as setScreenBoundsUpright is, and off
// for a host that says nothing. Only the strings a guest reads are respelled
// -- see ObjCBridge::eraURLString -- and the URL objects stay as they are, so
// what UIKit and the rest are handed has not changed.
void setFileURLsNameLocalhost(bool on);
bool fileURLsNameLocalhost();

// Whether the guest about to run was linked for the devices that had one
// core: against an SDK before iPhone OS 4.3, which is the system the first
// two-core device came with. On one core a thread at a real-time priority ran
// the moment it was woken and until it blocked, and code of that era could be
// written on it -- a wait with no predicate, a signal with no mutex. Code
// built later met real parallelism on the devices themselves and had to be
// right without it. Set by the launcher from the guest's link date, as
// setFileURLsNameLocalhost is, and off for a host that says nothing; see
// ObjCBridge::rtHandoffOn for what reads it and IOS32_RT_HANDOFF for the
// override.
void setGuestSingleCoreEra(bool on);
bool guestSingleCoreEra();

// Whether the guest about to run was built against an iPhone OS 2 SDK, whose
// output unit came with the AudioUnit canonical stream format of its day --
// 32-bit 8.24 fixed point, a buffer per channel, flags 0xC2C -- where today's
// comes with Float32, and iOS 9's does for an app of any SDK. A guest of that
// SDK may write 8.24 into a unit it never set a format on. Not for SDK 3 and
// later: thirteen guests of 3.0 and 3.1 with a unit of their own each set its
// format, and one of the iOS 4 years is seen to read it and take its Float32
// branch. Set by the
// launcher from the guest's link date, as setGuestSingleCoreEra is, and off
// for a host that says nothing; see AudioBridge::giveStartingFormat for what
// reads it and IOS32_ERA_AU_FORMAT for the override.
void setGuestCanonicalUnitEra(bool on);

// The SDK the guest about to run was built against, as a number -- 4.3, 6.1
// -- and zero for a bundle that names none, which is older than the key and
// falls before every version. Set by the launcher from linkedSdkOf, as
// setGuestSingleCoreEra is, and zero for a host that says nothing.
void setGuestLinkedSdk(double sdk);
double guestLinkedSdkTold();

// Makes this process a standalone app to what asks processIsTheGuest, its
// settings in the two domains named: for m32run, which has no Objective-C.
void actAsAStandaloneApp(const char* own, const char* shared);

// The scale a guest's OpenGL ES view comes up at when the guest never chose
// one. A CAEAGLLayer view was drawn at 1 until the app set
// -contentScaleFactor:, with one exception UIKit made from 4.0, when a
// screen first had a scale: a view whose class has a -drawRect: of its own
// was given the screen's, whatever its layer. A guest built since then may
// have a GL view with a -drawRect: it inherited from a base class and never
// set a scale, because it never had to: a guest that multiplies its viewport
// by -[UIScreen scale] and leaves the view alone, held at 1, draws the
// lower-left quarter of its screen across the whole of it.
//
// So: `told_scale`, the screen's scale as the guest is told it (never the
// host's), for a view that overrides -drawRect: in a guest linked against 4.0
// or later; 1 for every other. Pure. See guestDrawRectViewScale, which asks
// it for the running guest, and m32run --eagl-scale.
float eaglDefaultScale(bool overrides_draw_rect, double linked_sdk, float told_scale);
// That scale for a view of the running guest's that overrides -drawRect:,
// from the screen it is told and the SDK it was built against. 1 where
// IOS32_DRAWRECT_SCALE=0 says so, as it was for every view.
float guestDrawRectViewScale();
// Which file an app is given that asks UIImage for `file`, on the screen it is
// told, and at what scale. False where that is what UIKit makes of the name here.
//
// A name is the name of several files: "Board.png" beside "Board@2x.png" and
// "Board@3x.png", each also with "~iphone". UIKit takes the one made for the
// screen it runs on, which is the host's: an app told a screen of scale 2 was
// given the files of an iPhone 6 Plus, and an iPad app told a scale of 1 those of
// an iPhone 4. An app that has UIKit draw them sees no difference. One that reads
// the pixels -- a game making a texture -- had two or three times the size it
// asked for.
//
// So the file is chosen as the told screen's device does (fw.picture.files): the
// screen's own scale, then the plain one, then for a screen of 1 the doubled one;
// each with the device's name first. A picture there is only for a larger screen
// is left to UIKit, which has that too, and so is one asked for `by_name` of an
// app linked against iOS 8 or later that has "@3x" and no "@2x".
//
// And for an app linked before 4.0 on a screen of 1 an "@2x" it writes itself is a
// part of the name: UIKit has read the ending since iOS 4, and an iPad app of
// iPhone OS 3.2 may have named the doubled pictures of its phone version that way
// before. It asks for "Board@2x.png" to draw all its pixels as points; halved, as
// iOS 9 does too, its boards and titles are drawn in a quarter of their places.
//
// `device` is the host's ending, "~iphone" or "~ipad", under which the launcher
// gives an iPad app its own (see namesOnThisDevice); `there` says whether a file
// is. Pure; the second asks it for the running guest.
struct PictureFile {
    std::string file;
    float scale = 0;
};
bool pictureFileFor(const char* file, bool by_name, float told_scale, double linked_sdk, const char* device,
                    bool (*there)(const std::string&), PictureFile& found);
bool guestPictureFile(const char* file, bool by_name, PictureFile& found);
bool guestCanonicalUnitEra();

// The guest's own word for which way up it is drawing, as a
// UIInterfaceOrientation. The bridge calls the first when the guest sets the
// status bar's orientation; a host that can turn something leaves a hook for
// it with the second. Defined here rather than in the launcher because
// m32run links the bridge without it.
void noteGuestOrientation(int orientation);
void setGuestOrientationHook(void (*hook)(int orientation));
// Forgets that word: the guest about to be launched has said nothing yet.
//
// What a guest last said is the answer to -statusBarOrientation and
// -[UIDevice orientation] and the first thing hostInterfaceOrientation
// answers, and it was kept in a static nothing cleared, so a guest launched
// after one that had set the bar was answered with the other's word until it
// set the bar itself: its plist's orientation, set a few lines later by
// setGuestDeclaredOrientation, was never reached. A guest that sets the bar
// upright while it loads, launched a second time in the same process, had its
// landscape root controller asked whether it turns to portrait when it came
// on screen, answered no, and was not told which way up it was, where the
// first launch had told it.
//
// Called by the launcher once a launch, beside that launch's
// setScreenOverride, and not from inside setScreenOverride: the launcher
// calls that again in the middle of a session, when it decides a screen
// late, and what the guest has said by then is still what it said (see
// keepGuestSaidLandscape). m32run --said-orientation makes the calls.
void forgetWhatTheLastGuestSaid();

// The guest has called exit() with a status that says it failed, which on a
// device ends the process. Nothing here can end the host's process -- it is
// the launcher's -- so the session is what ends, and a host without a hook
// (m32run, the tests) carries on exactly as it did.
//
// A non-zero status always. A non-zero exit arrives in the middle of a
// launch, and what follows it is a guest that draws nothing while this side
// goes on asking it to -- Unity leaves its loop flag set and says "PlayerLoop
// called recursively!" every frame forever, which is a screen frozen on Now
// Loading with nothing in the log to say the app is gone.
//
// And exit(0) once the app has launched and until the stop begins (see
// ObjCBridge::cleanExitEndsSession). It was exempt because ten of sixteen
// apps measured called it after UIApplicationMain returned and went on
// working -- but UIApplicationMain no longer returns into main(), and an
// exit(0) from a callback is the app quitting: a "server cannot be reached"
// button, a quit of the guest's own from its display link. Left running, such
// a guest can take a touch after its exit and fault, and the stop that
// follows ends the launcher. An exit(0) in the farewell callbacks of a stop
// already under way says nothing new.
void noteGuestExited(int status);
void setGuestExitedHook(void (*hook)(int status));

// Called when a standalone app goes to the background, if it is one a phone
// ended there (ios32/leaving.h); the guest is told nothing of the background
// then. No hook, no such app: the launcher sets none.
void setGuestLeftHook(void (*hook)());
void (*guestLeftHook())();
// Whether the guest asks to be ended when it is left, by the
// UIApplicationExitsOnSuspend of its Info.plist.
void setGuestExitsOnSuspend(bool exits);
bool guestExitsOnSuspend();

// Called when the guest brings up chrome the launcher has already had its say
// about -- a navigation controller, a tab bar controller -- so that it can say
// it again. See GuestChrome.settleGuestBars: an app of this era lays its
// screens out below an opaque bar, and a bar the launcher never reached is
// translucent, which since iOS 7 means the screen under it starts at the top
// of the bar rather than the bottom. The launch-time sweeps cannot catch a
// controller the guest builds later; this is how they hear about one.
void setGuestChromeHook(void (*hook)());

// Called when the guest's word about its own status bar changes, with whether
// it shows the bar now (see ObjCBridge::guestShowsItsBarToTheHost): a
// -[UIApplication setStatusBarHidden:] in any of its three spellings that says
// otherwise than the guest's last one, or than its Info.plist where it had said
// none -- or, for a guest whose view controllers decide its bar, their answer
// changing when they are asked. Called from inside the guest's send, on the
// thread it was made on, or on the main thread where the launcher asked. The
// launcher's own bar follows the guest's over a guest the display's shape;
// null for a host with no bar of its own.
void setGuestStatusBarHook(void (*hook)(bool shows));
// Whether the launcher's own bar follows the running guest's: the guest is
// the display's shape, fitted to the display, and the launcher was not told to
// keep its bar (see HostStatusBar.follows in the launcher). Set by the
// launcher before the boot and kept up to date by its follower; false at the
// end of a session. Where it is false nothing asks the guest about its bar --
// no turn is taken and nothing of the guest's is sent -- and the status bar
// hook is not called, because nothing reads what it would say.
void setHostBarFollowsTheGuest(bool follows);
bool hostBarFollowsTheGuest();
// The number UIKit gives a status bar style an Info.plist names --
// UIStatusBarStyleDefault 0, BlackTranslucent and LightContent 1, BlackOpaque
// 2, DarkContent 3 -- and 0 for a name it does not know or none. Pure.
int statusBarStyleNamed(const char* name);
// The SDK an app was linked against, as a number -- 4.3, 6.1 -- off the two
// Info.plist keys that name one: DTSDKName ("iphoneos3.2") and, where that names
// none, DTPlatformVersion ("4.2 Seed 2"). Zero where neither does, which is
// older than both keys and falls before every version.
//
// The name comes first because it is the SDK and the other is the version of
// the developer tools' platform it was taken from. The tools of iOS 4 came with
// the SDK of 3.2 beside their own, for the iPad, and an app built with that one
// says "iphoneos3.2" and "4.0 GM"; those of 3.2 built for 3.0 and 3.1 the same
// way. The tools of iPhone OS 2 and the first of 3 wrote the name alone. Of 4,600
// apps of the time 354 name two different versions, and 1,229 only the name.
//
// Pure. The second reads it off an Info.plist, an NSDictionary*; whatever wants
// to know about a guest asks one of them or guestLinkedSdkTold, and no key itself.
double linkedSdkNamed(const char* sdk_name, const char* platform_version);
double linkedSdkOf(const void* info_plist);
// What an app has said about seeing through one of its bars, as the last of
// -setTranslucent: and -setBarStyle: left it. kStyle is UIBarStyleBlackTranslucent
// (2), which only an app linked before iOS 7 says it by. barWordAfter is the word
// after one more send, barIsSeenThroughFor the answer: with no word, a bar of
// before iOS 7 is opaque, and a later one is seen through unless its background
// picture has no clear pixel. Pure. See docs/uikit.md, "A bar the app asked to be
// seen through".
enum class BarWord { kNone = 0, kYes = 1, kNo = 2, kStyle = 3 };
BarWord barWordAfter(BarWord had, bool style, int value, bool seven);
bool barIsSeenThroughFor(BarWord word, bool seven, bool solid_picture);

// Called on the main thread, from inside the guest call that asked, the first
// time a guest turns the main run loop while the host is still waiting for
// its launch to return -- and once per launch. That turn is the moment the
// app is in a person's hands whatever the launch goes on to do: it is the
// only way a touch reaches a guest that has not returned, so an app that
// takes one is either running its whole session from inside the launch or
// waiting there on an alert for an answer, and in both whatever the host put
// up to say "starting" is now standing between the person and the app. Called
// directly rather than queued: the turn that follows may be in a mode of the
// guest's own, which runs nothing the main queue holds. See
// ObjCBridge::watchLaunchForTurns.
void setGuestRunsInLaunchHook(void (*hook)());

// Displays every layer in the tree under `root` that needs a picture and is
// neither hidden nor under a hidden one, a parent before its children, and
// answers how many it displayed. `root` is a CALayer. It is the display half
// of a Core Animation commit for one tree, with nothing committed: what a
// view's -drawRect: is called from, made to happen now rather than when the
// run loop next comes to its commit. See ObjCBridge::displayGuestWindows,
// which is who asks.
int displayLayersOwed(void* root);

// Called on the main thread when the guest sends -makeKeyAndVisible to one of
// its windows, once the window is adopted and before the send returns to the
// guest. That is the moment UIKit turned a landscape controller's view on a
// device, and an engine that measures its GL view in the lines that follow
// -- cocos2d-x does, in applicationDidFinishLaunching -- measured the turned
// shape. See onGuestWindowShown.
void setGuestWindowShownHook(void (*hook)(void* window));

// Called on the main thread when the view of `controller` has gone into
// `window` by a send of the guest's -- -[UIWindow addSubview:] with the
// controller's view, or -[UIWindow setRootViewController:] -- once the send
// has been forwarded and before it returns to the guest. Before iOS 6 that
// was where UIKit turned the first controller's view a window was given,
// which is earlier than -makeKeyAndVisible: an engine that makes its GL
// surface from the view between the two made it from the turned one. The
// window need not be one the bridge has adopted yet; it is adopted as it is
// shown. See onGuestControllerViewInItsWindow.
void setGuestControllerViewInWindowHook(void (*hook)(void* window, void* controller));

// Called on the main thread as the guest has taken a view straight in one of its windows, or the
// view of its root, out of it: the controller of another may be the one left in it. See
// lookWhoIsLeftInTheWindow.
void setGuestViewTakenOutHook(void (*hook)(void* window));

// Called on the main thread about a page of the guest's, a presented controller, with the
// controller it is presented on: `up` before it goes up, and otherwise once it is gone or on
// its way. See turnForAPage.
void setGuestPageHook(void (*hook)(void* page, void* presenter, bool up));

// Called on the main thread, on a turn of the main queue after the guest has
// framed one of its windows, turned a view straight in one or added a view
// to one, where that has changed whether the window is kept upright (see
// reconsiderUprightWindow): the launcher places it again, turned or not.
// And after the guest has given a view in a window the launcher turns a
// quarter turn, which may change which way the window is turned back (see
// Ios32AGuestTurnsAView and GuestTransition.quarterTurn(for:)).
void setGuestUprightWindowHook(void (*hook)(void* window));

// Called on the main thread, at the end of a turn in which a window lost the
// root the launcher gave it and has the view of a controller in it still: the
// windows are to be settled again, on a turn of their own. See
// ObjCBridge::sweepRootsLetGo.
void setGuestRootLetGoHook(void (*hook)());

// Whether the running guest turns its own scene rather than letting the host
// turn it. See noteGuestOrientation.
bool guestTurnsItsOwnScene();
// What the next guest should be told, as "WxH". Set from the app's declared
// orientation before it starts; an empty string restores the default.
void setScreenOverride(const std::string& spec);
// Whether the running guest runs as an iPad -- see guestRunsAsPadFor -- and so
// is told it is on one: the iPad idiom, the iPad's model name, the Info.plist
// keys an iPad reads, its main nib among them, and a 768x1024 screen (see
// guestScreen). Every other guest is told it is on a phone. Set per launch,
// after setScreenOverride.
void setGuestIsPad(bool pad);
bool guestIsPad();
// Whether a guest runs as an iPad, from what its UIDeviceFamily names -- the
// phone (1), the iPad (2) -- and whether the device under it is an iPad. As
// iOS decides it: an iPad app and nothing else is an iPad app wherever it
// runs (here it is told an iPad's screen on a phone, which is the only way it
// runs at all); a universal app runs as an iPad on an iPad and as a phone on
// a phone; and a phone app runs as a phone on an iPad too, which is how
// iPadOS runs one. A bundle that names neither is a phone app, as iOS reads
// it.
//
// So on a phone this is "iPad-only" and nothing more, exactly what was asked
// before the iPad was a host: a universal app was told it was on a phone
// even on an iPad, and showed its phone layout enlarged.
//
// Pure: the launcher asks it once per launch with the bundle's family and the
// host's idiom, and the harness with what it likes.
bool guestRunsAsPadFor(bool names_pad, bool names_phone, bool host_is_pad);
// Whether this guest expects `[UIScreen mainScreen].bounds` to follow its
// interface orientation rather than always answering the portrait rectangle.
//
// iOS draws the same line and draws it by link time: an app linked before iOS 8
// gets the fixed portrait bounds whatever it is doing, and one linked on or
// after gets the scene's. UIKit still carries the switch --
// -[UIApplicationSceneSettings screenBoundsIgnoresSceneOrientation] and
// `_isLinkedOnOrAfterYukon`, Yukon being iOS 8. So the answer is the app's own
// SDK, read out of its Info.plist; see guestScreen.
//
// It matters for one shape of app: a landscape one that does not turn itself.
// A game of 2010 laid its world out in the portrait numbers and rotated the
// result; Unity 4.6 does not -- it asks for the screen, believes the answer,
// and leaves the turning to a view controller UIKit is supposed to rotate.
// Told 320x568, such a guest builds a portrait world and the launcher then
// turns a portrait window into a landscape rectangle, which is a quarter turn
// out with the aspect ratio destroyed.
void setScreenFollowsOrientation(bool follows);
// The orientation the guest's own Info.plist says it launches in, told to the
// bridge only where the launcher leaves the window upright for the app to turn
// itself. See the definition: it is the answer iOS had already given the app
// before its first line ran, and an app that polls for it has no other source.
void setGuestDeclaredOrientation(int orientation);
// The orientation the guest was started in, a UIInterfaceOrientation: its
// plist's, LandscapeRight for one started on the landscape screen, 0 where
// neither says.
int orientationTheGuestStartedIn();
// Which way up the guest's own views are, as the UIInterfaceOrientation it is
// told when it asks: its own statement, then its plist, then a turn of the
// host that is on its way, then the scene.
int hostInterfaceOrientation();
// The same answer for a scene in `scene` (-1 for a host with none), which is
// what hostInterfaceOrientation asks with the scene's own. m32run
// --sideways-early asks it with a scene of its own.
int interfaceOrientationTold(int scene);
// The scene's UIInterfaceOrientation, -1 where there is no scene.
int sceneInterfaceOrientation();
// The part of the display the host has, in points and the way round the
// interface is, or false where there is no scene to ask. It is the scene's
// coordinate space and not its screen: the two are the same on a phone, and on
// a tablet in Split View or Stage Manager the scene is a window narrower than
// the screen it is on. A window covering the host is this size, a guest is
// fitted inside this, and a rectangle measured against the screen instead
// reaches past the edge the person sees into the app beside it.
bool hostSceneSize(double* width, double* height);
// A turn of the host to a landscape (3 or 4) that the launcher has decided
// and queued, said by the launcher as it decides. From then until the scene
// is seen in that orientation it is the answer the scene would give: to
// hostInterfaceOrientation below the guest's own word and its plist, and to
// a controller's -interfaceOrientation, which UIKit answers from the scene
// (see msgSend). UIKit of an app held sideways made its turn inside
// -makeKeyAndVisible, so what the launch callback asked after that send was
// answered landscape; here the turn runs after the callback has returned.
// It is not the guest's statement: a guest that then sets the bar to another
// orientation is heard as it always was, and the turn is no longer answered
// ahead (noteGuestOrientation). IOS32_SIDEWAYS_ANSWERED_EARLY=0 keeps
// nothing, and the scene answers when it gets there.
void noteTheHostIsBeingTurnedTo(int orientation);
// Per launch, and at every change of screen: see setScreenOverride.
void forgetTheTurnOnItsWay();
// Whether one has been said and not yet seen to land or been spoken against:
// one load, for a caller that would otherwise ask the scene at every send.
bool aTurnOfTheHostWasSaid();
// Whether such a turn has been said and the scene, in `scene`, is not in it
// yet. Seeing the scene in it is what ends the wait.
bool aTurnOfTheHostIsAwaited(int scene);
// The orientation of that turn while it is awaited, 0 otherwise: what a
// controller's -interfaceOrientation is answered ahead of the scene.
int orientationOfTheTurnOnItsWay(int scene);
// What a guest asking a view controller its -interfaceOrientation is
// answered, where the controller's class has no method of its own for it: a
// UIInterfaceOrientation, or 0 to leave the answer to UIKit.
//
// `ahead` is the landscape a turn of the host on its way is to
// (orientationOfTheTurnOnItsWay), which is the answer while there is one.
// Otherwise, where the launcher turns the guest's window rather than giving
// it the landscape screen (`screen_follows` false), the orientation the
// guest is told everywhere else (`told`, hostInterfaceOrientation): the one
// -statusBarOrientation and -[UIDevice orientation] answer. UIKit answers
// from a window and a scene the guest never sees -- in one run, portrait to
// a guest told LandscapeLeft -- and a
// guest that turns its own root view by the answer, as Unity 3 does as it
// starts where its plist names no UIInterfaceOrientation, starts drawing
// for it. A guest given the landscape screen is UIKit's to answer, as
// before.
//
// Of an app linked before iOS 6 (`sdk`, 0 for one that names none) the answer
// is the controller's own and not the bar's. An iPhone 5 on iOS 9 (fw.barasked.*
// in tools/devprobe) says what the window turned the controller to (`turned`),
// or what the bar was as its view went into the window (`entered`), however the
// app sets the bar afterwards; a controller that is in no window says what the
// bar is. A game sets the bar upright for a page of its own and, as it takes the
// page away, sets it to what its controller answers: told the bar, it stayed
// upright. An orientation the controller refuses is no answer:
// orientationAControllerSettlesFor. Given the landscape screen, such an app is
// answered what the controller was turned to while the bar says the same, and once
// it has set the bar itself (`spoken`); any other is UIKit's to answer. 0 is not
// known, for each.
//
// IOS32_CONTROLLER_KEEPS_ITS_TURN=0 answers by the bar, and
// IOS32_CONTROLLER_TOLD=0 nothing but the turn on its way. See m32run
// --controller-told.
struct AskedController {
    double sdk = 0;
    bool screen_follows = false;
    int told = 0;
    int ahead = 0;
    bool spoken = false;
    int turned = 0;
    int entered = 0;
};
int interfaceOrientationAControllerIsTold(const AskedController& asked,
                                          const std::function<bool(int)>& accepts);
// `wanted`, or where the controller refuses it the first it accepts of portrait,
// LandscapeRight and LandscapeLeft; portrait where it accepts none of them. An
// iPhone 5 answers upside down for one that accepts only that, and turns the
// window half round under it, which is not done here. `accepts` empty is one that
// could not be asked.
int orientationAControllerSettlesFor(int wanted, const std::function<bool(int)>& accepts);
// Whether the last to set the guest's status bar was the guest, and how many
// turns of the device it has been told of.
bool theGuestsWordStands();
uint64_t turnsOfTheGuestSoFar();
bool screenFollowsOrientation();
// Whether the guest has said, through -setStatusBarOrientation:, that it draws
// a landscape world -- whatever the launcher decided about its screen.
bool guestSaidLandscape();
// Puts that statement back after setScreenOverride, which clears it as part of
// a launch's state: a screen decided late, mid-launch, is not a new launch,
// and what the guest has already said is still what it said.
void keepGuestSaidLandscape(bool said);
// The boot's landscape screen taken back: the upright one again, and the
// window the launcher's to turn. For an app the plist made look UIKit-turned
// that turns its own world; see +reconsiderGuestRotation.
void guestTurnsItselfAfterAll();
// Whether that has been decided for the running app, by either of the two
// places that decide it: +reconsiderGuestRotation at a settle, or the main
// nib as it is read (see UIApplicationMain). Once decided it stays decided --
// a controller that turns up later is not the one UIKit would have turned.
bool guestTurnedItselfAfterAll();

// The value -[UIDevice systemVersion] answers with, or nullptr for the host's
// own. An app of this era reads it to decide what the system can do, and the
// host runs on a number no such app ever saw; see setSystemVersionOverride
// and ObjCBridge::eraSystemVersion.
const char* systemVersionOverride();
// Whether -[UIDevice systemName] is answered "iPhone OS" beside the version
// above: the name every system up to iOS 9 gave itself, iOS 9 on an iPhone 5
// among them, where iOS 10 and later say "iOS". So for a version before 10,
// and never for nullptr -- the host's own version, beside which the host's own
// name is told.
bool systemNameIsTheEras(const char* told_version);
// How -[UIFont leading] and -[UIFont lineHeight] are answered a guest linked
// against `linked_sdk` (guestLinkedSdkTold). An iPhone of iOS 9 answers them
// in three tiers by the app's link SDK (tools/devprobe, fw.fonts.metrics.*,
// measured for 3.1, 6.1, 7.1 and 9.0):
//   - kTheEras, before 7.0: both are the line height of iPhone OS 2 to 6,
//     eraFontLineHeight -- what -leading meant before -lineHeight came in iOS
//     4 as its better-named twin, and what an app of that age steps its lines
//     by;
//   - kLeadingIsTheLineHeight, from 7.0: -lineHeight is Core Text's, as the
//     host's is, and -leading is the same number;
//   - kTheHosts, from 9.0: -leading is the font's own line gap, 0 for most
//     fonts, as the host answers it.
// The device has 6.1 in the first and 7.1 in the second, so the line between
// them is inferred at 7.0, where UIFont became a Core Text font; and 7.1 in
// the second and 9.0 in the third, with 8.x not measured, so that line is
// inferred at 9.0.
enum class FontLineAnswer { kTheEras, kLeadingIsTheLineHeight, kTheHosts };
FontLineAnswer fontLineAnswerFor(double linked_sdk);
// The line height of iPhone OS 2 to 6: the font's ascender, its descender
// and its line gap, each rounded up to a whole point on its own -- Helvetica
// at 12 points ceil(11.04) + ceil(2.76) + 0 = 15, Arial at 12 11 + 3 + 1 =
// 15, Hiragino at 12 11 + 2 + 6 = 19 -- which is what the device answers, to
// the point, for every font it was asked of, with the ascender and descender
// it answers that app.
struct EraFont {
    double ascender, descender, line_gap;  // the descender below zero, as UIFont has it
};
double eraFontLineHeight(const EraFont& font);
// The parts of a font as it had them then, from its name, its size and
// today's. They are today's but for three (tools/devprobe, fw_fonts.m, at
// every size from 8 to 40): Helvetica, whose ascender had 0.15 of the size
// added to it in whole points, rounded up, and today has in full; the
// system's font, whose name begins with a dot and whose face, Helvetica Neue
// UI, had Helvetica's; and Courier, which was another face.
EraFont eraFont(const char* name, double size, const EraFont& todays);
// What each line of a text takes of its height: the line height without the
// gap.
double eraTextLine(const EraFont& font);
// How many lines of a text were laid within `height`, one at the least: as
// many as have their ascender in it, less the gap.
int eraLinesWithin(const EraFont& font, double height);
// What the next guest should be told its system version is, empty for the
// truth. Set from the app rather than globally: telling a guest it is running
// on an older system than it is makes it take the older of two paths, which is
// only right for a guest that cannot cope with the newer one.
void setSystemVersionOverride(const std::string& version);

// What one method type encoding marshals to -- "ok ret=... a0=..." with each
// by-value aggregate flattened to its field kinds and its size on each side,
// or "refused" for a signature no trampoline can be built for. A method with
// no trampoline cannot be called from native code at all, so which encodings
// this answers for is a property worth pinning; see m32run --encoding and
// tests/run_tests.py.
std::string describeEncoding(const char* enc);

// What a selector's name says about the reference its method answers with:
// "owned" for the alloc, copy, mutableCopy and new families, "init" for the
// init family, "none" otherwise. The guest's ledger of the references it
// holds is written from this; see m32run --family and tests/run_tests.py.
const char* describeSelectorFamily(const char* selector);

// Whether a C function's name puts it under CoreFoundation's Create Rule --
// "Create" or "Copy" as a word of a framework function's name, which says the
// object it answers with is its caller's to release. See m32run --family.
bool followsCreateRule(const char* symbol);

// Whether a C function's name makes it a framework type's own release or
// retain of its first argument -- CGImageRelease, CVBufferRetain -- which the
// guest's ledger hears of as it hears of CFRelease and CFRetain: "release",
// "retain", or "-". See m32run --family.
const char* describeTypedRefcount(const char* symbol);

// Whether a selector answers with the names in a directory -- NSBundle's
// -pathsForResourcesOfType:inDirectory: and NSFileManager's
// -contentsOfDirectoryAtPath:error: among them -- and that listing put in the
// order an iPhone OS volume gave it: by name, as HFSX's catalog kept them,
// and each name decomposed as HFS+ kept it. inVolumeOrder answers the
// listing itself when it is not an array of strings or of URLs or an
// enumerator, or is in that order already, and an autoreleased sorted copy
// otherwise -- an enumerator in that order for an enumerator. See
// msgSendBody.
bool answersDirectoryListing(const char* selector);
void* inVolumeOrder(void* listing);
// m32run --device-dirs's question: what a guest is told of the directory at
// `path` by NSFileManager -- kind 0 contentsOfDirectoryAtPath:error:, 1
// contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:, 2
// enumeratorAtPath:, 3 subpathsOfDirectoryAtPath:error:, 4 enumeratorAtPath:
// told to skipDescendants at "sub" -- as inVolumeOrder retells it, each name
// as fileSystemRepresentation's bytes; and for an enumerator whether every
// entry had its attributes.
std::vector<std::string> retoldDirectoryListing(const char* path, int kind, bool* attributes = nullptr);

// Whether a selector's answer is one the guest is told in its own terms after
// the framework has given it: a directory's listing as above, a path or URL
// inside a bundle -- which for the guest's own is said under its short link --
// and a URL's string, which a guest linked before iOS 7 reads with
// "localhost" in it. Asked once per selector; what is done with the answer is
// ObjCBridge::retoldResult's.
bool retellsResult(const char* selector);

// A text a framework wrote about objects of the guest's -- a description, a list's items
// joined, an exception's reason -- with each class in it by the name guestVisibleClassName
// tells: `text` itself where it names none. `about` is the object described, or null.
void* textWithGuestNames(void* text, void* about);

// A bundle's files of one type as a phone of before iOS 5 found them: a file whose
// name ends in the type, with or without a dot before it. `found` is what today's
// answers for the type and `everything` for no type at all, both arrays of paths or
// of URLs; `found` itself where nothing is missing from it. For a guest linked
// against an SDK of before 5.0.
void* resourcesTheEraFound(void* found, void* everything, void* type);

// Whether `selector` has a file's path or URL among its arguments by its
// keywords' names -- writeToFile:atomically:, fileExistsAtPath:,
// initWithContentsOfURL: -- or standardises the path it is sent to. Read once
// a selector, for CachedSel::kTakesPath.
bool selectorTakesPath(const char* selector);

// The size a controller's view out of its nib is set to as it is loaded, where
// the screen the guest is told is screen_w x screen_h: all of it, less `bar`
// points of status bar, whatever size and autoresizing mask the nib gave the
// view. The bar comes off the height, or off the width with `on_its_side`: an
// upright screen told to a guest that runs the long side across. A negative
// `bar` (archivedViewBar's "no") keeps the nib's size, and so does a part of a
// page: a view whose mask lets neither side follow (`pinned`) and that is
// smaller than the screen both ways, whichever way up, and neither as wide as
// it nor a phone's whole page. `changed` says whether the answer differs from
// the size asked about. See fitArchivedViewToScreen and m32run --archived-view.
struct ArchivedViewSize {
    double width;
    double height;
    bool changed;
};
ArchivedViewSize archivedViewSize(double width, double height, unsigned screen_w,
                                  unsigned screen_h, double bar, bool on_its_side, bool pinned);
// Whether a controller's archived view is set to the application frame as the
// era's UIKit set it on loading it, and how many points of status bar that
// frame lacks: -1 for "left as it is", otherwise 0 or 20. `resizes` is the
// controller's autoresizesArchivedViewToFullSize (IB's "Resize View From NIB",
// archived only when it is off, so a nib that says nothing reads yes; off for
// a controller made in code), `in_container` whether a container or a popover
// is to size the view instead, `shows_bar` whether the guest has a status bar
// on its screen, `full_screen` the controller's wantsFullScreenLayout, and
// `linked_sdk` the SDK the guest was built against: from 7.0 on every
// controller has its view under the bar. IOS32_ARCHIVED_FRAME=0 answers -1 for
// every view.
double archivedViewBar(bool resizes, bool in_container, bool shows_bar, bool full_screen,
                       double linked_sdk);
// The size a controller's view that UIKit's own -loadView made in code is
// given: where UIKit made it with no width or no height -- a table view
// controller's table today, which UIKit of iOS 3 to 9 made at the
// application frame -- that frame's size, screen_w x screen_h less `bar`
// points off its height; a view with both sides is kept, and so is every
// view for a negative `bar`. `changed` says whether the answer differs from
// the size asked about. See fitMadeViewToScreen and m32run --made-view.
struct MadeViewSize {
    double width;
    double height;
    bool changed;
};
MadeViewSize madeViewSize(double width, double height, unsigned screen_w, unsigned screen_h,
                          double bar);
// Whether such a view is given the application frame's size, and how many
// points of status bar the frame lacks: -1 for "left as it is", otherwise 0 or 20,
// as archivedViewBar answers for a nib's view. `in_container` is whether
// a container or a popover is to size the view instead, `shows_bar` whether
// the guest has a status bar on its screen, `full_screen` the controller's
// wantsFullScreenLayout. IOS32_LOADVIEW_FRAME=0 answers -1 for every view.
double madeViewGrowth(bool in_container, bool shows_bar, bool full_screen);
// Whether a controller's view that UIKit made, the size of the real screen,
// is given the upright screen the guest is told (screenBoundsOverride) and
// not the surface's size: `plain_class` is whether the controller is a
// UIViewController of the framework's own class and no subclass of the
// guest's, `linked_sdk` the SDK the guest was built against (zero for a
// bundle that names none), `bounds_upright` whether its screen answers
// upright on a surface the long side across (screenBoundsUpright).
//
// Before iOS 6 -loadView made that view at the application frame, upright,
// and a controller's view was turned only where the controller accepted the
// orientation -- which UIViewController's own
// -shouldAutorotateToInterfaceOrientation: did for portrait alone. So in a
// landscape app the view of a plain controller stayed 320x480 for good, and
// what a guest made from its bounds was made upright, once. From iOS 6 the
// plist and the controller's mask decided, and a plain controller was turned
// with its app. A subclass of the guest's answers the question itself, and
// its view is turned or left by that answer elsewhere.
//
// IOS32_PLAIN_VIEW_UPRIGHT=0 answers no for every view. See fitControllerView
// and m32run --plain-view.
bool aPlainControllersViewIsUpright(bool plain_class, double linked_sdk, bool bounds_upright);

// Whether a view controller is one the UIKit of its guest's day never turned,
// whatever the plist said: `plain_class` is whether it is a UIViewController
// of the framework's own class and no subclass of the guest's, `linked_sdk`
// the SDK the guest was built against (zero for a bundle that names none).
//
// Before iOS 6 UIKit turned a controller's view only where the controller
// accepted the orientation, and UIViewController's own
// -shouldAutorotateToInterfaceOrientation: accepted portrait alone. So in a
// landscape app a plain controller left its view upright in the upright
// window, and the app turned its own world inside it, as an app with no
// controller at all did: the question "did UIKit turn this app's interface"
// is answered for such a controller as for none. From iOS 6 the plist and the
// controller's mask decided, and a plain controller was turned with its app.
// A subclass of the guest's answers the question itself, and one that answers
// no to both landscapes was left upright as a plain one was: the settle asks
// it, and passes what it finds as `plain_class`. See refusesBothLandscapes.
//
// IOS32_PLAIN_CONTROLLER_UPRIGHT=0 answers no for every controller. See
// mainNibIsAWindowNobodyTurned, +reconsiderGuestRotationWithTurnedFurniture:
// and m32run --never-turned.
bool aControllerUIKitNeverTurned(bool plain_class, double linked_sdk);

// Whether UIKit of before iOS 6 knew nothing of `controller`, a UIViewController, in the
// window its view lies in: the view was there before it was the controller's, and has not
// been out since. Such a controller is asked nothing, told nothing and turned by nothing,
// as if it were not there. IOS32_VIEW_IN_BEFORE=0 treats it as any other. Main thread only.
// See ObjCBridge::aControllerIsGivenAView.
bool itsWindowNeverHeardOf(const void* controller);

// Whether the view of a controller that comes after the one UIKit turned the
// app's interface by was left upright, in the upright window of an app that is
// in landscape: `linked_sdk` the SDK the guest was built against,
// `one_was_turned` whether a controller of this launch has been turned,
// `on_its_own` whether the controller has no parent and no presenter and is no
// root, `accepts_a_landscape` its -shouldAutorotateToInterfaceOrientation:'s
// answer, no for one that has no such method.
//
// Measured on an iPhone 5 (fw.second.* in tools/devprobe): UIKit turned the
// one controller-backed view a window held, where its controller accepted the
// orientation. One put in beside it, or one whose controller accepts no
// landscape, stayed as -loadView made it, and an app that shows its game in
// one draws it on its side. IOS32_LATER_CONTROLLER_UPRIGHT=0 answers no for
// every view. See ObjCBridge::leaveUprightInItsWindow and m32run
// --left-upright.
bool aLaterControllersViewIsLeftUpright(double linked_sdk, bool one_was_turned, bool on_its_own,
                                        bool accepts_a_landscape);

// Which way an app linked before iOS 6 is turned for the controller whose view is the one left
// in its window, after the launch: a UIInterfaceOrientation, or 0 for no turn. `shown` is the way
// the app is shown, 1 for one whose window the launcher turns; `held` how the host is held, which
// decides between two it accepts; `accepts` the orientations its
// -shouldAutorotateToInterfaceOrientation: takes, as a mask; and `turned_for_one` whether the app
// is in landscape by a turn of this kind, which is taken back for a controller that is upright
// alone. Of an app that was in landscape from its launch such a controller's view is left upright
// (aLaterControllersViewIsLeftUpright). IOS32_TURN_FOR_A_LATER_ONE=0 turns for none. See
// docs/uikit.md, "An app turned for a later controller", and m32run --later-turn.
int turnForALaterController(double linked_sdk, int shown, int held, unsigned accepts,
                            bool turned_for_one);

// A rectangle -- or, of no size, a point -- of the upright window such a guest
// knows, `upright_w` by `upright_h`, where it lies in the landscape window it
// has here, and the way back. `quarter` is the turn the view is given: -1 in
// LandscapeRight, 1 in LandscapeLeft.
struct UprightPlace {
    double x, y, w, h;
};
UprightPlace placeInATurnedWindow(UprightPlace at, int quarter, double upright_w, double upright_h);
UprightPlace placeInTheUprightWindow(UprightPlace at, int quarter, double upright_w,
                                     double upright_h);

// Whether a guest's method is one of UIResponder's four touch callbacks,
// -touchesBegan:withEvent: and its three fellows, with a set and an event for
// its arguments. `encoding` is the method's.
//
// By the arguments as well as the name, and by the whole of the name. A game's
// own -touchesMoved:... can take two numbers, called through an NSInvocation,
// and any guest class can give one of the four names to another thing; the
// bridge counts what a callback was handed, on the way in and out, and read a
// position as the event.
bool isATouchCallback(const char* selector, const char* encoding);

// Whether a view the guest put straight in a window of the landscape screen's
// shape, with no controller of its own, was turned and placed for the upright
// window of its day. Before iOS 8 a window stayed upright and UIKit turned the
// controller's view in it, so what an app put beside that view it turned
// itself, by the status bar's orientation: a social SDK's sign-in dialogue goes
// into the key window over the game, its middle at the middle of the upright
// screen, under CGAffineTransformMakeRotation(M_PI_2) for LandscapeRight, from
// a thousandth of its size up to a little over it and back.
//
// Yes where the guest was linked before iOS 8 (`sdk` as major.minor, 0 for a
// bundle that names none), the window is the long side across, `orientation` --
// the one the guest is told -- is a landscape, a, b, c and d are that
// landscape's quarter turn at any scale, and the view, `view_w` by `view_h`, is
// neither the window's size nor that upright, which is a screen's content and
// overlayTurnInItsWindow's to answer as it goes in. One of the window's size
// that is given its turn when it is in the window already (`there`) is not
// asked about there: a social SDK's full page goes in level, the long side
// across, and is turned as its animation ends. IOS32_TURNED_FOR_UPRIGHT=0
// answers no for every view. See ObjCBridge::standUprightIfTurnedForIt and m32run
// --turned-for-upright.
bool aViewIsTurnedForTheUprightWindow(double sdk, int orientation, double a, double b, double c,
                                      double d, double view_w, double view_h, double window_w,
                                      double window_h, bool there);

// Whether a view the guest takes out of its superview is gone with the guest's
// last -release, for an app built against `linked_sdk`, rather than when the
// pool around it is drained. UIKit retains and autoreleases a view it takes
// out, and the iPhone 5's of iOS 9 does whatever SDK the app was built against
// (fw.ends.* in tools/devprobe). The systems an app of before iOS 5 was made
// on did not: a game built against 4.2 keeps its one loading view in a
// variable that view's -dealloc sets to nil, and puts the next one there right
// after it releases the last. IOS32_TAKEN_DOWN_AT_ONCE=0 answers no. See
// GuestTakesViewDown and docs/uikit.md.
bool aViewTakenDownGoesAtItsRelease(double linked_sdk);
// Whether UIKit looks, as a controller's view goes into a window, that it goes into
// the view of the controller's parent, for an app linked against `linked_sdk`: from
// 5.0. The same SDK parted -parentViewController from the controller that presents
// this one, which an app linked before it is still answered with. See
// objc_bridge/said_parents.mm.
bool aHierarchyIsChecked(double linked_sdk);
// Whether a second -start of an NSThread that is still running comes back with
// nothing done, for an app linked before iOS 4.0, instead of raising. The
// iPhone 5's of iOS 9 raises "attempt to start the thread again" whatever SDK
// the app was built against (fw.thread.again.* in tools/devprobe). A game built
// against 3.2 starts the one thread of its loop again as every match begins:
// raised there, nothing catches it and the app is gone, so its own system let
// it be. IOS32_THREAD_AGAIN=0 answers no. See docs/threads.md.
bool aRunningThreadMayBeStartedAgain(double linked_sdk);

// Whether a view's transform is a rotation by no whole number of quarter
// turns -- the slant CGAffineTransformMakeRotation(90) makes, ninety radians
// where degrees were meant. UIKit's turn of a root controller set its view's
// transform outright, so a slant like that never showed on a device. See
// tellControllerWhichWayUp and m32run --slant.
bool isASlantNoTurnMeant(double a, double b, double c, double d, double tx, double ty);

// The bounds a window of the iPhone OS 3 era gave the view of the controller
// it rotated, where the guest has made the turn itself and left the bounds
// upright. Such a window had no root controller; the controller of the first
// controller-backed view put into it was the one it turned to the interface
// orientation, and turning was two things -- the quarter turn on the view's
// transform, and the window's own size transposed for its bounds. A guest
// that frames the view with the window's bounds and then sets the turn for
// the orientation itself has done the first and left the second to the
// window: its landscape content, laid out by autoresizing from a nib of
// 320x480, is placed for an upright view and hangs off the end of the screen.
//
// `transposed` only when all of it holds: the window is upright, taller than
// it is wide, as every window of that day was and as one the launcher has
// laid on a landscape screen is not; the transform is a quarter turn and
// nothing else, unscaled and unmoved; the view's bounds are the window's, to
// half a point, and not yet its transpose; and the turn is the one the
// orientation the guest is told it is in asks for --
// UIInterfaceOrientationLandscapeRight (3) a positive quarter, LandscapeLeft
// (4) a negative one, as CGAffineTransformMakeRotation spells them and as
// tellControllerWhichWayUp turns a view. A view the guest gave landscape
// bounds itself, a square one it turns inside the window, a view of some size
// of its own, and a turn that is not the interface's are all arrangements the
// guest finished, and are left as they are. See
// GuestChrome.passOverItsOwnTurn and m32run --turned-bounds.
struct TurnedViewBounds {
    double width;
    double height;
    bool transposed;
};
TurnedViewBounds boundsOfAViewTurnedInItsWindow(double a, double b, double c, double d,
                                                double tx, double ty,
                                                double view_w, double view_h,
                                                double window_w, double window_h,
                                                int orientation);

// Whether a quarter turn the guest put on the content view of its window is
// one too many, now that the window is the long side across. A guest that
// was not rotated through a root controller made its view landscape by hand:
// bounds of the window's size transposed, 480x320 in a window of 320x480, and
// a quarter turn for the orientation the device reported. On a device the
// window stayed upright, and where a controller accepted the orientation
// UIKit's own turn set the view's transform outright to that very turn. A
// window the launcher has laid on a landscape screen is 480x320 itself, and
// there UIKit's turn means the size and no rotation: the guest's turn left
// in, the view is drawn on its side and the window shows a 320x320 corner of
// it.
//
// True only when all of it holds: the window is wider than it is tall, by
// more than half a point; the transform is a quarter turn of either sign and
// nothing else, unscaled and unmoved; and the view's bounds are the window's
// bounds, to half a point. A view in an upright window, one whose bounds are
// the window's transpose, a slant, a half turn, a scaled or moved turn and a
// view of a size of its own are left as the guest made them.
// IOS32_TURN_TOO_MANY=0 answers no for every view. See
// GuestChrome.undoEraTurns, tellControllerWhichWayUp and m32run
// --turn-too-many.
bool isAQuarterTurnOneTooMany(double a, double b, double c, double d, double tx, double ty,
                              double view_w, double view_h,
                              double window_w, double window_h);

// What is done with a view the guest has turned and put into one of its
// windows, as it goes in: the era's compensating turn, which is one too many
// in a window that is landscape already. See unturnWindowOverlay.
//
// kOverlayTurnFills: the turn comes off, the view has the window's bounds
// already. kOverlayTurnTransposed: the turn comes off and the view is given
// the window's bounds, which it had the other way round. kOverlayTurnKept:
// the view is left as the guest made it.
//
// Only in a window that is the long side across, by more than half a point.
// A window that is still upright is one the turn was written for: a guest
// handed the landscape screen makes its window from UIScreen's upright
// bounds all the same, and the launcher lays it the long side across at the
// settle after the launch. A library's approval screen put up during the
// launch was turned a quarter for exactly that upright window; undone there,
// its root was 320x480 when its pages were framed 480x320 inside it, the
// settle then found a guest that turns its own world and the bridge turned
// the root again, and the pages came out 640x160 with their buttons off the
// end. Left alone in the upright window, the turn is right if the window
// stays upright, and the settle takes it off if the window does not (see
// isAQuarterTurnOneTooMany).
//
// And only a quarter turn, on a view that has the window's bounds or their
// transpose, to half a point; a GL view at the transpose keeps its turn,
// because the app draws its world turned to match it. `gl` says the view's
// layer is a GL surface. See m32run --overlay-turn.
//
// `orientation`, where it is not nought, is the landscape the guest is told, and
// says that the view goes into another that fills the window. That one UIKit may
// have turned, and a turn inside it is one too many only where it is made for
// that landscape -- b above nought for LandscapeRight (3), below for
// LandscapeLeft (4). The other way round is no compensation for a window: a
// picture book's page, drawn on its side in its image files, is turned back
// from the landscape in its controller's view.
enum OverlayTurn { kOverlayTurnKept = 0, kOverlayTurnFills = 1, kOverlayTurnTransposed = 2 };
OverlayTurn overlayTurnInItsWindow(double a, double b, double c, double d,
                                   double view_w, double view_h,
                                   double window_w, double window_h, bool gl,
                                   int orientation = 0);

// Whether a view the launcher gave its upright window's shape takes back the
// shape it had, as the guest sends it a transform of its own.
//
// The launcher gives a view that is its window's transpose the window's shape
// (GuestChrome.turnToTheWindow), which is right for a view the guest leaves
// as it is. On a device of the guest's years the window was upright and
// nothing reshaped a view straight in it: a guest with a landscape view in
// its nib -- 1024x768 at the middle of a 768x1024 window -- turned that view
// a quarter itself and it covered the window exactly. Reshaped first, the
// same quarter turns the upright shape on its side: a 768x1024 view lying
// 1024x768 across a 768x1024 window, a quarter of the window bare and the
// picture drawn for the other shape.
//
// Yes for a quarter turn with no scale -- the cosines nought and the sines
// one in size, to a thousandth, as overlayTurnInItsWindow reads one -- sent
// to a view that still has the upright window's shape, to half a point,
// where the shape kept for it is that window's transpose. No for any other
// transform (the identity a guest sets before its turn, a half turn, a
// scaled turn), in a window that is the long side across, for a view the
// guest has given a shape of its own since, and for a kept shape that is not
// the transpose. IOS32_TURN_TAKES_BACK_SHAPE=0 answers no for every view.
// See Ios32AGuestTurnsAViewShapedForItsWindow and m32run
// --turn-takes-back-shape.
bool aGuestTurnTakesBackItsShape(double a, double b, double c, double d,
                                 double view_w, double view_h,
                                 double had_w, double had_h,
                                 double window_w, double window_h);
// The launcher has kept the shape of a view under "ios32ShapedForItsWindow"
// on its layer: from here on a guest's -setTransform: of a view is looked at.
// See GuestChrome.turnToTheWindow.
void aViewWasShapedForItsWindow();
// This side has given `view` a quarter turn a device never made, -1 or 1, or
// with 0 has taken it off: the view stood level in the upright window there, and
// what the guest says and asks of its place and its transform is of that one. The
// launcher's for a view a window kept (turnWhatTheWindowKept), and the renderer's
// for a GL view given its old shape back (watchTheTurn). Main thread only.
void aViewHasATurnOfOurs(void* view, int quarter);
int theTurnOfOursOn(void* view);
// The guest takes `view` out of its superview, or puts it into `into`, another view: a
// turn of ours is taken off it first, with its middle where it was in the upright
// window. The turn is for the window that lies across, and out of it the view has what
// the guest gave it. Not one GL is drawn in, whose turn the renderer looks after.
void aViewLeavesItsWindow(void* view, void* into);

// Whether a window of the guest's is kept upright, the portrait screen it was
// framed as, and given the launcher's quarter turn as a whole -- the turn a
// guest that turns its own world has on every window -- where every other
// window of a guest handed the landscape screen is laid the long side across
// and not turned.
//
// On iPhone OS 3 UIScreen was 320x480 whatever way the phone was held, and
// UIKit turned the view of a controller and nothing else: a window with no
// controller in it stayed upright, and a library that put a panel up in a
// window of its own turned the panel itself, in the upright window's
// coordinates, for the orientation it was told. A social SDK's notice does
// that: a window made with -init, framed as UIScreen's 320x480, and a 300x150
// panel in it turned [0,1,-1,0] for LandscapeRight and moved to the right
// edge of the upright window, which the hand that held the phone made the
// top of the picture. Here such a window is not turned and the panel lay on
// its side; laid the long side across, the panel's turn and its place were
// still the upright window's.
//
// Yes only when all of it holds: the guest was linked before iOS 8 (`sdk` as
// major.minor, 0 for a bundle that names none, which is older than the key);
// it was handed the landscape screen -- `screen_w` x `screen_h`, the surface
// it draws into, the long side across; the window has no root controller and
// no controller's view straight in it (`controlled` says it has); its bounds
// are that screen upright, to half a point; `orientation` is LandscapeRight
// (3) or LandscapeLeft (4) and a view straight in the window carries the
// quarter turn the guest drew for it -- [0,1,-1,0] for 3, [0,-1,1,0] for 4,
// a, b, c and d to a thousandth, wherever it is moved to; and that view is
// neither the window's size nor its transpose, to half a point, which is a
// screen's content and unturnWindowOverlay's and undoEraTurns' to answer.
// No for the other sign, a half turn, a scaled turn, no turn, a window of
// another size, an upright screen and an SDK of 8.0 or later.
// IOS32_UPRIGHT_WINDOWS=0 answers no for every window. See
// reconsiderUprightWindow and m32run --upright-window.
bool aWindowStaysUpright(double sdk, double screen_w, double screen_h, bool controlled,
                         double window_w, double window_h, int orientation,
                         double a, double b, double c, double d,
                         double view_w, double view_h);

// Asks aWindowStaysUpright of `window`, a UIWindow of the guest's, with each
// view straight in it and what the running guest is -- its SDK, the screen
// it draws into, the orientation it is told -- and keeps the answer on the
// window's layer under "ios32UprightWindow", where the launcher reads it at
// every placement (GuestTransition.staysUpright). True where the answer is
// not the one kept. On the main thread; false and nothing kept on a host
// without UIKit. See Ios32AWindowMayStandUpright, which asks it as the guest
// changes such a window, and +[Ios32Runtime reconsiderUprightWindows].
bool reconsiderUprightWindow(void* window);

// Whether the value of an Info.plist's UIInterfaceOrientation names an
// orientation at all: a string with Portrait or Landscape in it, which is
// all any reader of that key looks for. Anything else -- the empty string an
// editor wrote for a row left unchosen, a word that is no orientation, no
// string -- is a key that says nothing, and is read as a key that is not
// there. See guestLaunchOrientation and m32run --orientation-name.
bool isAnOrientationName(const char* name);

// The UIInterfaceOrientation an orientation's name in an Info.plist stands
// for, as a number: 4 for a name that ends in LandscapeLeft, 3 for any other
// with Landscape in it, 2 for PortraitUpsideDown and 1 -- Portrait -- for
// everything else, nil and the empty string included. Every reader of a
// launch orientation that wants a number asks this; the launcher keeps the
// same pair as ios32/Landscape.swift.
//
// The numbers follow UIInterfaceOrientation's names, and UIDeviceOrientation's
// cross them: the home button on the left is UIInterfaceOrientationLandscapeLeft
// and UIDeviceOrientationLandscapeRight, both 4 -- the interface leans one way
// because the device leans the other -- and the home button on the right is
// UIInterfaceOrientationLandscapeRight and UIDeviceOrientationLandscapeLeft,
// both 3. A name read as the device's is a whole picture upside down and
// nothing in any log. See m32run --orientation-number.
int interfaceOrientationNamed(const char* name);

// Which entry of an Info.plist's UISupportedInterfaceOrientations a guest is
// launched in where no UIInterfaceOrientation is given: the index into
// `names`, the array as it is written.
//
// The first, which stands for the way a person held a game whose array
// begins with a landscape -- except that an array beginning with
// PortraitUpsideDown that also lists Portrait launches in Portrait. The
// array is a set of ways up an app may be turned to, and a device held
// upright started it upright if it could; none of any era started an app
// upside down that listed Portrait. Twenty bundles of one corpus list
// PortraitUpsideDown first, as an editor happened to write the four, and
// were told orientation 2. An array of PortraitUpsideDown without Portrait
// is left its first entry, and so is every array that begins with anything
// else. Nought for an empty one. See guestOrientationName and m32run
// --orientation-name, which answers this for an argument with commas in it.
size_t launchOrientationAmong(const std::vector<std::string>& names);

// Whether the orientation a guest says it is drawing for, the argument of
// its -setStatusBarOrientation:, is one the host is turned by: any of the
// four UIInterfaceOrientations, and nothing else.
//
// They are numbered 1 to 4 and the two landscapes come last, LandscapeRight
// 3 and LandscapeLeft 4. The first form of this stopped at LandscapeRight,
// taking it for the largest, so a guest that said LandscapeLeft was never
// heard: the bridge recorded the 4 and told the guest 4 from then on (see
// noteGuestOrientation), while the host kept its plist's answer. Where the
// plist says nothing that answer is upright, and the guest was not one that
// turns its own world either, so no window was turned for it -- where the
// same guest saying LandscapeRight had its window turned and the host with
// it. IOS32_HEAR_LANDSCAPE_LEFT=0 leaves 4 unheard, as it was. See
// onGuestOrientation and m32run --host-hears.
bool aGuestOrientationIsHeard(int orientation);

// Whether a guest's -setStatusBarOrientation: is to do nothing here either: a
// guest linked against iOS 6 or later, started in a landscape, that sets the
// bar upright. A game sets it so, and to its landscape again, as it takes the
// music picker down, in a root that names portrait alone; the first was heard,
// the second refused, and the game was left on its side in an upright host.
// `started` is orientationTheGuestStartedIn's answer. aRootRefusesTheBarOrientation's
// switch turns it off.
bool aSetOfTheBarDoesNothing(int orientation, double linked_sdk, int started);

// Whether the root controller of a guest's window keeps a status bar
// orientation the guest asks for from turning the host.
//
// `linked_before_6` is the guest's SDK and `root_allows` the
// UIInterfaceOrientationMask the root its window was given by the guest
// answered -supportedInterfaceOrientations with -- nought where the window
// has no such root, or the root has no answer of the guest's own.
//
// For a guest linked against iOS 6 or later -setStatusBarOrientation: did
// nothing at all: an iPhone 5 on iOS 9 answers the orientation it had, whatever
// the root controller supports (fw.barset.* in tools/devprobe). What such a
// guest sets is still heard as its word for how it draws, where nothing says
// otherwise. A guest linked against iOS 6, landscape by its
// plist and by a root that answers the two landscapes, can set the bar
// upright while it loads. Heard, that turns the host upright under it, and
// its landscape window is fitted into the upright screen as a band a quarter
// of the screen high. So a root that names orientations and not the one asked
// for refuses it, and the host stays.
//
// Never for a guest linked before iOS 6. There the call turned the bar
// whatever any controller said, and a guest that set the bar to an
// orientation its root refused is the guest that turns its own world: the
// root's -shouldAutorotateToInterfaceOrientation: answers portrait alone,
// UIKit leaves its view upright, and the guest draws a quarter round and says
// so with the bar. That statement is the one thing the host is turned by.
// IOS32_BAR_REFUSED_BY_ROOT=0 has no root refuse anything, as before. See
// onGuestOrientation and m32run --host-hears, whose <orientation>@<mask>
// asks this.
bool aRootRefusesTheBarOrientation(int orientation, bool linked_before_6,
                                   unsigned long root_allows);

// Whether a quarter turn on the view of a root controller that has just
// accepted the landscape its window is in is one UIKit's turn would have
// written over. That turn set the root view's transform and bounds outright,
// whatever the guest had left in them, so on a device the view came out the
// long side across however it went in. A window the launcher has laid on a
// landscape screen is that shape itself, and there the turn is the size and
// no rotation.
//
// True for the view isAQuarterTurnOneTooMany answers for -- a quarter turn on
// bounds that are the window's -- and for the same turn on bounds that are
// the window's transpose. That second one is a view the guest turned by hand
// in the upright window it made, 480x320 turned in 320x480, which today's
// UIKit then resized with the window: a root view is kept to its window's
// frame, and the frame of a view under a quarter turn is its bounds the other
// way round, so in a window of 480x320 it is left 320x480 and turned. An
// engine that made a 480x320 drawable for it draws that squeezed into the
// upright layer and lying on its side, and every touch lands a quarter turn
// from what it was aimed at.
//
// Only for the controller's turn, where the controller has said yes to the
// orientation: at the launcher's settle a transposed view under a turn may be
// an overlay or furniture that is right as it is, and isAQuarterTurnOneTooMany
// alone is asked there. A view in an upright or square window, a slant, a
// half turn, a turn scaled or moved, and a view of a size of its own are left
// as the guest made them. IOS32_TURN_TOO_MANY=0 answers no for every view.
// See tellControllerWhichWayUp and m32run --root-turn.
bool isARootTurnUIKitSetOutright(double a, double b, double c, double d, double tx, double ty,
                                 double view_w, double view_h,
                                 double window_w, double window_h);

// Whether a size a controller's -willRotateToInterfaceOrientation:duration:
// left on its view is one UIKit's turn wrote over: the size the view had
// before the callback and the size it has after, in points.
//
// UIKit of iPhone OS 3 to iOS 7 sent that callback and then made the turn,
// which set the root view's bounds to the window's turned size whatever the
// callback had left there, so a size written in it never showed on a device.
// Today's UIKit sends the callback from its own rotation and only resizes the
// window afterwards, and the written size goes through that resize by the
// view's autoresizing mask and comes out as something nobody chose.
//
// True where a side differs by half a point or more and the view had a size
// before. Not for the same size, nor one that differs by the dust a window
// turned and turned back leaves in it (479.99999999999994), nor for a view
// that had no size to put back. IOS32_TOLD_SIZE=0 answers no for every view.
// See ToldSizeGuard and m32run --told-size.
bool isASizeUIKitsTurnWroteOver(double before_w, double before_h,
                                double after_w, double after_h);

// The controllers the guest has in popovers now, an NSArray of them. They are in
// a window of this side's, where no walk of the guest's windows finds them. Main
// thread, the launcher only.
void* guestPopoverContents();
// The scale a popover's content is drawn at to be seen whole, 1 where it fits.
// `want` is the size an iPad app gave it and `room` what the screen has for one;
// content that scrolls down is only fitted across, since it can be reached.
// IOS32_POPOVER_FIT=0 answers 1. See Ios32PopoverController.
double popoverContentScale(double want_w, double want_h, double room_w, double room_h, bool scrolls);
// Whether a presentation or a dismissal is made before the call that asks for it
// returns, as UIKit made them for an app linked before iOS 8.0; since then they
// are put off to the end of the turn. An app that does not say its SDK is taken
// for one of those. IOS32_TRANSITIONS_AT_ONCE=0 answers no. See
// ObjCBridge::finishTransition.
bool transitionsAreMadeAtOnce(double linked_sdk);
// Whether a view that its app has just put into its window is one UIKit's turn
// gave another size and another turn: by its transform, the size of its bounds
// and the window's.
//
// UIKit of before iOS 6 turned the first controller's view inside -addSubview:
// and set its bounds to the screen's landscape and its transform to the quarter
// turn, whatever the app had given it. On an iPhone 5 a view of 1136x640 with a
// quarter turn of either hand on it or none, one of 113.6x64 and one drawn twice
// as large all came out as an untouched one does (fw.turned.own.* in
// tools/devprobe). An app that has nibs in pixels for the larger phones loads
// one of 960x640, turns it by hand and has 480x320 to draw in.
//
// False for a level view that is the window's own shape, upright or the long
// side across, or that less a status bar: the turn of such a one is the
// launcher's to make as it always has. IOS32_FIRST_VIEW_OUTRIGHT=0 answers no
// for every view. See theTurnSetsItOutright in guest_runtime.mm, which asks it of
// a view straight in the window or the root controller's, and only once the
// controller has accepted the landscape, and m32run --first-view.
bool aFirstViewIsSetOutright(double a, double b, double c, double d, double tx, double ty,
                             double view_w, double view_h, double window_w, double window_h);
// And whether a level one of those has the landscape's shape in a window that is
// upright: the screen's, the long side across, or that less a status bar.
//
// It has the size the turn would give it and none of the turn. On the iPhone 5
// it got that too, 568x320 under a quarter turn (fw.turned.own.across). Where
// the launcher lays the window itself across, such a view fits it as it is; in
// one it turns as a whole, for an app that turns its own world, the page lay on
// its side with a quarter of it outside: a game's scoreboard, 1024x768 in its
// nib. IOS32_FIRST_VIEW_OUTRIGHT=0 leaves it.
bool aLevelViewLiesAcross(double view_w, double view_h, double window_w, double window_h);

// The same question of the view's size and its place: the size of its bounds
// and its centre before -willRotateToInterfaceOrientation:duration:, and the
// ones it has after.
//
// The turn that followed the callback set the root view's centre as it set
// its bounds, so a view the callback moved was where the window's content
// belongs again on a device, as one it resized was that size again. A game
// template of 2010 hands -setFrame: a rect whose size it set and whose origin
// it did not: the size is the view's own on a screen of scale one, and the
// origin is whatever the stack held -- the view two points off in one launch
// and millions of points off in the next, out of its window.
//
// True where isASizeUIKitsTurnWroteOver is, and where the size stands and
// the centre is half a point or more from where it was, or is no number. Not
// for a view that had no size, and IOS32_TOLD_SIZE=0 answers no for every
// view here too. See ToldSizeGuard and m32run --told-size.
bool isAFrameUIKitsTurnWroteOver(double before_w, double before_h,
                                 double before_cx, double before_cy,
                                 double after_w, double after_h,
                                 double after_cx, double after_cy);

// -[UIApplication statusBarFrame] as the guest's era answered it.
//
// Today's UIKit answers CGRectNull for it in a scene-based app -- an origin of
// infinity -- and a guest that moves its views down by the bar's origin plus
// its height put every one of them at y = infinity. A device of the era
// answered the bar's rectangle in the screen's coordinates, or CGRectZero
// when the bar was hidden.
//
// `hidden` is the guest's own word, its Info.plist's or the last
// -setStatusBarHidden: it sent. `screen_w` by `screen_h` is the screen as
// -[UIScreen bounds] answers this guest (screenBoundsOverride), `orientation`
// the UIInterfaceOrientation it is told (hostInterfaceOrientation), and
// `follows` whether its screen follows its interface, which is that it was linked
// against iOS 8 or later. The bar is twenty points on every device of the
// era, a phone or an iPad, and as wide as the screen. Before iOS 8 the screen
// stayed upright under a landscape interface and the frame was the strip the
// bar covers on that upright screen: down the right-hand side for
// UIInterfaceOrientationLandscapeRight (3), down the left for LandscapeLeft
// (4), along the bottom upside down (2). A guest told a screen that is
// already the long side across has the bar along its top.
//
// False, and nothing written, under IOS32_STATUS_BAR_FRAME=0: the guest is
// then given whatever UIKit answers. See m32run --statusbar.
bool guestStatusBarFrame(bool hidden, unsigned screen_w, unsigned screen_h, int orientation,
                         bool follows, float out[4]);

// A BOOL a guest's method answered, as this side reads one.
//
// On the guest BOOL is a signed char, and YES is any byte that is not zero:
// a 32-bit caller tested the byte and nothing else. A method written as
// `return mask & supported;` answers 2 for the orientation whose bit is 2 and
// its callers on a device took that for YES. On this side BOOL is bool, which
// holds 0 or 1 and nothing else, and the compiler builds on it: `!accepts` is
// one exclusive-or of the low bit, so a 2 reads as "refused" in one
// expression and as "accepted" in the next.
//
// So where this side knows the value is a BOOL it is made 0 or 1:
//   * a trampoline whose registered return is `B`. A guest's own encoding
//     spells BOOL `c`; `B` is there because a class above the guest's or a
//     protocol declares the method and this side's callers will read it as
//     the declaration says (see hostAgreedEncoding), or because the guest
//     wrote a C99 bool, which has the same two values. guestBoolAsThisSides
//     is what the trampoline's return writes.
//   * a call this side makes by hand to ask a BOOL of a method that may be a
//     guest's under an encoding nothing here declares, and so registered as
//     the guest's `c`: read as GuestBOOL, a byte, and compared with zero.
// A return registered `c` or `C` is handed on as the byte it is. Nothing on
// this side said it was a BOOL, and it may be a char: -charValue of a guest's
// number answers 2 as 2.
//
// IOS32_GUEST_BOOL=0 has the trampoline hand a `B` on as the guest's word,
// as it did. See m32run --boolreturn.
uint64_t guestBoolAsThisSides(uint64_t raw);
typedef unsigned char GuestBOOL;

// Whether a frame a guest gives its window's content view is the upright
// screen, in a holder that is the long side across: the frame's size is the
// holder's size the other way round, to half a point.
//
// A guest from before iOS 8 that the launcher handed the landscape screen is
// still told the upright rectangle by -[UIScreen bounds], as iOS told it (see
// screenBoundsOverride), and its root view's -setFrame: with that rectangle
// was no change on a device: the window there was upright, the view lay in it
// under UIKit's quarter turn, and the upright rectangle was the box that
// turned view already filled. Its bounds stayed the long side across. Here
// the window is that shape itself and nothing is turned, so the same frame
// stands the view upright in it. True only for the exact transpose in a
// landscape holder: a frame of the holder's own size, a holder that is
// upright or square, a size of the guest's own and the application frame
// less its status bar are the guest's to set. See the -setFrame: arm in
// msgSendBody and m32run --upright-frame.
bool isTheUprightScreenOfALandscapeHolder(double frame_w, double frame_h,
                                          double holder_w, double holder_h);

// The frame a device answered for a root view UIKit had turned, where that
// view lies level in a landscape window here: its upright box, {0, 0, the
// holder's height, the holder's width}, written to `out` as the guest's four
// floats. The read twin of the question above.
//
// Before iOS 8 a window never turned. It stayed the upright screen, and UIKit
// gave the root controller's view the long side across for its bounds and a
// quarter rotation about its middle; -frame of a view under a transform is
// its bounding box in its holder, so the view read {0, 0, 320, 480} while its
// bounds read {0, 0, 480, 320}. A guest handed the landscape screen has a
// window that is the long side across itself and a root view level in it, so
// frame and bounds are one rectangle, and a guest that makes a landscape
// buffer by swapping the sides of the frame it reads makes an upright one.
//
// `bounds_*` are the view's bounds, `holder_*` its holder's, and `off_*` how
// far the view's centre is from the holder's middle. True only for a view
// that has its landscape holder's size and its middle, to half a point: a
// view shorter than its holder by a status bar, one moved, and anything in a
// holder that is upright or square is where the guest put it and reads as
// UIKit reads it. Which view is the caller's to say -- a controller's own, the
// content of its window, with no transform; see the -frame arm in
// msgSendBody.
//
// IOS32_UPRIGHT_ROOT_FRAME=0 answers false for every view, as before. See
// m32run --content-frame.
bool theUprightBoxOfALevelContentView(double bounds_w, double bounds_h,
                                      double holder_w, double holder_h,
                                      double off_x, double off_y, float out[4]);

// Whether the holder UIKit hangs a root controller's view in is its window's
// size, to half a point, whichever way up each of them is.
//
// The two turn at different moments. As the host's turn to landscape begins,
// the holder and the view in it are laid level, {480, 320}; the window's own
// bounds follow when the turn lands, and until then read {320, 480}. A guest's
// thread that builds its screen asks its view's -frame in between or after, by
// nothing but which of them was quicker, and must be told the same.
//
// See the -frame arm in msgSendBody, and m32run --content-holder.
bool aHolderIsItsWindowsSize(double holder_w, double holder_h, double window_w,
                             double window_h);

// Whether -gestureRecognizers, sent by the guest to a view of this class, is
// answered with the recognizers the guest itself added and no others. The
// class is given as its names from the receiver's own up to the root.
//
// True for a control: a class with UIControl above it or as itself. A new
// UIButton of iOS 3.2 to 6 answered nil -- a control had no recognizers but
// the app's -- and today's UIKit puts its own on one, a single tap among
// them. A guest that looks for "the single-tap recognizer this view already
// has" before making one found UIKit's and added its target to that, which
// never fires for it.
//
// False for everything else, and for a text field although it is a control.
// A scroll view's pan and pinch were listed from 3.2 on and guests of the day
// walk them; a text view's and a web view's were walked to turn the loupe
// off; a text field takes its text interaction's the same way; and a plain
// view answers nil today as it did. IOS32_GUEST_RECOGNIZERS=0 answers no for
// every class. See the -gestureRecognizers arm in msgSendBody and m32run
// --guest-recognizers.
bool answersOnlyTheGuestsRecognizers(const char* const* class_names, size_t count);

// Whether a controller's supported orientations, as a
// UIInterfaceOrientationMask, leave out the interface orientation its scene
// is in, a UIInterfaceOrientation: a presentation that would need the scene
// turned. The launcher turns its scene once, for the whole guest, and never
// for one screen of it, so that controller has no way up but the one things
// are in -- and that is the case UIKit raises for where the orientation is
// also outside what the application allows and the controller answers YES to
// -shouldAutorotate. A controller that supports nothing leaves every
// orientation out, and an orientation that is none of the four is in no
// mask. See Ios32StandsAsItIs and m32run --no-way-up.
bool presentationHasNoWayUp(unsigned long supported, long orientation);

// The orientation a controller is turned from, which is what UIKit of the
// guest's day handed -didRotateFromInterfaceOrientation: -- and
// -application:didChangeStatusBarOrientation: the same, for the status bar.
//
// The argument is where the interface was before the turn, not where it is
// now: a controller that keeps the new orientation in
// -willRotateToInterfaceOrientation:duration: compares the two in its
// -didRotate, and an engine's controller can make its GL surface again only
// where one is a landscape and the other is not. Handed the new orientation
// for both, it reads a turn from landscape to landscape, keeps the upright
// surface it made at launch and draws its landscape picture across it.
//
// A controller of the era began life portrait and the status bar did too, so
// one never turned before is turned from UIInterfaceOrientationPortrait (1).
// `turned_before` says the bridge has turned this one already and `previous`
// to what; a previous that is none of the four reads as never turned. `now`
// is the orientation it is being turned to, and is the answer only under
// IOS32_TURNED_FROM=0, which hands the new orientation as before. See
// tellControllerWhichWayUp, tellDelegateWhichWayUp and m32run --turned-from.
long orientationTurnedFrom(bool turned_before, long previous, long now);

// Whether one of the three calls of a turn -- 'w' for
// -willRotateToInterfaceOrientation:duration:, 'a' for
// -willAnimateRotationToInterfaceOrientation:duration:, 'd' for
// -didRotateFromInterfaceOrientation: -- is kept from a controller that was
// turned as its view went into its window, because it is of the same turn again.
// UIKit of the day turned it there and told it once; here the host's own window
// follows some frames later, and today's UIKit tells the controller of that.
//
// `turned_to` is where the controller was turned as its view went in, below nought
// while such a second turn is under way and 0 once it has been told of another,
// after which every turn is its to hear. `to` is the first argument of the first
// two, and is not looked at for 'd'. IOS32_TURN_TOLD_TWICE=1 keeps nothing. See
// docs/uikit.md and m32run --turn-echo.
bool isATurnToldAlready(long* turned_to, char call, long to);

// Which of a turn's calls `selector` is: the three above, or 'f', 'b', 's' for the
// two halves of iOS 3 and what came between them, or 'z' and 't' for the size and the
// traits iOS 8 tells of. 0 for any other, and for none.
char callOfATurn(const char* selector);

// Who tells the guest's controllers of a turn, once a running guest is turned with
// the device: the launcher, in the order the guest's UIKit had (stepsOfATurn), and
// nobody besides. Today's UIKit turns the guest's windows with the scene and tells
// their controllers too, before the launcher has heard of the turn, and each heard
// of it twice.
//
// UIKit's calls are kept from it from follow() on, but for the end of a turn that
// UIKit began before. While the launcher tells, whatever reaches a controller is the
// launcher's, or what a container of UIKit's hands on to its children as it is told,
// and each call reaches it once. A call UIKit makes inside the guest's own send of one
// is the guest's. IOS32_TURN_TOLD_TWICE=1 keeps nothing. Main thread only. See
// docs/uikit.md, "A device turned after the launch", and m32run --turn-teller.
class TurnTeller {
public:
    void follow() { followed_ = true; }
    // The launcher has heard of a turn since.
    void heard() { heard_ = true; }
    bool keeps(const void* controller, char call, bool guests_own);
    // Whether UIKit's own 'z' and 't' for a change of the window's size are kept from the
    // guest's controllers, as they are: they are of the window on the host's screen. The
    // launcher tells an app linked against iOS 8 or later both (turn_coordinator.h), and
    // an older one, which was built without them, neither.
    static bool keepsSizes();
    void forget(const void* controller) { begun_.erase(controller); }
    // Whether the launcher's last telling reached `controller`, itself or through a
    // container of UIKit's.
    bool reached(const void* controller) const {
        const auto it = told_.lower_bound({controller, '\0'});
        return it != told_.end() && it->first == controller;
    }

    struct Telling {
        explicit Telling(TurnTeller& t) : teller(t) {
            if (!teller.telling_++) teller.told_.clear();
        }
        ~Telling() { --teller.telling_; }
        Telling(const Telling&) = delete;
        TurnTeller& teller;
    };

private:
    bool followed_ = false, heard_ = false;
    int telling_ = 0;
    std::set<std::pair<const void*, char>> told_;
    // Told by UIKit that a turn begins, before follow().
    std::unordered_set<const void*> begun_;
};

// ---- A running guest turned with the device ----
//
// A phone of the guest's day turned an app after its launch whenever it was
// turned and the app had said it would turn: UIKit asked the top controller,
// and where it said yes, the status bar turned, the controllers were told
// and the root's view was turned with it. The launcher held every guest to
// the orientation it started in. It now lets the host follow the device
// among the orientations the guest's rule allows, and tells the guest what
// its UIKit told it; docs/uikit.md ("A device turned after the launch") has
// the whole of it.
//
// IOS32_ROTATE_AFTER_LAUNCH=0 turns nothing after the launch, starts every
// app in the orientation its plist starts it in, and holds the host to it,
// as before. Read once; every function below answers as the switch says.
bool rotatesAfterLaunch();

// What decides which orientations a running guest is turned to: what its
// plist and its controllers answer, by the SDK it was built against, and how
// the launcher presents it. Orientation masks are UIInterfaceOrientationMask's
// bits, 1 << the UIInterfaceOrientation: Portrait 1 << 1, PortraitUpsideDown
// 1 << 2, LandscapeRight 1 << 3, LandscapeLeft 1 << 4.
struct TurnRule {
    // The SDK the guest was linked against; 0 where its bundle names none,
    // which is older than the key.
    double sdk = 0;
    // UISupportedInterfaceOrientations, the key for the device it is told it
    // is, as a mask; 0 where it names none.
    unsigned plist = 0;
    // The orientation the guest is told it is in now, 1 to 4.
    int told = 1;
    // Whether the launcher turns its window, which is a guest that turns its
    // own world in the upright screen it is told (Ios32Runtime.guestTurnsItself).
    bool turned_by_launcher = false;
    // ...and whether that guest listens to the device: it has begun the
    // device's orientation notifications or observes them, its root answers
    // the question of before iOS 6 with a method of its own, or its plist
    // names both landscapes. Said in the log and decides nothing: such a
    // guest is told no turn whether it listens or not (see
    // orientationsTheGuestTurnsTo).
    bool listens = false;
    // Whether there is a controller UIKit would have asked: the root of the
    // guest's window and what it presents, and from iOS 6 a root the guest set
    // itself, not one the launcher adopted.
    bool has_controller = false;
    // Before iOS 6: the orientations the top controller's
    // -shouldAutorotateToInterfaceOrientation: accepts, as the UIKit of the
    // day answered for a controller with no method of the guest's -- portrait
    // alone for UIViewController's own, the top or selected child's answer
    // for UIKit's navigation and tab bar controllers.
    unsigned accepts = 0;
    // From iOS 6: the top controller's -supportedInterfaceOrientations (the
    // idiom's default where the guest has no answer of its own: all but
    // upside down on a phone, all four on an iPad), its -shouldAutorotate,
    // and the application delegate's
    // -application:supportedInterfaceOrientationsForWindow:, 0 where it has
    // none, which then stands for the plist.
    unsigned supported = 0;
    bool autorotates = true;
    unsigned for_window = 0;
    // Whether the host presents upside down: an iPad. A phone without a home
    // button never turns to PortraitUpsideDown.
    bool pad = false;
};

// The orientations, as a mask, the guest is turned to with the device: the
// one it is told now, and the others its rule allows.
//  - A guest whose window the launcher turns turned its own world, and UIKit
//    turned nothing for it: it is turned to nothing, and told nothing. The
//    host still follows the device between the two landscapes for it, and the
//    scene's half turn keeps its picture upright, its window's own turn being
//    for the landscape it draws (GuestTransition.quarterTurn). Told the device
//    had turned, such a guest turns its world as it decides, and nothing here
//    can see which it did -- one that reads -[UIDevice orientation] every
//    frame turns to match without a word, and came up upside down in the
//    window turned for the landscape it had -- so it is told nothing, and the
//    accelerometer it is handed is turned to the landscape it draws for (see
//    accelerationIsTurnedHalfRound).
//  - Before iOS 6 (an SDK below 6, or none), the top controller's
//    -shouldAutorotateToInterfaceOrientation: was the whole of it; the plist
//    did not keep a running app from turning.
//  - From iOS 6, what the plist allows -- or the delegate's
//    -application:supportedInterfaceOrientationsForWindow: where it has one --
//    taken with the top controller's -supportedInterfaceOrientations, and
//    nothing where -shouldAutorotate says no. A plist that names nothing
//    leaves it to the controller.
//  - No controller to ask, nothing.
//  - Upside down only where the host presents it.
// The one it is told is always in it, and under IOS32_ROTATE_AFTER_LAUNCH=0
// nothing else is. See m32run --turn-rule.
unsigned orientationsTheGuestTurnsTo(const TurnRule& rule);

// What a turn of the device delivers to a guest, one step at a time, in the
// order UIKit of the guest's day delivered it. The device turned first and
// UIKit heard it before the app did: it asked the top controller, and where
// that said yes it began the turn -- the controllers'
// -willRotateToInterfaceOrientation:duration:, the status bar turned between its
// will-change and its did-change, the root view turned inside an animation that
// began with -willAnimateRotationToInterfaceOrientation:duration: -- and the
// app's own observers of the device's notification heard it after UIKit's, as
// the animation ran; -didRotateFromInterfaceOrientation: came when it ended.
// An iPhone 5 of iOS 9 says so to apps linked against 4.3, 7.0, 8.0 and 9.0 (the
// probe's fw_turn_order).
enum class TurnStep : int {
    // -[UIDevice orientation] answers the device's new orientation.
    kDevice = 0,
    // The top controller is asked: -shouldAutorotateToInterfaceOrientation:
    // before iOS 6, -shouldAutorotate since. A no ends a turn UIKit would
    // have made; a guest that turns its own world is asked for what it does
    // in the question (cocos2d's director turns itself there), and nothing
    // waits on its answer.
    kQuestion,
    // -willRotateToInterfaceOrientation:duration:.
    kWillRotate,
    // The delegate's -application:willChangeStatusBarOrientation:duration: and
    // UIApplicationWillChangeStatusBarOrientationNotification; then, of a bar that
    // is up, -application:willChangeStatusBarFrame: and its notification.
    kWillChangeBar,
    // -statusBarOrientation answers the new orientation from here.
    kBar,
    // The guest's screen and windows take the new shape, portrait or
    // landscape. Only where the turn changes it, and after the next step for an
    // app linked before iOS 8.
    kShape,
    // The delegate's -application:didChangeStatusBarOrientation: and
    // UIApplicationDidChangeStatusBarOrientationNotification, with the orientation
    // it was in; then the frame it had, as above.
    kDidChangeBar,
    // -willAnimateRotationToInterfaceOrientation:duration:, or before iOS 8,
    // for a controller with only those, the two halves of iOS 3:
    // -willAnimateFirstHalfOfRotationToInterfaceOrientation:duration:,
    // -didAnimateFirstHalfOfRotationToInterfaceOrientation: and
    // -willAnimateSecondHalfOfRotationFromInterfaceOrientation:duration:.
    kWillAnimate,
    // UIDeviceOrientationDidChangeNotification, to the guest's observers.
    kDeviceNotification,
    // -didRotateFromInterfaceOrientation: with the orientation it was in.
    kDidRotate,
};

// The steps a turn of the device from `from` to `to` delivers, in order.
// `allowed` is whether `to` is among orientationsTheGuestTurnsTo's answer, `sdk`
// what the guest is linked against.
// The whole turn where it is allowed, with kShape where portrait and
// landscape change places; nothing at all where it is not, to a guest whose
// window the launcher turns, where `to` is where it is already, or under
// IOS32_ROTATE_AFTER_LAUNCH=0. See m32run --turn-steps.
std::vector<TurnStep> stepsOfATurn(bool allowed, bool turned_by_launcher, int from, int to, double sdk);

// The orientation an app is turned to at once after its launch, where it is
// started upright with the device held otherwise -- 0 for none. `plist` is
// its supported orientations as a mask, `all_four` whether that array is the
// template's four, `first` the orientation it starts in -- its
// UIInterfaceOrientation, or the array's entry a device launched it in --
// `held` the orientation the launcher's scene was in before the launch (0
// for none), `as_pad` whether the app runs as an iPad app and `host_pad`
// whether the host presents upside down.
//
// An app that starts upright and names a landscape as well, launched on a
// phone of its day held sideways, launched upright and was turned by UIKit
// at once: its views were made at the upright size and grown to the
// landscape one by the turn, which is what a view that sizes itself only as
// it is made, and leaves the rest to its autoresizing, counts on. Started
// on the landscape screen it was made at the landscape size with half its
// views still sized for the upright one. So it starts upright, as it did,
// and is turned to the way the device is held -- where its plist names it --
// as soon as it has launched, by a turn like any other (its rule decides).
// The template's array of all four says nothing on a phone and is read on an
// iPad, which required it; an iPad held upside down turns it there, a phone
// never. None for an app its plist starts sideways, for one held upright,
// and under IOS32_ROTATE_AFTER_LAUNCH=0. See m32run --launch-turn.
int turnAtTheLaunchFor(unsigned plist, bool all_four, int first, int held, bool as_pad,
                       bool host_pad);

// Whether the accelerometer a guest is handed is to be turned half round:
// where the guest is told one landscape (`told`) and the device is held in
// the other (`scene`, the host's scene following it), or upright and upside
// down. A guest that turns its own world is not told a turn between the
// landscapes (see orientationsTheGuestTurnsTo), so it draws for the one it
// has and steers by the device as held that way; the device held the other
// way reads its tilt half round, x and y the other way, and a marble would
// roll uphill. Turned, x and y are the other way round and z is as it is. A
// quarter apart is no such turn, and is left as it is. Never under
// IOS32_ROTATE_AFTER_LAUNCH=0. See m32run --accel-half-turn and
// Ios32TurnedAcceleration.
bool accelerationIsTurnedHalfRound(int told, int scene);

// What the guest is told after a turn of the device, kept apart from its own
// word (noteGuestOrientation) and from its plist: the later of a turn and
// its word is the answer to -statusBarOrientation. The first is a turn UIKit
// made, which turned the status bar; the second a turn of the device alone,
// told to a guest that turns its own world, which turns -[UIDevice
// orientation] and leaves the bar to the guest. Both are a session's and are
// forgotten with what the last guest said. m32run --turn-steps and
// --told-after-turns make them.
void noteTheGuestWasTurnedTo(int orientation);
void noteTheDeviceWasTurnedTo(int orientation);
// The orientation -[UIDevice orientation] is answered from, as a
// UIInterfaceOrientation: the device's own after a turn told to the guest,
// and otherwise the one the guest is told it is in. The second asks it for a
// scene in `scene`, as interfaceOrientationTold does.
int deviceOrientationTold();
int deviceOrientationToldFor(int scene);
// The guest set its device's orientation itself, to a UIDeviceOrientation. The numbers of
// the four ways to hold it are a UIInterfaceOrientation's: the two landscapes' names are
// crossed, and so are their values. The second is the device's as -[UIDevice orientation]
// answers it, 0 to 6.
void noteTheDeviceWasSetTo(int device);
int deviceToldAsItIs();
// Called on the main thread as the guest sets its device's orientation by the property's
// key, with what it is set to, and with -1 as it asks for its controllers to be turned to
// where the device is. False leaves either to UIKit. See docs/uikit.md, "A device the app
// turns itself".
void setGuestDeviceSetHook(bool (*hook)(int device));
// What an app sends -- `sent`, with `to` -- to turn itself by the device's own setter, which
// UIKit never published: the device's key is set instead, which did the same. True where
// that is what it was. `receiver` is an object of this side's.
bool setsTheDevice(void* receiver, const char* sent, long to);

// What a guest's navigation controller has at the top of its additionalSafeAreaInsets
// for its page to begin where its bar ends, and 0 for any other controller. See
// insetForABar in run_loop_chrome.mm.
double insetKeptForABar(const void* controller);
// Stands the toolbar of a guest's navigation controller at the foot of its view, where the
// system has it in no view, and tells its page of it. Nothing for any other controller. Main
// thread only. See foot_bars.mm.
void settleTheFootOfAPage(const void* controller);
// Gives the running guest's screen the shape of `orientation`, its sides
// swapped where they are the other shape, for a turn the guest was told
// (kShape): the screen then follows the orientation, as a landscape app's
// that UIKit turned did, and answers -[UIScreen bounds] upright where
// `bounds_upright` says -- a binary from before iOS 8. True where the sides
// were swapped.
bool giveTheGuestTheScreenOf(int orientation, bool bounds_upright);

// Whether a controller is sent the era's rotation callbacks, asked of one
// whose view may carry a quarter turn the guest put there itself.
//
// A window of iPhone OS 3 to 5 turned one controller: its root, or with no
// root the controller of the first controller-backed view put into it, and
// through that one what it presented and the children it held. A second
// controller whose view was added straight to the window was never asked,
// never turned and never told -- which is why a library that shows its panel
// that way turns the panel's view itself, a quarter for the status bar's
// orientation. Its -willRotateToInterfaceOrientation:duration: was written
// for the day it is the controller the window turns: it frames a level view
// to the landscape screen. Sent here to the view its own turn is on, that
// frame transposes the bounds and moves the centre, and the panel comes out
// shifted and cut with its buttons' touch areas off their pictures.
//
// So no for exactly that controller: its view, or a plain one it lies in,
// carries a quarter turn of the guest's own -- `a` to `d` the transform's, of
// either sign, and not the turn the bridge made and `marked` -- or did until it
// was `undone` as the view went into a window that lies across; it is in its
// window (`in_the_window`) and in no other controller's view; and it is none of
// the controllers that window turned:
// not its root (`root`), not the first controller-backed view's (`first`),
// not presented by another (`presented`) and not a container's child
// (`child`). Yes for every other, as before: the bridge tells each
// controller that accepts the orientation, a level second view in a window
// among them, and a root or first controller that turned its own view is
// one UIKit's turn was owed to and set outright (see
// isARootTurnUIKitSetOutright). See tellControllerWhichWayUp and m32run
// --own-turn.
bool aSelfTurnedViewIsToldTheTurn(double a, double b, double c, double d, bool marked, bool undone,
                                  bool in_the_window, bool root, bool first, bool presented,
                                  bool child);

// The landscape an app ran in whose root controller refuses the one landscape
// its plist names, as a UIInterfaceOrientation, or nought where it ran in
// none.
//
// Before iOS 6 the root controller's
// -shouldAutorotateToInterfaceOrientation: was the whole of what UIKit asked
// before it turned an app. A controller that refuses the plist's landscape
// was left upright at launch; and one that accepts the other landscape and
// neither portrait was turned to that one as soon as the device was held
// that way, which is the only way it ever was the right way up -- so that is
// how a person held it. One SDK's controller reads the plist's
// UIInterfaceOrientation and accepts the orientation of the same number as
// the *device* orientation of that name, which is the opposite landscape:
// LandscapeLeft in the plist, and yes to 3 alone.
//
// `named` is the landscape the plist names and the controller refused (3 or
// 4), `accepts_other` its answer for the other landscape and `accepts_upright`
// whether it accepts either portrait. The other landscape where it accepts
// that and no portrait. Nought where it refuses both landscapes, or accepts
// a portrait as well -- an app that started upright and may have been left
// so, which turns its own world as before -- and where `named` is no
// landscape. IOS32_OTHER_LANDSCAPE=0 answers nought for every controller.
// See +reconsiderGuestRotationWithTurnedFurniture: and m32run
// --other-landscape.
long landscapeARefusingControllerIsHeldIn(long named, bool accepts_other,
                                          bool accepts_upright);

// Whether a guest has laid everything in a controller's view on its side by
// hand, which is an app that draws its landscape in the upright view and
// means the view to stay so, whatever its controller says to a landscape.
//
// `turns` is the a, b, c and d of each subview's transform and the width and
// height it has without it, hidden ones among them; `across` is the view's
// width while it is upright, its shorter side now; `orientation` is the one the
// guest is told. True where there is one at least, every one is a quarter turn,
// the one that brings an upright view's content round for that orientation
// -- clockwise for LandscapeRight, 3, anticlockwise for LandscapeLeft, 4, and
// either, all the same way, for any other -- and none lies across the view,
// wider than it is and no taller than a landscape one: a launch picture,
// upright as every one was drawn, that a game lays over its GL view for the
// turn it expects of UIKit.
// The turn the other way is of a view whose pictures were drawn on their side,
// put right in the view UIKit turned: a picture book's pages are such.
// An app of SDK 2.0 names LandscapeRight in its plist, has a
// controller that accepts it, turns each text field of the controller's GL
// view a quarter as it loads and draws a 320x480 world on its side: UIKit of
// its day left a launching app's view alone (the guide of iPhone OS 2.2 has
// an app for 2.1 and earlier turn its own), and the turn came later. Given
// it, by iOS 9 as measured or by this side, the picture and the fields are
// both on their side. In a view UIKit turned they would be so on every
// device, and no app that relied on the turn has them. See
// guestViewRefusingTheTurn and m32run --laid-on-their-side.
// IOS32_LAID_BY_HAND=0 answers false.
bool subviewsAreLaidOnTheirSide(const double (*turns)[6], size_t count, double across,
                                int orientation);
// The same of `view`, a UIView, standing upright itself. False on macOS.
// `presented` is for the view of a presented controller, which today's UIKit has
// laid out the long side across with everything in it: what was as high as the
// upright view is as wide as this one by now, and says nothing.
bool aViewIsLaidOutOnItsSide(void* view, bool presented = false);

// Runs `resize`, which makes `view`, a UIView, `width` by `height`, and leaves
// as it is what the guest has given that shape inside it, where that is the
// upright view being laid the long side across.
//
// UIKit turned a controller's view as it went into its window, before the
// launch was over; here the view can be given its landscape shape a settle
// later, and what the guest has put into it in the meantime has that shape
// already, by the numbers it was made with -- 480x320 written out -- or by
// those of the landscape window it is handed. Flexible in width and height,
// such a view was resized with the one it is in, as much again: a game's
// 1024x768 GL view was 1280x512 and its picture cut off both ways, and the
// 480x320 view another takes its touches with was 640x160.
//
// Only a view straight in `view`, with no turn of its own, and only by its
// mask, which it is given back: it follows its superview from there on.
void resizeKeepingWhatFits(void* view, double width, double height,
                           const std::function<void()>& resize);

// The shape a presented controller's view is given on a landscape screen
// where the controller supports no landscape: the guest's upright screen, a
// quarter turn, in the middle of what holds it.
//
// UIKit of the guest's day turned the interface to portrait for such a
// controller -- before iOS 6 one whose
// -shouldAutorotateToInterfaceOrientation: refused the landscape, from iOS 6
// one whose -supportedInterfaceOrientations left the landscapes out -- and
// its view was the whole upright screen, 320x480 on a phone, every control
// in it on the glass. The launcher's scene is turned once for the whole
// guest and never for one screen of it (see Ios32StandsAsItIs), so today's
// UIKit lays the view out the long side across with the window: a nib of
// 320x480 keeps its top 320 points, and the buttons along its bottom are
// below the screen where no press reaches them. Turning the view inside the
// window shows what the device showed, as the person saw it who did not turn
// the device: on its side, whole.
//
// `turned` only when all of it holds: the guest's interface is in a
// landscape (`orientation` 3 or 4); the controller supports neither
// landscape (`refuses_landscape`); the view's transform (`a` to `ty`) is the
// identity -- a view the guest turned or moved itself is the guest's
// arrangement and is kept; what holds it is the long side across, by more
// than half a point; and the view has the holder's size, which is the size
// the presentation gave it, or that size transposed already, to half a
// point. Then `width` by `height` is the holder's size transposed and
// `quarter` the turn in quarter turns as CGAffineTransformMakeRotation
// spells them: -1 for UIInterfaceOrientationLandscapeRight (3), the opposite
// of the turn UIKit gave a landscape view in an upright window, and +1 for
// LandscapeLeft (4). Anything else is kept as it is. IOS32_PORTRAIT_MODAL=0
// keeps every view. See standAPortraitModalUpright and m32run
// --portrait-modal.
struct UprightModal {
    double width;
    double height;
    int quarter;
    bool turned;
};
UprightModal aPortraitModalOnALandscapeScreen(long orientation, bool refuses_landscape,
                                              double a, double b, double c, double d,
                                              double tx, double ty,
                                              double view_w, double view_h,
                                              double holder_w, double holder_h);

// The landscape a root controller holds its app to, as a
// UIInterfaceOrientationMask, or nought where it holds it to none.
//
// From iOS 6 the orientations an app ran in were its plist's array and its
// root controller's -supportedInterfaceOrientations taken together: UIKit
// launched it in one both allowed and turned the root view for it. An array
// that lists portrait beside landscape leaves the choice to the root, and a
// root that answers the landscapes alone made a landscape app of it -- a
// game template of 2012 ships exactly that pair, the array as the editor
// ticked it and the controller written by hand.
//
// `plist` is what the array names and `root` what the controller answered.
// The answer is what they have in common when the array names a portrait and
// a landscape and not all four -- all four is the template's array and no
// statement, see guestOrientationArraySaysNothing -- and what they have in
// common is landscape and nothing else. A plist that names one way up
// only has said it already; a root that allows a portrait the plist names
// too, or nothing the plist names, holds the app to nothing. See
// +reconsiderGuestRotation and m32run --root-holds.
unsigned long landscapeARootHoldsItsAppTo(unsigned long plist, unsigned long root);

// Whether a guest whose landscape is a guess, and whose root controller has
// said yes to the landscape it is in, turns its own picture all the same
// and keeps the upright view it started with.
//
// Before iOS 6 a plist that lists Portrait and names no landscape to launch
// in started an app upright, its root view upright with it, and UIKit
// turned that view only when the device was turned and the controller's
// -shouldAutorotateToInterfaceOrientation: said yes. An app that sets the
// bar to a landscape itself is announcing a turn it makes inside the view
// it has. Its controller's yes to that landscape then reads two ways: a
// controller that accepts whichever way the device is held is one UIKit
// turned, and the app draws for the turned view; one that accepts Portrait
// and, of the two landscapes, only the one the bar was put in is answering
// about the bar, and its view stayed as it started.
//
// So: `linked_before_6`, whose UIKit asked this at all; `starts_upright`,
// the plist lists Portrait and names no landscape to launch in;
// `said_landscape`, the guest set the bar to a landscape itself (see
// guestSaidLandscape); `accepts_portrait`; and not `accepts_other_landscape`,
// the landscape the bar is not in. All five, or the yes stands as it did.
// IOS32_OWN_TURN=0 answers no for every guest. See
// +reconsiderGuestRotationWithTurnedFurniture:, keepTheUprightViewOf and
// m32run --own-picture.
bool aGuessedLandscapeIsTheGuestsOwnTurn(bool linked_before_6, bool starts_upright,
                                         bool said_landscape, bool accepts_portrait,
                                         bool accepts_other_landscape);

// The controller whose view is left upright because its guest turns its own
// picture in it (see aGuessedLandscapeIsTheGuestsOwnTurn), told by the
// launcher's settle, and whether `controller` is that one. The bridge turns
// the view of a controller that accepts the landscape the guest is in, in an
// upright window, as UIKit did when the device was held that way, and tells
// the controller of the turn (tellControllerWhichWayUp); for this one it
// does neither. Kept as an address and never followed; forgotten with the
// launch (setScreenOverride).
void keepTheUprightViewOf(const void* controller);
bool keepsItsUprightView(const void* controller);

// Whether the quarter turn a presenter's view had is put back on it once
// what was presented over it is gone.
//
// A guest that turns its own view -- a quarter rotation, and bounds the
// long side across -- in an upright window keeps that turn for as long as
// the view is its own. A full-screen presentation takes the view out of the
// window and the dismissal puts it back, and today's UIKit puts it back
// level, at the shape of what holds it: the transform is the identity and
// the bounds are the upright ones. A Unity 3 guest turns its GL view so while
// a film is presented over its controller; after the film the
// 960x640 drawable was squeezed into an upright 320x480 view, and the
// picture lay on its side for the rest of the run.
//
// `kept_*` is the view as it was last seen before the presentation went --
// as the presentation was recorded, and again after each -setTransform:,
// -setBounds:, -setFrame: or -setCenter: the guest itself sent the view
// since -- and `now_*` the view as the page goes and once the dismissal is
// over. Put back only where the loss is that one: what was kept is a quarter
// turn, what is there now is level, and the bounds now are the kept ones
// transposed, to half a point. The kept turn itself with the bounds transposed
// is the same: put back while the page was going, the view is given the size of
// what holds it once more as UIKit ends. A view that is level with the bounds
// it had was unturned by this side's own settle (GuestChrome.undoEraTurns),
// which leaves the bounds, and is not this; nor is one of another size. `guest_set_it_since`
// says the guest has set the view's shape and that has not been read back
// yet, and then the view is the guest's to leave as it likes. A square view
// is left too: nothing tells its two shapes apart.
// IOS32_KEEP_PRESENTER_TURN=0 puts nothing back. See
// Ios32PutBackPresentersTurn and m32run --presenter-turn.
bool aPresentersTurnIsPutBack(double kept_a, double kept_b, double kept_c, double kept_d,
                              double kept_w, double kept_h,
                              double now_a, double now_b, double now_c, double now_d,
                              double now_w, double now_h, bool guest_set_it_since);

// Whose the turn of a controller's view is, for a controller below a guest
// window whose interface is in a landscape: UIKit's, nobody's, or whatever
// the controller answers the era's question.
//
// "A controller owns the view" was read as "UIKit turned the view" for a
// window's root and for every controller of a guest linked from iOS 6. Which
// root, though: a window the guest gave none is given one by the launcher
// (GuestChrome.adoptGuestRoots), because today's UIKit wants one, and the
// device's window had none. From iOS 6 UIKit turned a window's root view
// controller and what that presented, and nothing else: a controller whose
// view was put into the window with -addSubview: was not turned at all,
// whatever it answered. Before iOS 6 a window with no root turned the
// controller of the first controller-backed view put into it where that
// controller accepted the orientation, which is
// -shouldAutorotateToInterfaceOrientation:, and one without the method
// accepted portrait alone. An iPad guest linked against iOS 6 can add its
// controller's view to the window, set no root, and give its controller no
// rotation method of either year: on every device its GL view stays 768x1024
// and the guest turns its world into it. Read as a view UIKit had turned, it
// is laid 1024x768 with nothing noted, and the picture lands on its side in
// three quarters of the window with every touch a quarter turn from its
// button.
//
// From iOS 8 there is nothing to ask. A window is the shape of the screen it
// is on, the landscape's own, and what is in it was laid out for that
// whoever owns it: kUIKits for every controller of a guest not
// `linked_before_8`, as before. The rest is for iOS 6 and 7, and for the
// years before them.
//
// kUIKits for the root the guest itself set (`root` and not `adopted`), as
// before. For every other controller: from iOS 6 (`linked_before_6` false),
// kUIKits for one another controller presented (`presented`) and kNobodys
// for the rest, the root the launcher adopted among them; before iOS 6,
// kTheErasQuestion -- the controller is asked, as every controller that was
// not the root was before, and the adopted root is asked with them.
//
// And the root the guest set is asked too, on iOS 6 and 7:
// kTheLaterQuestion. UIKit of those years turned the root's view through its
// autorotation, and
// asked the root -shouldAutorotate before it did; a root that answered no
// was left as it stood. A guest linked against iOS 6.1 can show its help
// pages from a root that answers yes, and play from a second root, set
// later, whose -shouldAutorotate answers no from iOS 6 on: its GL view is
// made 320x568, its surface 640x1136 is never made again, and it draws its
// world a quarter round into that -- which is right only in a view UIKit left
// upright. Taken for a root UIKit had turned, the view is the landscape
// window's shape with nothing noted and the picture is squeezed into it. A
// root with no -shouldAutorotate of the guest's own answers yes, as
// UIKit's does.
//
// IOS32_TURN_ADOPTED=0 answers as before: kUIKits for any root and for every
// controller from iOS 6. IOS32_TURN_REFUSED_ROOT=0 answers kUIKits for the
// root the guest set whatever it would say, as before. See
// +controllerTurnsItsView:inWindow: and m32run --uikit-turned.
enum class ViewsTurn { kUIKits, kNobodys, kTheErasQuestion, kTheLaterQuestion };
ViewsTurn whoseTurnAControllersViewIs(bool linked_before_6, bool linked_before_8, bool root,
                                      bool adopted, bool presented);

// The root controller the launcher gave a guest window that had none, kept
// so that it is not taken for one the guest set (see
// whoseTurnAControllersViewIs): noted by GuestChrome.adoptGuestRoots, and
// forgotten when the guest sets that window's root itself and with the
// launch (setScreenOverride). Addresses, compared and never followed; main
// thread only, as UIKit is.
void noteARootTheLauncherAdopted(const void* window, const void* controller);
void forgetARootTheLauncherAdopted(const void* window);
bool isARootTheLauncherAdopted(const void* window, const void* controller);
const std::unordered_map<const void*, const void*>& rootsTheLauncherAdopted();

// Whether the rotation question is put as a guest shows its window, inside
// -makeKeyAndVisible, where UIKit of the day turned a controller's view, and
// not left to the settle after the launch; and as which of the two apps it
// is put for.
//
// kGuess is an app whose window the launcher turns (`turns_itself`) and
// whose landscape is a guess the running app has to confirm
// (`landscape_is_a_guess`). kHeldSideways is one whose plist names no
// orientation (`declares_no_orientation`), linked before iOS 6
// (`linked_before_6`), whose window the launcher is not turning: the app the
// settle holds sideways where its controller refuses portrait and accepts a
// landscape. UIKit made that turn too before the send returned, and laid the
// turned view out, and an engine that reads its size once later in the same
// launch callback read the turned one.
//
// kInItsTurnedWindow is an app whose window the launcher turns and whose
// landscape is no guess, linked before iOS 6: its plist says landscape, it
// has the upright screen, and its window stays upright with a turn of the
// launcher's on it, as the device was held. Nothing is left to decide about
// its screen, and nothing is done as its window is shown. But UIKit turned
// the view of the window's controller where that controller accepted the
// landscape -- the bounds the long side across, a quarter rotation, and the
// three rotation callbacks -- as the view went into the window, and here
// that turn was queued for the next turn of the main queue, which comes
// after the launch callback has returned. An engine that leaves its launch
// turn to the controller's yes, makes its surface from the view right after
// it has added it to the window, and its first scene later in the same
// callback lays that scene out for the 640x960 surface it had and draws it
// afterwards into the 960x640 one, in the left two thirds of the screen. For
// such a guest the bridge's turn of that controller is made as its view goes
// into the window: see setGuestControllerViewInWindowHook. Everything else is
// kWaits, and is decided at the settle as before.
//
// IOS32_TURN_AS_SHOWN=0 answers kWaits where the answer would be
// kHeldSideways or kInItsTurnedWindow, as before; the guess is not its to
// change. See onGuestWindowShown, onGuestControllerViewInItsWindow and m32run
// --shown-turns.
enum class ShownTurn { kWaits, kGuess, kHeldSideways, kInItsTurnedWindow };
ShownTurn aShownWindowIsTurnedNow(bool turns_itself, bool landscape_is_a_guess,
                                  bool declares_no_orientation, bool linked_before_6);

// Whether a controller of such an app is asked, and turned, as its view goes
// into its window: kInItsTurnedWindow above, and a guess whose plist does
// name the landscape it starts in, by the older UIInterfaceOrientation alone.
// UIKit asked that controller there too, so what the launch callback puts
// into the view on the next lines went into a turned one. Not a guess with no
// orientation named, which is aViewIsTurnedUnlessItTakesPortrait's.
// IOS32_TURN_AS_SHOWN=0 answers no for every app. m32run --shown-turns says
// this one after the other.
bool aViewIsTurnedAsItGoesIntoItsWindow(bool turns_itself, bool landscape_is_a_guess,
                                        bool declares_no_orientation, bool linked_before_6);

// And whether one of an app that names no orientation is, where it refuses
// portrait: kHeldSideways above, an array of all four being none.
//
// The bar of such an app begins upright, and UIKit asked the first controller
// for that. On an iPhone 5 one that refused was asked for the two landscapes
// next and turned to the first it took, inside -addSubview: and with the
// device upright, whether the plist named all four or nothing (fw.turned.only3.gl,
// .only4.gl and .gl of a bundle linked with 4.3). Left to the moment the window
// is shown, an engine that makes its GL view on the line after -addSubview:, of
// the size of the view it goes into, made a surface of 768x1024 for a landscape
// of 1024x768; an EAGLView of cocos2d's first years makes its surface again as
// it is laid out and leaves framebuffer 0 bound, and the game drew nothing from
// then on. IOS32_TURN_AS_SHOWN=0 answers no for every app.
bool aViewIsTurnedUnlessItTakesPortrait(bool turns_itself, bool declares_no_orientation,
                                        bool linked_before_6);

// How long a modal change the guest queued behind another waits for the one
// before it to finish before it is made regardless, in milliseconds since it
// began to wait. A transition is done in well under a second; one still under
// way after this is a presentation that ended in an exception part of the way
// up, which never finishes. See drainModalQueue.
constexpr unsigned kModalTurnWaitMs = 4000;
bool modalTurnHasWaitedLongEnough(uint64_t waited_ms);

// Which of a window's views go back above a presentation that waited its
// turn, once it is up.
//
// `before` is what the window held when the guest asked for the presentation,
// `now` what it holds as the presentation completes, bottom to top, and
// `container` the index in `now` of the view the presentation put its
// controller's view in. `furniture[i]` says now[i] is UIKit's own -- a
// transition or dimming view -- and never the guest's. The answer, written to
// `out` as indexes into `now` in their order and returned as a count, is
// every view the guest added since the request, when one of them is under
// the container; nothing when none is, when the container is not among the
// views, or when nothing was added. `out` has room for `n_now`.
//
// A presentation was made at the call on the guest's system, so a view the
// guest put into its window on the next line went in above it. Here one that
// waits for a change under way is made a turn later, above that view. See
// the modal queue in msgSendBody and m32run --later-views.
size_t viewsToBringBackAbove(const uintptr_t* before, size_t n_before, const uintptr_t* now,
                             const bool* furniture, size_t n_now, size_t container,
                             size_t* out);

// Whether a tap on a playing film brought up MediaPlayer's controls, Done
// among them, on a device: for MPMovieControlStyleFullscreen (2) wherever the
// film is; and for the player of iPhone OS 3.1 and earlier, which played in a
// window of its own (`own_window`) with MPMovieControlModeDefault (0), unless
// the guest named the style none (0) where the selector exists. Not for the
// styles none and embedded in a view of the guest's, nor the control modes
// volume-only (1) and hidden (2). See -[Ios32MoviePlayer ios32Tapped:] and
// m32run --film-done.
bool filmTapShowsDone(long control_style, long control_mode, bool own_window);

// Whether a film whose guest asked for fullscreen, with
// -[MPMoviePlayerController setFullscreen:] or -setFullscreen:animated:, is
// taken out of the view the guest put it in and put up over the guest's
// window, upright to the display.
//
// `sdk` is the guest's, as major * 100 + minor, 0 where it names none;
// `asked` that its last word was yes, said with the film's view in a window --
// MediaPlayer did nothing for a film that was in none; `held` that the film's
// view is in a film controller's holder, presented or placed by the guest,
// which lays it out upright already; `own_window` that the film is in a window of its own
// by now -- the one this answer puts up, or the one the player of iPhone OS
// 3.1 and earlier played in.
//
// The property came with the player's view in 3.2: a film was wherever the
// guest put that view until it asked for fullscreen, and then MediaPlayer
// showed it over everything, the way up the interface was. A guest wrote for
// that. So: asked, by a guest of 3.2 or later, of a film not in a holder and
// not in a window of its own. IOS32_FILM_FULLSCREEN=0 answers no to all, as
// before. See -[Ios32MoviePlayer ios32GoFullscreenIfDue] and m32run
// --film-fullscreen.
bool filmTakesTheScreen(int sdk, bool asked, bool held, bool own_window);

// The turn a film in a film's own window is given on the display, in
// degrees, 0 to 359: 0 is upright on the display, which is where every film
// was laid out before this was asked.
//
// `sdk` is the guest's, as major * 100 + minor, 0 where it names none;
// `host_orientation` the UIInterfaceOrientation the host's scene is in; and
// `guest_turn_degrees` the turn the guest gave the film's window (see
// Ios32FilmWindowTurn), 0 where it gave none.
//
// The player of iPhone OS 2 took no orientation from anyone. -play put the
// film full-screen in MediaPlayer's window and drew it for a device held
// landscape with the home button on the right, UIInterfaceOrientationLandscapeRight,
// whatever the status bar said, and a guest played the other way round had
// two ways to have its film the right way up. One is to ship the film twice:
// a guest that sets the bar to LandscapeLeft plays a copy of the film turned
// a half turn in the file, where the same code plays the upright one for the
// other landscape, or a LandscapeLeft version carries both and a later
// LandscapeRight version the upright one alone. The other way is a half turn
// of the film's window after -play, which a guest of 2.2.1 that sets the bar
// to LandscapeLeft can send. Laid out upright on the display, the flipped
// film is upside down on a host turned to LandscapeLeft, which is where such
// a guest's host is.
//
// So for a guest linked before iPhone OS 3.0, on a host in a landscape, the
// film is upright to LandscapeRight -- a half turn from upright where the
// host is in LandscapeLeft -- and then turned as the guest turned its
// window: the half-turned window is two half turns and upright, as before.
// A guest of 3.0 or later, whose player nothing here says the same of, is
// answered 0 there.
//
// On a host that is upright it is LandscapeRight for every guest linked before
// 3.2: a quarter turn. Games played upright ship their films lying on their side,
// guests of 2.0 to 3.1 among them, for that player to show upright; and one that
// draws its landscape across the upright screen has its film the way it draws.
// `named` is the orientation the guest gave the player itself, with the private
// -setOrientation:animated:, or 0; it is heard on an upright host alone.
//
// IOS32_FILM_LANDSCAPE_RIGHT=0 answers 0 to all. See -[Ios32MovieHolderView
// layoutSubviews] and m32run --film-landscape.
int filmTurnInItsWindow(int sdk, int host_orientation, double guest_turn_degrees, int named = 0);

// One type out of an encoding, in the *guest's* widths, and where the next one
// starts. NSGetSizeAndAlignment's answer, which the host's own would get wrong
// in every case that matters: an `@` is four bytes there and eight here, and
// so is a `d` that is really a CGFloat. Answers null for a type it cannot
// read, having written nothing.
const char* guestTypeExtent(const char* enc, uint32_t* size, uint32_t* align);

// Web SQL, which UIWebView had and WebKit has since dropped: window.openDatabase
// is undefined in a WKWebView, so a page of this era that keeps its state in a
// database throws on its first line about it. The web view stand-in installs
// webSqlScript() in every page that lacks the API; the script asks this side
// through a prompt() it recognises, one JSON request at a time, and
// webSqlAnswer() runs it against the host's SQLite. Each database is a file of
// its own under the directory setWebSqlDirectory names, in a folder per origin
// spelled as WebKit spelled it ("file__0"). See m32run --websql-js, which runs
// the script itself against these with JavaScriptCore.
std::string webSqlScript();
std::string webSqlAnswer(const std::string& origin, const std::string& request);
void setWebSqlDirectory(const std::string& dir);

// StoreKit as a guest is answered by it in place of the system: as a device
// with In-App Purchases turned off, a stand-in for each product asked for and
// a payment that fails. See installQuietStoreKit; m32run --storekit runs a
// request and a purchase against it.
void quietStoreKit();
// Has every film that is in a window laid out again, by the turn its window
// and the views between have now: a film is laid out upright on the display,
// and what stands between it and the display may have been turned since. See
// Ios32MovieHolders in the bridge. Only where the bridge has UIKit.
void layFilmsOutAgain();
// Whether that StoreKit says payments are allowed: the launcher's "In-App Purchases"
// switch, off unless a person turns it on. Off is a device with In-App
// Purchases turned off, which most shops of the era hide themselves for. On is
// for the apps that took the answer for granted and stop without it; a
// purchase still fails, as one through a store that cannot be reached.
// IOS32_PAYMENTS=1 or =0 in the environment beats the switch, so that a crawl
// can run either way without touching it.
bool ios32PaymentsAllowed();
void ios32SetPaymentsAllowed(bool on);

// Tokens for native objects that live outside the guest window -- anything
// Foundation or UIKit allocated for itself. Word-stride so a token is never
// mistaken for a small integer, and far from both the image and the trap page.
// The rate a guest has told its CADisplayLink it means to run at, sixty at
// most, or 0 if it has not said. Recorded beside the cap, because what needs
// it is the presenter rather than the link: a frame handed to the
// compositor with no minimum duration is shown as soon as it is ready and
// then held for however many refreshes are left before the next one arrives,
// which for a guest running at a fixed rate is a different number every frame.
// See metalGlPresent.
int ios32GuestFrameRate();
void ios32SetGuestFrameRate(int fps);

// Below 0x80000000, because a 32-bit pointer on the phones of the era was a
// positive int and code of the era leaned on it. A WIPI port layer can return
// a CFReadStreamRef as an int that is a resource *or* an error code, and its
// loader tests `>= 0` -- so at 0xE0000000 every stream read as an error and
// every image the guest loaded came back null. The gap between the guest heap
// and the malloc heap is exactly the range's size; the asserts beside
// kMallocHeapBase hold it there.
constexpr uint32_t kHandleBase = 0x4C000000u;
constexpr uint32_t kHandleStride = 4;
// Sixteen million, which is the count and not the span: the stride is four, so
// the addresses run to 64 MB above the base. A guest can reach it -- not by
// holding that many objects, but by allocating one per turn of a loop that
// runs sixteen million times -- and handleFor says so when it does.
constexpr uint32_t kHandleLimit = 1u << 24;

// Instances of guest-defined classes are allocated *inside* the guest window
// instead, because guest code reaches its own ivars with plain pointer
// arithmetic on self. Their native address is base + guest address, so the
// conversion in both directions is one add and needs no table at all.
// The heap belongs to the process rather than to a session: an address is
// never reissued across one, so it has to be sized for every app the launcher
// runs in one go rather than for the largest of them. Within a session a block
// does come back -- see recycleInstance, and the twelve kilobytes of instances
// a second that a guest can otherwise spend for ever. Costs nothing until it
// is touched: the pages are committed on demand out of a reservation that
// exists either way.
constexpr uint32_t kGuestHeapBase = 0x40000000u;
constexpr uint32_t kGuestHeapSize = 192u << 20;

// The guest's main stack, which grows down from the top. Named here rather
// than in the host that maps it because a runtime asks for its own stack's
// extent -- a collector has to know which words to scan conservatively -- and
// answering that is the bridge's job.
//
// It sits directly *above* the callback slices -- see kCallStackBase -- so
// that the main stack and the slices are one run of mapped memory, because
// they are one thread's stack, and so that main()'s frames are above every
// callback's, as they are on a device. main() and whatever the static
// initialisers call run here; everything after UIApplicationMain runs in a
// slice, and the outermost slice starts directly under UIApplicationMain's
// frame -- see setMainFrameFloor. A collector that is told where its main
// thread's stack ends is told it once, from wherever it happens to be standing
// when it asks, and that bound has to lie above every sp the main context will
// ever have, with nothing unmapped between any of them and it.
//
// An il2cpp guest is the one that asks from here. Its Boehm runs GC_init during
// main(), straight after UnityInitTrampoline's version checks and before
// UIApplicationMain, so pthread_get_stackaddr_np is asked from this stack,
// before any callback, and GC_stackbottom keeps the answer. With the stack at
// 0x20000000 that answer was 0x20000000, *below* every slice, and every
// collection the main context made afterwards from a callback handed
// GC_push_all_stack a pair with low above high, so it pushed nothing, and an
// object held only in one of the main thread's frames above the collector's own
// was never marked. The bound the shim answers is the top of the whole run,
// which is above both.
//
// Above the slices rather than below them, for a runtime that never asks:
// some guests take the address of a local in main() as their main
// thread's stack base and later scan from the sp a callback saved up to that
// base plus a kilobyte. With the main stack under the slices every such sp was
// above the base, the length underflowed, and the scan read up the whole
// callback area until it left the mapping. A megabyte, which is what iOS gives
// a main thread; the slices take everything after UIApplicationMain. See the
// pthread_get_stackaddr_np shim.
constexpr uint32_t kGuestStackSize = 1u << 20;
constexpr uint32_t kGuestStackTop = 0x34100000u;
// And a little above it, mapped and never used as a stack: the word above a
// device's stack answers a read too.
//
// It was added for a fault a little above the top of the stack, on the
// reasoning that Boehm's 0x1fc-byte pieces read past the bound they are given.
// They do not: GC_mark_from splits a range at start + 0x1fc and keeps the
// remainder as the next piece's length, so it never reads at or past
// start + length. That fault was a range whose upper bound belonged to
// another thread's stack -- see machThreadsHonest -- and the scan stopped at
// the first unmapped page it came to, which was the end of this. Kept because
// a device's word above a stack does answer a read, and nothing else depends
// on it.
constexpr uint32_t kGuestStackHeadroom = 64u << 10;

// And a guest thread's. Small next to the main one because a worker here runs
// one call at a time, not a whole application -- but no smaller than a device
// gave a secondary thread, which is 512 KB for a pthread and an NSThread
// alike. It was half that, with nothing below it to stop a deeper thread: what
// ran off the bottom wrote into whatever the arena had put there.
constexpr uint32_t kGuestThreadStackSize = 512u << 10;
// How many of them there can be: one per slot of the thread table, which is
// the guest's own threads and the adopted contexts that share the table with
// them (ObjCBridge::kMaxGuestThreads + kMaxAdoptedContexts; asserted equal
// beside createThread). An adopted context stands on a call slice and never
// uses its slot's stack, but the slot can be a thread's the next time round.
constexpr uint32_t kGuestThreadStackSlots = 72;

// _RuneLocale's layout in a 32-bit process, which <ctype.h> inlines loads
// against. Two function pointers sit before the tables and are half the width
// there, so every offset past them differs from this process's; see
// ObjCBridge::fillGuestRuneLocale.
constexpr int kRuneCached = 256;
constexpr uint32_t kRuneMagic = 0;       // char[8]
constexpr uint32_t kRuneEncoding = 8;    // char[32]
constexpr uint32_t kRuneInvalid = 48;    // after two 4-byte function pointers
constexpr uint32_t kRuneType = 52;
constexpr uint32_t kRuneLower = kRuneType + kRuneCached * 4;
constexpr uint32_t kRuneUpper = kRuneLower + kRuneCached * 4;
// Three {int, pointer} range extensions, then __variable, __variable_len,
// __ncharclasses and __charclasses -- all left zero.
constexpr uint32_t kGuestRuneLocaleSize = kRuneUpper + kRuneCached * 4 + 3 * 8 + 16;

// Stacks for native -> guest calls, one slice per nesting level.
//
// Carving each nested frame out of the caller's stack instead looks natural and
// is wrong: the caller's sp is only the deepest live frame when the guest is
// executing, and a UIKit callback can arrive while the guest is parked inside a
// bridge call several frames further down. When that happened the new frame
// landed *inside* a live one -- CRI's DCT_IsrInit, whose 1200-byte frame it
// then zeroed, saved return address and all, and the callback returned to
// address zero.
// 1 MB, which is what iOS gives the *main* thread -- and the outermost slice
// is the main thread: application:didFinishLaunchingWithOptions: runs there on
// a real device, with a real megabyte under it.
//
// It was 64 KB, and a Unity guest's frame went 4 KB past the end of it, out of
// its repaintDisplayLink: Unity's PlayerLoop with rendering under it does not
// fit in 64 KB.
//
// Then it was 512 KB, which is what iOS gives a *secondary* thread, and that
// is the wrong stack to have copied: an app that used between half a megabyte
// and a megabyte on its main thread ran on the device of its day and dies
// here. A guest that does faults in its launch, more than a hundred
// kilobytes below kCallStackBase, out of
// application:didFinishLaunchingWithOptions: in slice zero. Measured by raising
// this: at 4 MB such a launch clears the fault, and at 1 MB it clears it and
// stops in exactly the same later place, so a megabyte is the whole of what
// was missing and not merely more than enough.
//
// The cost is address space and nothing else: sixty-four of these is 64 MB out
// of the 256 MB between kCallStackBase and the guest heap, and only the pages a
// call actually touches are ever backed.
//
// It is not the answer to a callback that re-enters itself without bound --
// Unity logs `PlayerLoop called recursively!` here and that is its own
// problem -- but the two are separate.
constexpr uint32_t kCallStackSlice = 1024u << 10;
// Sixty-four, and not twenty, because a slice is held for as long as the call
// that claimed it is in the guest -- and a call that parks in a run loop on a
// thread of a framework's is in the guest for that thread's whole life. A
// guest can start a thread per HTTP request, each running its own run loop
// inside the guest's thread method: fifteen at once held fifteen slices, and
// the main thread was refused its launch blocks and its connection callbacks
// as "guest re-entry too deep" with nothing nested at all. The bitmask that
// hands them out is sixty-four bits; see claimCallSlot for which end each
// kind of thread takes from.
constexpr uint32_t kCallStackDepth = 64;
constexpr uint32_t kCallStackSize = kCallStackSlice * kCallStackDepth;

// And where they sit: directly under the guest's main stack, below its heap,
// so that the main context's two kinds of stack are one descending run with
// one top. See kGuestStackTop for why that has to be so.
//
// This placement was blamed for a crash in Boehm's GC_mark_from and moved three
// times for it, and the fault moved with every move: it was always the end of
// whatever was mapped plus a fraction of a 0x1fc-byte piece. The range was
// finally read at the moment it was pushed, out of the tail of
// GC_stack_range_for, and it was this callback's sp paired with the top of *a
// worker's* stack in the malloc arena. Nothing about where the slices are could
// have bounded that; what was wrong was which thread the collector thought it
// was. See machThreadsHonest.
constexpr uint32_t kCallStackBase = 0x30000000u;
constexpr uint32_t kCallStackTop = kCallStackBase + kCallStackSize;
static_assert(kGuestStackTop - kGuestStackSize == kCallStackTop,
              "the main stack and the callback slices are one run, the main "
              "stack on top: see kGuestStackTop and the pthread_get_stackaddr_np "
              "shim");
// Nothing is mapped above the last slice of its own any more: the main stack
// is, and the outermost slice's top is the bottom of it -- or, once
// UIApplicationMain has been called, the frame under it.

// Where the guest threads' stacks are: one region directly *below* the main
// context's run, slot 0 at the top of it and each later slot a stack lower.
//
// Below, and in that order, because that is where a device puts them. Its
// main thread's stack is the highest stack in the process and every thread
// made afterwards is given one underneath it, so "a worker's stack is below
// the main thread's sp" is true of every 32-bit process there ever was -- and
// a guest can depend on it without knowing that it does.
//
// One does. These stacks used to come out of the malloc arena, which is
// *above* the main stack here, and a Boehm collector under a runtime with
// threads of its own met the difference. That runtime rewrites GC_stackbottom
// to the running thread's own stack base at every switch, while the collector
// still scans the main thread's record from thread_get_state's sp up to
// GC_stackbottom. On a device that pair is main's sp and a bound underneath
// it: low above high, an empty range, and nobody ever saw it. With a worker's
// stack in the arena the same pair ran from main's sp upward through the main
// stack, its headroom, and into the first unmapped page above. The worker
// that was collecting faulted while it held the runtime's own baton, and the
// main thread waited on its condition for ever.
//
// It is the fault kGuestStackHeadroom's comment describes -- a range whose
// top is another thread's stack -- and no mapping above the main stack can
// bound it, because the arena is half a gigabyte further up. The order can.
//
// One region, mapped whole when the bridge is made, as the slices are: a slot
// is an address computed from the thread table's index, so a recycled slot
// has the stack it had, nothing is allocated or freed per thread, and no pair
// of bounds inside the region has an unmapped page between them. Contiguous
// with the slices above it for the same reason. Thirty-six megabytes of
// address space, of which only the pages a thread touches are ever backed.
constexpr uint32_t kGuestThreadStackTop = kCallStackBase;
constexpr uint32_t kGuestThreadStackRegion =
    kGuestThreadStackSlots * kGuestThreadStackSize;
constexpr uint32_t kGuestThreadStackBase =
    kGuestThreadStackTop - kGuestThreadStackRegion;
// The lowest address of slot `slot`'s stack; its top is that plus
// kGuestThreadStackSize.
inline constexpr uint32_t guestThreadStackBase(uint32_t slot) {
    return kGuestThreadStackTop - (slot + 1) * kGuestThreadStackSize;
}
static_assert(guestThreadStackBase(0) + kGuestThreadStackSize <= kCallStackBase,
              "every guest thread's stack is below the main context's: a "
              "collector that scans from the main thread's sp up to a "
              "worker's stack base relies on it. See kGuestThreadStackTop");
static_assert(guestThreadStackBase(kGuestThreadStackSlots - 1) ==
                      kGuestThreadStackBase &&
                  kGuestThreadStackBase >= kLibraryBase + kLibrarySize,
              "the guest threads' stacks are above the images and the "
              "libraries beside them");
// Whether an address is on a stack of the guest's at all: a thread's, a call
// slice, or the main stack. One run, since the three regions touch.
inline constexpr bool onGuestStack(uint32_t addr) {
    return addr >= kGuestThreadStackBase && addr < kGuestStackTop;
}

// Where slice `slot` starts, counted down from the top of the region.
//
// Down, because that is the direction a stack goes and because a conservative
// collector is charged for the difference. It is told the stack's bottom once
// -- see the pthread_get_stackaddr_np shim -- and thereafter scans every word
// between whatever sp it is standing on and that bound. Slices numbered
// upwards from kCallStackBase put the outermost call at the *lowest* address,
// so the bound has to be the top of the last slice, and a collection running
// in slice zero then reads all twenty megabytes: nineteen of them pages no
// call has ever touched, word by word, looking for pointers into a heap.
//
// Measured on a guest with a Boehm collector: 83% of every guest instruction
// it executed was inside Boehm's GC_mark_from, and not because its heap is
// large: of the 239 million words a seventeen-second window scanned, 0.18%
// held anything that even looked like a pointer. The other 99.8% was the
// untouched part of this region, scanned about three times a second, at
// eight guest instructions a word. The guest ran at 16fps and its audio came
// out in fragments because the emulator had told its collector to read
// twenty megabytes of nothing.
//
// Counting down costs nothing and fixes it exactly: slice zero -- the main
// thread, the outermost call -- gets the top, each nested call goes a slice
// lower, and the span from any sp up to the region's top is precisely the
// frames that are live under it. Which is what the bound meant on a device,
// where there is one stack and the outermost frame is at the top of it.
inline constexpr uint32_t callSlotTop(uint32_t slot) {
    return kCallStackTop - slot * kCallStackSlice;
}

// The other direction, which is what this was at first, kept so that a
// run can be compared with itself. IOS32_SLICESUP=1 numbers the slices upwards
// from kCallStackBase again; anything else, or nothing, counts down.
//
// A layout change moves every guest frame in the process, so "did this break
// that app" is not a question to answer by reading -- and the only apps that
// can answer it are the ones a person can look at. Every call that places a
// frame goes through callSlotTopLive; callSlotTop above stays the constant
// expression, because what the shim tells a collector is the top of the region
// either way.
uint32_t callSlotTopLive(uint32_t slot);
// Where the outermost slice starts once UIApplicationMain has been called: the
// sp it was called from, so that every callback's frames sit directly under
// main()'s, the way they do on a device's one stack. Zero, the default, leaves
// the outermost slice at kCallStackTop. Per session; see the
// UIApplicationMain shim.
void setMainFrameFloor(uint32_t sp);
uint32_t mainFrameFloor();
inline constexpr uint32_t callSlotTopUp(uint32_t slot) {
    return kCallStackBase + (slot + 1) * kCallStackSlice;
}

// `objc_typeinfo`, the record a guest's `@catch (Foo *)` names in its
// exception table -- `_OBJC_EHTYPE_$_Foo` -- rather than naming the class.
// Three words in the 32-bit runtime: the vtable libobjc would dispatch
// __do_catch through, the mangled name, and the class. Only the class is read
// here; see ObjCBridge::catchClassFor and the personality routine that calls
// it. Measured off an app whose image defines its own record for one of its own
// classes and imports Foundation's for NSException.
constexpr uint32_t kObjcEhTypeName = 4;
constexpr uint32_t kObjcEhTypeClass = 8;
constexpr uint32_t kObjcEhTypeSize = 12;

// The guest's malloc arena, kept separate from the object heap so a runaway
// allocation cannot corrupt live objects. The upper part of it, and the whole
// of it until kLowMallocBase was put in front: see there.
constexpr uint32_t kMallocHeapBase = 0x50000000u;
static_assert(kGuestHeapBase + kGuestHeapSize <= kHandleBase &&
                  kHandleBase + kHandleLimit * kHandleStride <= kMallocHeapBase,
              "the handles sit between the guest heap and the malloc heap");
static_assert(kHandleBase + kHandleLimit * kHandleStride <= 0x80000000u,
              "a handle reads as a positive int, as a pointer did; see kHandleBase");

// The part of the malloc arena that is tried first, below 0x40000000, where a
// device's malloc put every block. A 32-bit iOS process took its heap from the
// bottom of its address space -- the image at 0x1000, malloc's regions above
// it, the stacks and the shared region at 0x30000000 above those -- so no heap
// pointer of the era had bit 30 or bit 31 set, and code brought over from a
// console whose uncached mirror of RAM is the same address with bit 30 set
// clears that bit before it uses a pointer. A guest's pool allocator can do
// so on every free, before it reads the block's header from the word in
// front: the header of a block at 0x50005d10 is then read at 0x10005d0c,
// where nothing is. Blocks come from here first and from
// kMallocHeapBase once this is full, as a device's came from above its shared
// region once everything below was taken. See GuestHeap::init.
//
// Above the libraries, because an address under kLibraryBase + kLibrarySize
// is taken for an image's by more than one test (see pastEveryImage). Below
// every stack, which is where a device's heap was too, and clear of the guest
// threads' stacks by a gap that is never mapped: nothing else stops a thread
// that runs off the bottom of the lowest stack, and a collector that walks a
// stack by pages must not walk into the heap.
//
// IOS32_LOW_MALLOC=0 leaves it out, unmapped, and every block comes from
// kMallocHeapBase as every block did; see lowMallocArena.
constexpr uint32_t kLowMallocBase = kLibraryBase + kLibrarySize;
constexpr uint32_t kLowMallocGuard = 8u << 20;
constexpr uint32_t kLowMallocSize =
    kGuestThreadStackBase - kLowMallocGuard - kLowMallocBase;
static_assert(kLowMallocBase == 0x20000000u && kLowMallocSize == (212u << 20),
              "the low malloc arena is the 212 MB above the libraries");
static_assert(((kLowMallocBase + kLowMallocSize - 1) & 0xC0000000u) == 0,
              "no block of the low malloc arena has bit 30 or bit 31 set");

// Guest steps one native -> guest callback may run before it is declared stuck:
// steps with no trap served, by the bridge or by the interpreter's own loop
// (Interpreter::fastTrapsAnswered). IOS32_CALLBACK_BUDGET=<steps> names
// another number. See ObjCBridge::callGuest and m32run --turnwatch.
constexpr uint64_t kCallbackBudget = 4000000000ull;

// Guest steps one callback runs between two chances to give the turn up.
//
// Everything that lets another context in is reached from a bridge call, and a
// callback doing arithmetic makes none: a guest's own texture loader can
// spend 0.9 s per 1024x1024 PNG inside its decoder without one trap, and while
// it does, the main thread's draw cannot get the turn at all -- four of them
// were declined outright at the 2 s bound, and the frames between were simply
// not drawn. The same silence starves the other way round: a guest stops CRI's
// ADX player and then polls criAtomExPlayer_GetStatus until it reads STOP, and
// what moves that status is CRI's own guest threads, which advance only when
// somebody pumps them. Called from a touch on a button, that poll ran 4 billion
// steps -- 18.5 s -- and was cut off by the budget above with the transition
// never made. Both are one gap: an interpreted run has no yield point in it.
//
// So a callback's run is sliced, and the slice boundary is where the offer is
// made. A count rather than a clock because the interpreter has no notion of
// either and this is what run() already takes; the clock test is in
// offerGuestTurn, which is what actually decides. Sized so a boundary lands
// well inside a frame on the slowest thing this runs on -- a device that
// interprets 50 M steps a second reaches one every 2.6 ms -- while costing
// nothing to arrive at: a run() re-entry was measured at under 51 ns, and at
// this size that is 20 microseconds in every second.
constexpr uint64_t kGuestSlice = 131072;

// How long a callback may hold the guest before offerGuestTurn offers it.
//
// Measured rather than guessed, on the primitives themselves: a holder doing
// compute-only guest work, a caller taking the turn at 60 Hz -- a display link
// -- and the wait each of its turns cost it.
//
//   never offered   4 turns in 8 s, 3 of them declined, worst wait 1927 ms
//   every 16 ms   249 turns, p50 11.6 ms, p95 15.2 ms
//   every  8 ms   324 turns, p50  4.1 ms, p95  7.7 ms
//   every  4 ms   361 turns, p50  2.4 ms, p95  4.2 ms
//   every  1 ms   391 turns, p50  0.6 ms, p95  1.3 ms
//
// The holder's own throughput is flat across every row of that table, so the
// interval does not buy latency by paying work for it -- what an offer costs
// is a fixed 100 us pause plus whatever the caller then does, and the caller
// asks 60 times a second whatever this is set to. That leaves three floors
// and no ceiling worth having: it must be well under the 16 ms it is meant to
// fit inside, which rules out 16; well above the 100 us pause, or the pause
// becomes the workload; and no shorter than the pump's own 2 ms interval,
// below which half the offers find nothing for the pump to do. 4 ms clears
// all three and lands a frame's callback a quarter of the way into it.
constexpr double kGuestTurnOfferInterval = 0.004;

// And how often while a thread is actually blocked on the turn.
//
// Not zero. The rate limit above exists to keep offerGuestTurn from taking the
// bridge only to be told it is not time yet, and that traffic is what took a
// guest thread beside a polling callback from about half its solo rate to
// under one per cent -- so a waiter that never goes away must not turn the
// limit off, only shorten it. Eight times shorter: enough that a driver thread
// on a sixteen-millisecond period is not held up by a whole one of these, and
// still bounded well under the per-slice rate.
constexpr double kGuestTurnOfferWaiting = 0.0005;

// How long a callback waits for the turn before it is declined, and so the
// one wait whose running out says something about the holder. See
// turn_tenure_: only a wait this long records the tenure as waited out. The
// idle pump asks for four milliseconds when an audio buffer is due, and a
// holder that offers every four can let that run out without ever having
// been unwilling to stand aside.
constexpr double kCallbackTurnWait = 2.0;

// How long enterBridge waits before saying, out loud, that it is still
// waiting. See ObjCBridge::enterBridge: the wait itself cannot be abandoned,
// so what a bound is for here is to keep a deadlock from being silent. An
// earlier probe in this area spun a core for an hour past every timeout the
// test runner has, because nothing watches for a wait that simply never ends.
constexpr double kBridgeStallWarn = 1.0;
// And how long the main context waits for a guest mutex held by a thread on a
// host thread of its own before saying so. Same shape and the same reason: the
// wait itself has no useful timeout -- a mutex the guest took, the guest will
// release -- so what the slice buys is a line a second instead of a silent
// hang. See branch (3a) of the pthread_mutex_lock block.
constexpr double kMutexStallWarn = 1.0;
// And the slice that wait is actually made in: between two of them the main
// context runs the UI sends guest threads have handed the main thread, the
// holder's own among them. The same hundredth of a second the main thread's
// condition and lock waits use (see waitOnMainServingHops) -- far below
// anything seen on a screen, and a hundred wakes a second of a thread that is
// waiting anyway.
constexpr double kMutexHopSlice = 0.01;

// How many times enterBridge retries a held bridge before it stops spinning
// and waits properly. See ObjCBridge::enterBridge for why there is a spin at
// all; this is how long it is, and the number is set by measurement rather
// than by feel -- see the sweep in the report of --parallel.
constexpr int kBridgeSpins = 256;

// How often a trap is answered through the critical section whatever it is.
//
// The livelock breaker in ObjCBridge::dispatch pumps the guest's own threads
// every so many traps, because a guest that waits by spinning rather than
// sleeping never reaches a yield point -- CRI's file system does exactly that,
// thirty million bridge calls deep. Now that most traps are answered without
// the section, that count has to be of *all* traps rather than of the ones
// that still take it: a context spinning on gettimeofday, which is 10% of the
// mix and needs no lock, would otherwise never pump at all. So every trap is
// counted, and each 4096th is sent the slow way because the pump needs the
// lock. Unchanged from the number that was there when it counted every trap
// by construction.
constexpr uint64_t kDispatchPump = 4096;
// And the traps that never reach this door at all are counted into the same
// cadence rather than being invisible to it. The interpreter answers the SjLj
// pair inside its own loop now (see Interpreter::fastImport), which for a Unity
// guest is 100% of what it takes: a cadence that counted only what arrives here
// would pump fifty times less often during exactly the phase that needs it. It
// hands over its own count on the way in, and stops of its own accord every
// kFastTrapRun-th so the handover cannot be arbitrarily late.
static_assert(kFastTrapRun == kDispatchPump,
              "the loop's own stop is what keeps the pump's cadence; they are "
              "one number and this is where it is set");

// Answers to the same condition, unsignalled, before the main context stops
// spinning on it and gives the CPU up instead -- and for how long each time.
// See ObjCBridge::yieldGuestTurn.
//
// High enough that a caller which really is about to be signalled never sleeps
// (the spin runs at tens of millions of steps a second, so this is microseconds
// of grace), and the sleep short enough that the answer, when it comes, is
// acted on in well under a frame.
constexpr uint64_t kMainWaitSpins = 4096;
constexpr double kMainWaitYield = 0.00025;

// How long a condition wait on the main context goes on handing the turn over
// for a signal before it answers as a spurious wakeup. A phone's wait would
// block until the signal; this one cannot block for ever, because the main
// context is the frame. Half a second is many frames of a worker's time and
// still short of anything a person would call a hang.
constexpr double kMainCondWaitSeconds = 0.5;

// How long the main context waits for another thread's work -- a semaphore's
// post, a block's or a group's end, a dispatch_once -- where the guest set no
// deadline of its own, before it goes on without it and says so. A device
// waits for ever. See ObjCBridge::waitOnMain.
constexpr double kMainWaitGiveUp = 10.0;

// How long one context may go on failing the *same* trylock before the answer
// is delayed, and by how much. See the `trying` branch of the
// pthread_mutex_lock block.
//
// A trylock that fails is the only wait in this emulator a guest can make
// without ever saying it is waiting: the answer is instant and the caller is
// free to ask again immediately, which on a device costs the poller its own
// core and nothing else. Here it costs the bridge. Unity's
// PreloadManager::IsLoading is exactly that poll -- a trylock on the mutex the
// loading worker holds for the whole of a scene load -- and
// WaitForAllAsyncOperationsToComplete runs it flat out, so the main context
// spends the load taking and dropping the one lock the worker needs for every
// memmove it makes. Measured on a Unity guest: every thread in the process
// parked in enterBridge in 2207 of 2231 samples, the worker advancing at 45k
// guest steps a second and the process at 7% of one core.
//
// The grace is long enough that a poll which is about to succeed never sleeps
// -- the loop above runs it thousands of times a second -- and the delay is
// short enough to be well inside a frame. Only against a holder with a host
// thread of its own: that context does not want our turn, it wants us out of
// the way.
constexpr double kTryPollGrace = 0.002;
constexpr double kTryPollYield = 0.001;
// Pages are committed on first touch, so a generous arena costs nothing until
// it is used -- and a game that decodes its audio up front needs it.
constexpr uint32_t kMallocHeapSize = 768u << 20;
// Whether an address is in either part of the malloc arena, by the ranges
// alone: what the heap has there, if anything, is GuestHeap::describe's to
// say, and with IOS32_LOW_MALLOC=0 the low part is not mapped at all.
inline constexpr bool inMallocArena(uint32_t addr) {
    return (addr >= kLowMallocBase && addr - kLowMallocBase < kLowMallocSize) ||
           (addr >= kMallocHeapBase && addr - kMallocHeapBase < kMallocHeapSize);
}

// Where mmap puts what it hands out, well clear of everything else so a
// collector that reserves an address range and grows into it cannot run into
// the malloc arena from below. A managed runtime asks for its heap this way
// rather than through malloc, so this has to be sized for the guest's whole
// object graph and not for the odd large buffer.
constexpr uint32_t kMmapArenaBase = 0x90000000u;
constexpr uint32_t kMmapArenaSize = 512u << 20;

// Where the low half of a synthesised class's address falls, when the guest
// carries a Swift runtime: guest memory that reads as zeros and belongs to
// nothing. libswiftCore decides whether an object is Swift's or Objective-C's
// by reading its first word as class metadata -- for an instance made here
// that word is the low half of libobjc's non-pointer isa -- and then a byte
// sixteen past it. With every such class made in host memory whose low half
// lands in this range, that byte is a zero, which says "an Objective-C class".
// See allocateClassPairAsRegistered.
constexpr uint32_t kClassReachBase = 0xC0000000u;
constexpr uint32_t kClassReachSize = 16u << 20;
static_assert(kMmapArenaBase + kMmapArenaSize <= kClassReachBase &&
                  kClassReachBase + kClassReachSize <= 0xF0000000u,
              "the class reach sits between the mmap arena and the traps");

// NSFastEnumerationState, spelled out so this header stays usable from plain
// C++. Its guest counterpart is half the size -- three pointers and five words
// at four bytes each instead of eight -- which is why the state has to live
// here rather than in the guest's stack frame.
struct FastEnumState {
    unsigned long state;
    void** itemsPtr;
    unsigned long* mutationsPtr;
    unsigned long extra[5];
    // Bridge bookkeeping, not part of the native struct (which only ever sees
    // the 64 bytes above): a guest allocation holding the translated handles
    // when one native batch outgrows the guest's own stack buffer. An NSArray
    // answers fast enumeration with its whole internal storage in one call,
    // so the batch is the full element count no matter how small a buffer the
    // caller brought.
    uint32_t scratch = 0;      // guest address, 0 = none
    uint32_t scratch_cap = 0;  // capacity in bytes
};

struct BridgeResult {
    bool handled = false;
    std::string error;
};

class ObjCBridge {
public:
#include "objc_bridge/binding_session.h"

#include "objc_bridge/turn_threads.h"
#include "objc_bridge/contexts_queues_blocks.h"

private:
#include "objc_bridge/sends_classes.h"
#include "objc_bridge/selectors_threads_mutexes.h"

#include "objc_bridge/vsync_hosted_queues.h"
#include "objc_bridge/dispatch_camera_turn.h"
#include "objc_bridge/identity_session.h"
};

// What the classes of `self` answer `cmd` with now, for a native call that
// entered the implementation `mine` and then waited for the turn: nullptr
// where `mine` is still what one of them answers -- the receiver's own class
// or any above it, which is how a send to super arrives -- and where nothing
// else answers. See trampolineCall.
void* movedWhileWaiting(const void* self, const void* cmd, const void* mine);

// The turn to be inside guest code, for as long as this lives. See
// ObjCBridge::takeGuestTurn(): held() is false only when the wait ran out,
// which is a callback the guest does not get.
class GuestTurn {
public:
    GuestTurn(ObjCBridge& bridge, double seconds, bool patient = false)
        : bridge_(bridge), held_(bridge.takeGuestTurn(seconds, patient)) {}
    ~GuestTurn() { if (held_) bridge_.dropGuestTurn(); }
    GuestTurn(const GuestTurn&) = delete;
    GuestTurn& operator=(const GuestTurn&) = delete;
    bool held() const { return held_; }

private:
    ObjCBridge& bridge_;
    bool held_;
};

// The bridge's own critical section, for as long as this lives. See
// ObjCBridge::enterBridge(): it always ends up held, so there is nothing to
// ask -- `took_` says only whether this frame is the one that acquired it or
// an inner one that found it already ours.
class BridgeSection {
public:
    explicit BridgeSection(ObjCBridge& bridge)
        : bridge_(bridge), took_(bridge.enterBridge()) {}
    ~BridgeSection() { if (took_) bridge_.leaveBridge(); }
    BridgeSection(const BridgeSection&) = delete;
    BridgeSection& operator=(const BridgeSection&) = delete;

private:
    ObjCBridge& bridge_;
    bool took_;
};

// The inverse: inside this scope the calling thread is running guest
// instructions and holds no bridge lock, whoever above it took one. Every trap
// the run makes takes the section again for itself, which is the boundary this
// whole thing is about -- the lock covers the bridge, not the guest code that
// reaches it. The turn is untouched, so nothing else enters guest code here.
class GuestRun {
public:
    explicit GuestRun(ObjCBridge& bridge)
        : bridge_(bridge), held_(bridge.leaveBridgeForGuestRun()),
          in_host_(bridge.pauseHostCallMark()) {}
    ~GuestRun() {
        bridge_.resumeHostCallMark(in_host_);
        bridge_.enterBridgeAfterGuestRun(held_);
    }
    GuestRun(const GuestRun&) = delete;
    GuestRun& operator=(const GuestRun&) = delete;

private:
    ObjCBridge& bridge_;
    int held_;
    uint32_t in_host_;
};

// Calls into one guest function, as many as a host loop makes, for the price of
// one call's setting up: a call slice, an Interpreter, this thread named as
// the one inside, the bridge's section left for the guest -- all once, where
// callGuest does all of it for each call. A sort's comparator is the reason:
// on the main thread of a guest that sorts every frame, a comparison through
// callGuest was about four times what the comparator ran, the rest of it
// this.
//
//     GuestCalls calls(bridge, comparator, /*by_pointer=*/true, &why);
//     while (...) if (!calls.call({a, b}, {}, &answer)) break;
//
// Each call has every guarantee a callGuest has. Before it, the refusals --
// the session shut down, the guest dead, no session live -- asked again, and
// a stop the last call asked for and left standing put back. In it, the one
// loop every call runs (runGuestCall): the budget from the call's own first
// step, the slices, the turn offered, the Mach stops, the session ending
// underneath it. Between two, a slice's worth of short calls is a slice: told
// to the stall watch and an offer of the turn. The interpreter is made ready
// for each as a new one is (Interpreter::readyForAnotherCall), and keeps what
// it has counted of its JIT's slices until it goes, when it hands them in.
// The bridge's section is left at the first call and taken back when the
// calls end, so the host's work between two calls -- swapping two elements in
// guest memory -- must touch guest memory and nothing of the bridge's.
//
// A call that does not return ends the calls there: the epilogue is made,
// with that stop, and the call answers what callGuest would have -- false for
// a fault (which ends the session, as ever), an abandonment or a refusal, with
// the reason in `why`; true and a zero for an exception on its way out to an
// outer @catch, where the caller must stop as the comparator's frame has
// (ended() then says so). Every call after that answers false. The epilogue
// is made once otherwise, by finish(), which every user calls in the open:
// it runs guest code, and a destructor is noexcept. Between two calls the
// caller's interpreter is the live one (current_), as it was between two
// callGuests.
class ObjCBridge::GuestCalls {
public:
    GuestCalls(ObjCBridge& bridge, uint32_t addr, bool by_pointer, std::string* why)
        : bridge_(bridge), section_(bridge), addr_(addr), by_pointer_(by_pointer), why_(why),
          ready_(bridge.beginGuestCalls(*this)) {}
    ~GuestCalls() { bridge_.leaveGuestCalls(*this); }
    GuestCalls(const GuestCalls&) = delete;
    GuestCalls& operator=(const GuestCalls&) = delete;

    // One call, its arguments placed and answered as callGuest's: the answer
    // in r0 and r1.
    bool call(const std::vector<uint32_t>& core, const std::vector<uint32_t>& stack,
              uint64_t* result) {
        return bridge_.makeGuestCall(*this, core, stack, result);
    }
    // The calls over: the epilogue, if a stop has not made it already. Every
    // user calls it, in the open; the destructor makes it only for one that
    // left without, and not while an exception is leaving.
    void finish() { bridge_.finishGuestCalls(*this); }
    // Whether the calls have ended -- at the epilogue, or at a call that did
    // not return. A call that answered true and ended them is one an
    // exception left on its way to an outer @catch.
    bool ended() const { return ended_; }
    // How many calls were made.
    uint64_t calls() const { return calls_; }

private:
    friend class ObjCBridge;
    ObjCBridge& bridge_;
    // For the prologue and the epilogue; the runs give it up. See
    // beginGuestCalls.
    BridgeSection section_;
    const uint32_t addr_;
    const bool by_pointer_;
    std::string* const why_;
    // The stops this context had asked for when the calls began. See
    // beginGuestCalls.
    std::atomic<uint32_t>* asked_ = nullptr;
    uint32_t asked_before_ = 0;
    // The call slice, the top of its stack, and where the last call's frame
    // began.
    int slot_ = -1;
    uint32_t top_ = 0, frame_sp_ = 0;
    // What the calls replaced as the bridge's live interpreter, put back at
    // the end.
    Interpreter* saved_ = nullptr;
    int saved_slot_ = -1;
    uint64_t calls_ = 0;
    // See GuestCallRun; steps_told_ runs on across the calls.
    uint64_t steps_told_ = 0;
    GuestCallRun last_;
    // The most steps one call took, and where it stopped, for deepest_call_.
    uint64_t deepest_ = 0;
    uint32_t deepest_stop_ = 0;
    // The exceptions in flight when the calls began: more at the destructor
    // is a throw leaving through them. See leaveGuestCalls.
    int exceptions_ = 0;
    // Whether this thread was in no other call into the guest. See
    // makeGuestCall.
    bool outermost_here_ = false;
    bool ended_ = false;
    std::optional<Interpreter> nested_;
    // The bridge's section given up, from the first call to the end.
    std::optional<GuestRun> run_;
    // Last, because beginGuestCalls fills in everything above.
    const bool ready_;
};

// The same inverse for the other direction: inside this scope the calling
// thread is running *host* code the guest sent for -- an ffi_call into a
// framework -- and holds no bridge lock, whoever above it took one.
//
// A framework call is not bridge state any more than guest interpretation is,
// and it is the half of the boundary that was still missing. It is also the
// half where holding the lock could deadlock outright rather than merely
// serialise: a framework may take a lock of its own and then call back into
// the guest on another thread, and that thread needs this mutex to answer.
// See ObjCBridge::leaveBridgeForHostCall for a KVO registration that is exactly
// that.
class HostCall {
public:
    explicit HostCall(ObjCBridge& bridge)
        : bridge_(bridge), held_(bridge.leaveBridgeForHostCall()) {}
    ~HostCall() { bridge_.enterBridgeAfterHostCall(held_); }
    HostCall(const HostCall&) = delete;
    HostCall& operator=(const HostCall&) = delete;

private:
    ObjCBridge& bridge_;
    int held_;
};

// What a send that is outside the bridge was made with, kept through the end of
// a session for as long as the send is out.
//
// A framework retains neither its receiver nor its arguments: whoever sends
// holds them until the send is back. For the guest that is the handle table
// and the ledger, and the stop gives back what both hold while a thread of the
// guest's may still be waiting in the framework -- a synchronous request to a
// server that does not answer waits a minute. The request went with the
// session, and when the wait ended, seconds after the app had been closed,
// CFNetwork sent the freed request a message and the launcher went with it.
//
// So a thread writes down what its sends use, and the stop takes a reference
// to each before it lets go of anything (holdWhatSendsUse), which the send
// gives back when it returns. Written down only where the stop can find a send
// out: off the main thread, which is the stop's own, and for a send that waits.
class SendOutside {
public:
    SendOutside() = default;
    ~SendOutside();
    SendOutside(const SendOutside&) = delete;
    SendOutside& operator=(const SendOutside&) = delete;
    // Once at most, before the section or the turn is given up.
    void uses(const void* const* objects, size_t count);
    // The stop's half, for every thread's sends: how many it took.
    static size_t holdAll(const GuestMemory& memory);

private:
    struct Thread;
    Thread* thread_ = nullptr;
    size_t from_ = 0;
};

// And the turn with it, for a native call that does not come back until
// another thread has run guest code for it. HostCall gives up the section and
// keeps the turn, which is right for a framework that merely might call back;
// a call that *waits* for the guest on another thread needs the turn given up
// too, or that thread is declined for as long as this one waits. See
// ObjCBridge::lendGuestTurn.
class LentGuestTurn {
public:
    explicit LentGuestTurn(ObjCBridge& bridge)
        : bridge_(bridge), held_(bridge.lendGuestTurn()) {}
    ~LentGuestTurn() { bridge_.regainGuestTurn(held_); }
    LentGuestTurn(const LentGuestTurn&) = delete;
    LentGuestTurn& operator=(const LentGuestTurn&) = delete;

private:
    ObjCBridge& bridge_;
    ObjCBridge::LentTurn held_;
};

// Whether a C function that is made outside the bridge's section by rule is
// made inside it after all, with whatever turn its thread has, which is how
// every one of them was made: IOS32_GEN_SECTION=1, the arm a probe has to see
// lose. Read once for the process.
inline bool callsInsideTheSection() {
    static const bool inside = [] {
        const char* v = getenv("IOS32_GEN_SECTION");
        return v && v[0] == '1';
    }();
    return inside;
}

// One framework call a C import is answered with, made outside the bridge's
// section -- and with the turn lent where it is one that may wait for another
// thread before it returns, which includes waiting for a lock that thread
// holds. Both a generated forward (gen::detail::callOutside) and a
// hand-written bridge (callOutsideTheBridge) make such a call inside the life
// of one of these.
//
// The call runs with nothing of the bridge held, so it is the framework call
// and nothing else: the guest's words are read and its tokens resolved before
// it, and the answer is written after it. Lent first and marked as a host call
// second, the order msgSend has them in; a callback the framework makes on
// this thread from inside the call is then the continuation of this thread's
// own call -- see answeringOwnHostCall. They end the other way round, as
// members do.
class OutsideTheBridge {
public:
    OutsideTheBridge(ObjCBridge& bridge, bool waits) {
        if (callsInsideTheSection()) return;
        if (waits) lent_.emplace(bridge);
        out_.emplace(bridge);
    }

private:
    std::optional<LentGuestTurn> lent_;
    std::optional<HostCall> out_;
};

template <class Call>
decltype(auto) callOutsideTheBridge(ObjCBridge& bridge, bool waits, Call&& call) {
    const OutsideTheBridge out(bridge, waits);
    return call();
}

}  // namespace ios32

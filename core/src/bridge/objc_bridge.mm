#include <sys/time.h>
#include <execinfo.h>
#include <ptrauth.h>

#include "ios32/bridge_sym.h"
#include "ios32/glsl_corpus.h"
#include "ios32/host_bundle.h"
#include "ios32/host_defaults.h"
#include "ios32/host_windows.h"
#include <Block.h>
#include "ios32/leaving.h"
#include "ios32/libc_bridge.h"
#include "ios32/audio_mute.h"
#include <sys/utsname.h>
#include <netinet/in.h>  // IPPROTO_*, sockaddr_in(6): the iOS SDKs do not bring them in with Foundation
#include <arpa/inet.h>   // INET6_ADDRSTRLEN, inet_ntop for the plain CFSocket's netwatch line

#include "ios32/cg_bridge.h"
#include "ios32/objc_bridge.h"
#if TARGET_OS_IPHONE
#include "ios32/turn_coordinator.h"
#endif
#include "ios32/standins.h"
#include "ios32/taken_names.h"
#include "ios32/al_engine.h"
#include "ios32/double_selectors.h"
#include "ios32/guest_widths.h"
#include "ios32/guest_sort.h"
#include "ios32/metal_gl.h"
#include "ios32/generated_marshal.h"
#include "ios32/isa_class.h"
#include "ios32/runtime_classes.h"
#include "ios32/framework_object.h"
#include "ios32/net_body.h"
#include "ios32/fp_mode.h"
#include "ios32/era_text.h"
#include "ios32/bonjour_types.h"
#include "ios32/system_prompt_hold.h"

#include <Foundation/Foundation.h>
#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonHMAC.h>  // GKSession's Bonjour type
#include <sqlite3.h>  // types and constants only; the library is opened, see webSqlLib
#include <CoreMedia/CoreMedia.h>
#include <Security/Security.h>  // SecKeyDecrypt/SecKeyEncrypt, deprecated but linked
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <WebKit/WebKit.h>  // for Ios32WebView, which stands in for UIWebView
#import <UserNotifications/UserNotifications.h>
#import <OpenAL/alc.h>
#import <OpenGLES/EAGLDrawable.h>
#import <OpenGLES/ES2/gl.h>
#import <CoreVideo/CVOpenGLESTextureCache.h>
#endif
#include "ios32/gles_bridge.h"
#include <ffi.h>  // third_party/libffi-config: the libffi built from its submodule, on every SDK
#include <objc/message.h>
#include <objc/runtime.h>

// libobjc exports these and the SDK declares them nowhere: objc-internal.h is
// not shipped. They are what the compiler emits for @autoreleasepool, so a
// guest of any age after ARC needs them; see _objc_autoreleasePoolPush.
extern "C" void* objc_autoreleasePoolPush(void);
extern "C" void objc_autoreleasePoolPop(void*);

#include <algorithm>
#include <cfloat>
#include <chrono>
#include <cmath>
#include <functional>
#include <cstdio>
#include <atomic>
#include <cstring>
#include <dlfcn.h>
#include <cxxabi.h>  // __cxa_demangle, for cxxVariableName
#include <crt_externs.h>  // _NSGetEnviron, for the environ data symbol
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <poll.h>
#include <signal.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <mach/mach_time.h>
#include <mach/task_inspect.h>
#include <mutex>
#include <set>
#include <string_view>
#include <unordered_map>
#include <thread>

// Compiled without ARC on purpose. The guest is a manual retain/release image
// and does its own memory management through objc_msgSend; ARC inserting
// retains and releases around the bridge's temporaries would fight it.

// The class an isa word names: the word with the bits the runtime keeps its
// own state in cleared. Which bits those are depends on the phone -- see
// isa_class.h -- so they are asked for once, and the log says what came back.
static uintptr_t isaClassMask() {
    static const uintptr_t mask = [] {
        const ios32::IsaClassMask found = ios32::findIsaClassMask();
        NSLog(@"ios32: an isa keeps its class in %#llx (%s)",
              (unsigned long long)found.mask, found.how);
        return found.mask;
    }();
    return mask;
}

static const void* classInIsa(uintptr_t isa) {
    return reinterpret_cast<const void*>(isa & isaClassMask());
}

#if TARGET_OS_IPHONE
// CoreVideo's OpenGL ES texture cache, as the Metal backend answers it: a cache
// that is only a token, and a texture that is an ordinary GL name. See
// ios32::cacheTextureFromPixelBuffer, and the CVOpenGLESTextureCache arm in
// dispatch.
@interface Ios32TextureCache : NSObject
@end
@implementation Ios32TextureCache
@end

@interface Ios32CacheTexture : NSObject {
@public
    uint32_t name_;
    uint32_t target_;
}
@end
@implementation Ios32CacheTexture
- (void)dealloc {
    ios32::cacheTextureReleased(name_);
    [super dealloc];
}
@end
#endif

// Ahead of the stand-ins below, whose music library asks with its helpers.
#include "objc_bridge/standins_privacy.mm"

#if TARGET_OS_IPHONE
#include "objc_bridge/era_dialogues.mm"
#include "objc_bridge/standins_alerts_popovers.mm"
#include "objc_bridge/standins_split_view.mm"

#include "objc_bridge/standins_capture_gamecenter_share.mm"

#include "objc_bridge/window_places.mm"
#include "objc_bridge/keyboard_frames.mm"
#include "objc_bridge/standins_turn_coordinator.mm"
#include "objc_bridge/standins_movie.mm"

#include "objc_bridge/standins_small_views.mm"
#include "objc_bridge/toolbar_items.mm"
#include "objc_bridge/standins_search_display.mm"

#include "objc_bridge/standins_webview.mm"

#endif

#include "objc_bridge/websql.mm"

#include "objc_bridge/standins_runtime_objects.mm"

#include "objc_bridge/standins_glkit.mm"

#include "objc_bridge/standins_defaults_keychain.mm"

#include "objc_bridge/encodings.mm"

#include "objc_bridge/era_foundation_text.mm"

#include "objc_bridge/bonjour_types.mm"

#include "objc_bridge/cell_grounds.mm"

#include "objc_bridge/system_prompts.mm"

#include "objc_bridge/lifecycle_native_classes.mm"

#include "objc_bridge/handles.mm"
#if TARGET_OS_IPHONE
#include "objc_bridge/search_bar_parts.mm"
#include "objc_bridge/control_parts.mm"
#endif

#include "objc_bridge/ownership_containers.mm"

#include "objc_bridge/selectors_slots_settings.mm"

#include "objc_bridge/guest_facts_strings.mm"

#include "objc_bridge/stores_of_the_system.mm"
#include "objc_bridge/purchases.mm"
#include "objc_bridge/guest_container_location_store.mm"

#include "objc_bridge/bind_classes.mm"


#include "objc_bridge/bind_constants.mm"
#include "objc_bridge/bind_data_symbols.mm"

#include "objc_bridge/class_lookup_appearance_shutdown.mm"

#include "objc_bridge/teardown.mm"

#include "objc_bridge/run_loop_chrome.mm"
#include "objc_bridge/left_upright.mm"
#include "objc_bridge/controller_orientation.mm"
#include "objc_bridge/keyboard_notes.mm"
#include "objc_bridge/handed_from_outside.mm"

#include "objc_bridge/registration_materialise.mm"

#include "objc_bridge/keyed_accessors.mm"
#include "objc_bridge/trampoline_shapes_guest_methods.mm"

#include "objc_bridge/call_guest.mm"
#include "objc_bridge/foot_bars.mm"
#include "objc_bridge/bar_views.mm"
#include "objc_bridge/era_buttons.mm"
#include "objc_bridge/era_text_sizes.mm"

#include "objc_bridge/turn.mm"

#include "objc_bridge/progress_threads.mm"

#include "objc_bridge/guest_mutexes_contexts.mm"

#include "objc_bridge/stall_watch_pump.mm"

#include "objc_bridge/trampoline_helpers.mm"

#include "objc_bridge/said_parents.mm"

#include "objc_bridge/trampoline_call.mm"
#include "objc_bridge/trampoline_entry_protocols.mm"

#include "objc_bridge/methods_blocks.mm"
#include "objc_bridge/block_counts.mm"
#include "objc_bridge/swift_counts.mm"

#include "objc_bridge/container_callbacks.mm"

#include "objc_bridge/kernel_sources.mm"
#include "objc_bridge/raised_signals.mm"
#include "objc_bridge/darwin_notifications.mm"

#include "objc_bridge/queues.mm"

#include "objc_bridge/camera_windows_register.mm"

#include "objc_bridge/initialise_classify.mm"

#include "objc_bridge/main_storyboard.mm"
#include "objc_bridge/dispatch_fast.mm"
#include "objc_bridge/dispatch_entry.mm"
#include "objc_bridge/cxx_threads.mm"

BridgeResult ObjCBridge::dispatchBody(Interpreter& interpreter, uint32_t import_index) {
#include "objc_bridge/dispatch_head.mm"
#include "objc_bridge/dispatch_objc_entry_points.mm"
#include "objc_bridge/dispatch_assoc_swift_dyld.mm"
#include "objc_bridge/dispatch_runtime_introspection.mm"
#include "objc_bridge/dispatch_ivars_methods_security.mm"
#include "objc_bridge/dispatch_gcd.mm"
#include "objc_bridge/dispatch_semaphores_conditions.mm"

#include "objc_bridge/dispatch_runloop_cf_security.mm"
#include "objc_bridge/dispatch_cf_sockets_log.mm"
#include "objc_bridge/dispatch_weak_pools_timers.mm"
    if (unimplemented_.size() < 200) NSLog(@"ios32: unimplemented import %s", sym.c_str());
    // Swift's own is a different kind of missing, and worth saying once in
    // words. `_$s...` is a function inside libswiftCore rather than an entry
    // point a bridge could answer, and no libswiftCore for this architecture
    // exists: Swift 5's runtime shipped 64-bit only, so an armv7 slice built
    // against it links against a stub and then has nothing to load. An app that
    // brings its own runtime is fine -- such a Swift app launches. A tweak is
    // not: on a modern jailbreak its Swift half resolves against
    // /usr/lib/swift, which is arm64.
    const std::string name = sym.str();
    if (!said_no_swift_runtime_ &&
        (name.compare(0, 3, "_$s") == 0 || name.compare(0, 7, "_swift_") == 0)) {
        said_no_swift_runtime_ = true;
        NSLog(@"ios32: %s belongs to Swift's own runtime and nothing loaded "
              @"here defines it. Swift 5 never shipped a 32-bit runtime, so "
              @"only a library that brings one can run Swift; the "
              @"Objective-C half of the same library still runs.",
              name.c_str());
    }
    unimplemented_.push_back(sym);
    return r;
}

#include "objc_bridge/msgsend_invocation_format.mm"
#include "objc_bridge/guest_types.mm"

BridgeResult ObjCBridge::msgSendBody(Interpreter& interpreter, bool super, bool stret,
                                     bool super2, const CachedSel& cs) {
#include "objc_bridge/msgsend_body_1.mm"

#include "objc_bridge/msgsend_body_2.mm"

#include "objc_bridge/msgsend_body_3.mm"

#include "objc_bridge/msgsend_body_4.mm"


#include "objc_bridge/msgsend_body_5.mm"
#include "objc_bridge/msgsend_body_6.mm"

#include "objc_bridge/msgsend_body_7.mm"

#include "objc_bridge/msgsend_body_8.mm"
#include "objc_bridge/msgsend_body_9.mm"

    cpu.pc() = cpu.lr() & ~1u;
    result.handled = true;
    return result;
}


// The name on the other side of an exchange the guest made with a framework
// method, for a send of `sel`; nullptr where it made none. The body a send of
// either name runs has that pair's one signature, which the width lists know
// by the framework's name only. See sendWidths.
const char* ObjCBridge::exchangedName(const char* name) const {
    // The name an alias stands for says the same of a send of it.
    if (const char* real = selectorAnAliasStandsFor(name)) return real;
    if (host_exchanges_.empty() || !name) return nullptr;
    return exchangedName((const void*)sel_registerName(name));
}

const char* ObjCBridge::exchangedName(const void* sel_v) const {
    if (host_exchanges_.empty() || !sel_v) return nullptr;
    const SEL sel = (SEL)sel_v;
    for (const auto& [ma, mb] : host_exchanges_) {
        const SEL a = method_getName((Method)ma), b = method_getName((Method)mb);
        if (a == sel && b != sel) return sel_getName(b);
        if (b == sel && a != sel) return sel_getName(a);
    }
    return nullptr;
}

// The framework body an exchange moved onto a guest Method, for a receiver
// whose class holds the other side of it. See displacedImplementation.
void* ObjCBridge::exchangedOriginal(const void* receiver, const void* sel_v) const {
    if (!receiver || host_exchanges_.empty()) return nullptr;
    // And an exchange's, which is the same thing done the other way: the
    // framework's body now sits on the guest's Method, and the framework's
    // Method calls the guest. A guest can swap +[NSBundle bundleWithPath:] with
    // its shim's; once the guest has died, a framework asking NSBundle for a
    // bundle reached the refused hook and was told nil. The body on the other
    // side of the exchange is the answer, when it is not itself the guest's.
    const ClassRealm* realm = static_cast<const ClassRealm*>(class_realm_);
    auto isGuestCode = [&](IMP imp) {
        return realm && realm->standing((const void*)imp);
    };
    const SEL sel = (SEL)sel_v;
    for (const auto& [ma, mb] : host_exchanges_) {
        for (int w = 0; w < 2; ++w) {
            const Method m = (Method)(w ? mb : ma);
            const Method other = (Method)(w ? ma : mb);
            if (method_getName(m) != sel) continue;
            const void* holder = methodHolder((const void*)m);
            if (!holder) continue;
            for (Class c = object_getClass((id)receiver); c; c = class_getSuperclass(c)) {
                if ((const void*)c != holder) continue;
                const IMP orig = method_getImplementation(other);
                if (orig && !isGuestCode(orig)) return (void*)orig;
                // Or this side's, when the name asked about is the guest's: a
                // refused trampoline carries the selector of the guest method
                // it was made for, and after the exchange that Method is the
                // one holding the framework's body. A guest can exchange
                // -objectForKey: and -replaceCharactersInRange:withString: with
                // twins of its own. After it died UIKit's own calls came to the
                // refused hooks and were answered nil and nothing, and a
                // label's attributed string whose characters were never
                // replaced ran its attribute runs off the end inside a
                // CoreAnimation commit -- NSMutableRLEArray out of bounds, and
                // the launcher with it.
                const IMP here = method_getImplementation(m);
                if (here && !isGuestCode(here)) return (void*)here;
            }
        }
    }
    return nullptr;
}

}  // namespace ios32

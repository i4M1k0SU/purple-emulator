// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::bindClasses(), and what a class is given as it is bound.
#if TARGET_OS_IPHONE
// What -[UIDevice uniqueIdentifier] answers: forty lowercase hex characters,
// because that is the only shape a caller of this API was ever handed and code
// of that age measures it. Hashed from identifierForVendor, so it is as stable
// as the install and is not anything the person behind it can be recognised
// by.
NSString* eraUniqueIdentifier() {
    static NSString* udid = nil;
    if (!udid) {
        uuid_t raw = {};
        [[[UIDevice currentDevice] identifierForVendor] getUUIDBytes:raw];
        unsigned char digest[CC_SHA1_DIGEST_LENGTH];
        CC_SHA1(raw, sizeof raw, digest);
        NSMutableString* hex = [NSMutableString stringWithCapacity:40];
        for (unsigned char b : digest) [hex appendFormat:@"%02x", b];
        udid = [hex copy];
        NSLog(@"ios32: -[UIDevice uniqueIdentifier] -> %@", udid);
    }
    return udid;
}

// And the method itself, on the class, because a caller of this era asks
// before it sends. Tapjoy's SDK is `respondsToSelector:@selector(
// uniqueIdentifier)` and then the send, and the answer of a system that has no
// such method is NO -- after which it lowercases nil, passes that to
// +stringWithString:, and the raise comes out of
// -application:didFinishLaunchingWithOptions:. Added only where the class has
// none, which today is everywhere.
void installEraUniqueIdentifier() {
    Class device = objc_getClass("UIDevice");
    SEL sel = sel_registerName("uniqueIdentifier");
    if (!device || class_getInstanceMethod(device, sel)) return;
    class_addMethod(device, sel,
                    imp_implementationWithBlock(^NSString*(id) { return eraUniqueIdentifier(); }),
                    "@@:");
}
#endif
}  // namespace

#if TARGET_OS_IPHONE
namespace {
// The class of the launcher's own application object, which is the one
// +[UIApplication sharedApplication] hands a guest that made none of its own:
// today a SwiftUI subclass of UIApplication, whose name is
// _TtC7SwiftUIP33_..._SwiftUIApplication, where an iPhone of iOS 9 said
// "UIApplication" (tools/devprobe, fw.device.UIApplication). Its name is told
// the guest as UIApplication's; see guestVisibleClassName. Read once, on the
// main thread, by the first session's bindClasses: the application is the
// process's and its class does not change.
std::atomic<const void*> g_hosts_application_class{nullptr};

void noteTheHostsApplicationClass() {
    if (g_hosts_application_class.load(std::memory_order_relaxed)) return;
    void (^note)(void) = ^{
        if (UIApplication* app = UIApplication.sharedApplication)
            g_hosts_application_class.store((const void*)object_getClass(app), std::memory_order_relaxed);
    };
    if ([NSThread isMainThread]) note();
    else dispatch_async(dispatch_get_main_queue(), note);
}
}  // namespace
#endif

void quietStoreKit() { installQuietStoreKit(); }

namespace {
// Off by default. See ios32PaymentsAllowed in objc_bridge.h.
std::atomic<bool> g_payments_allowed{false};
}  // namespace

bool ios32PaymentsAllowed() {
    // Read once: the environment is the process's and does not change.
    static const int forced = [] {
        const char* v = getenv("IOS32_PAYMENTS");
        return v && *v ? (strcmp(v, "0") ? 1 : 0) : -1;
    }();
    return forced >= 0 ? forced == 1 : g_payments_allowed.load(std::memory_order_relaxed);
}

void ios32SetPaymentsAllowed(bool on) { g_payments_allowed.store(on, std::memory_order_relaxed); }

namespace {
// View controllers the guest has allocated whose designated initialiser has not
// run. Process-wide rather than the bridge's, because UIKit's own initialiser is
// what takes one off and it has no bridge to ask. See
// ObjCBridge::noteFreshController.
std::mutex g_fresh_mu;
std::unordered_set<const void*> g_fresh_controllers;
std::atomic<size_t> g_fresh_count{0};

void freshControllerInitialised(const void* vc) {
    if (!g_fresh_count.load(std::memory_order_relaxed)) return;
    std::lock_guard<std::mutex> lock(g_fresh_mu);
    if (g_fresh_controllers.erase(vc)) g_fresh_count.fetch_sub(1, std::memory_order_relaxed);
}
}  // namespace

#if TARGET_OS_IPHONE
// In call_guest.mm, beside the fit it puts after a framework table view
// controller's -loadView; defined there inside the unnamed namespace that
// file closes, so declared in it here.
namespace {
static void installFrameworkLoadViewFit(void);
static void installGuestNibsUnderTheirOwnLoadView(void);
void hearTheFirstHalves();  // trampoline_helpers.mm
void tellTheGuestOfItsSplitView();

// What is under the edge of a scroll view, drawn as the rest of it is.
//
// From iOS 26 UIKit blurs and fades what a scroll view shows near an edge that
// a bar or the safe area is over, so that the bar's glass can be read against
// it. No bar of a guest's is made of glass, and a guest of these years put its
// own row of tabs and its headings at the very top of a scroll view: they came
// out as smears. Asked of each scroll view of the guest's windows, UIKit's own
// tables and text views in them too, as it comes into one (bindClasses) and as
// the window is adopted (adoptWindowOnScreen).
static void leaveEdgesAlone(UIScrollView* view) {
    if (@available(iOS 26.0, *)) {
        for (UIScrollEdgeEffect* edge in
             @[ view.topEdgeEffect, view.leftEdgeEffect, view.bottomEdgeEffect, view.rightEdgeEffect ])
            edge.hidden = YES;
    }
}

static void leaveEdgesInAlone(UIView* root) {
    if ([root isKindOfClass:UIScrollView.class]) leaveEdgesAlone((UIScrollView*)root);
    for (UIView* view in root.subviews) leaveEdgesInAlone(view);
}
// Beside it there, the answers UIKit of the guest's day gave for a few of
// its objects, and the mark on what a guest's nib makes.
static void installEraUIKitDefaults(void);
static void installGuestNibMarks(void);
// And what a controller's archive says of resizing its view from a nib,
// noted as the controller is decoded; see archivedViewResizes.
static void noteTheArchivedResize(id made, NSCoder* coder);
// A controller whose parent an app of before iOS 5 says; see said_parents.mm.
static void installSaidParents(void);
static void holdTurnedViewsAsUIKitTurnsAWindow(void);
}  // namespace
#endif

int ObjCBridge::bindClasses() {
    const char* kPrefix = "_OBJC_CLASS_$_";
    const size_t plen = strlen(kPrefix);
    int bound = 0;
#if TARGET_OS_IPHONE
    // ADBannerView, under its own name, where the process has none: before
    // the binds, so a guest's +alloc finds it, and before any nib is read,
    // which is where most banners are. See Ios32ADBannerView.
    static const bool banner_named = [] {
        if (objc_getClass("ADBannerView")) return false;
        Class named = objc_allocateClassPair([Ios32ADBannerView class], "ADBannerView", 0);
        if (!named) return false;
        objc_registerClassPair(named);
        return true;
    }();
    (void)banner_named;
    // What was in the array, when a collection is sent a view's message.
    //
    // Twice on the phone, in the same shape: -[__NSArrayI superlayer] and
    // -[__NSArrayI bounds], both raised inside _CFXNotificationPost with only
    // UIKit above them. An unrecognized selector names the class and the
    // address and nothing else, and the address is the one thing that cannot
    // be looked up afterwards -- the process is already ending. So the array
    // is described while it is still there: how many, and what the first few
    // are, which is what says whose array it is.
    //
    // A screen the guest put up without ever saying so.
    //
    // The arm in msgSend catches -presentModalViewController: and
    // -presentViewController:animated:completion: because the guest sends
    // them. A storyboard does not: UIStoryboardSegue performs the
    // presentation from inside UIKit, so nothing crosses the bridge and the
    // controller comes up as an iOS 13 page sheet -- rounded, short of the
    // top, with the screen it came from showing above it. A guest whose
    // about screen is a segue gets it that way.
    //
    // On UIViewController itself, because that is the one implementation
    // every presentation goes through, and gated on the guest owning what is
    // being presented: the launcher presents things of its own, and the share
    // sheet and the alert controller are deliberately put up on the host's
    // window by the arm above, from a presenter that is not the guest's.
    //
    // The bridge is asked for at the call, never kept from the install: this
    // is installed once for the process, and the session that installed it
    // was over by the second app, whose classes have another prefix -- its
    // storyboard screens were not the guest's to the first app's bridge.
    // What a guest gives a camera of its own -- an overlay, its controls
    // turned off -- written down as it is set, for the question below of
    // whether a camera is the host's screen; see Ios32WatchTheCamerasSetters.
    Ios32WatchTheCamerasSetters();
    holdTurnedViewsAsUIKitTurnsAWindow();
    static dispatch_once_t present_once;
    dispatch_once(&present_once, ^{
        Class vc_class = objc_getClass("UIViewController");
        // Which controllers were given a style; see Ios32PresentFullScreen.
        SEL style = @selector(setModalPresentationStyle:);
        if (Method given = vc_class ? class_getInstanceMethod(vc_class, style) : nullptr) {
            IMP const gives = method_getImplementation(given);
            method_setImplementation(
                given, imp_implementationWithBlock(^(UIViewController* self, NSInteger to) {
                    Ios32NoteTheStyleSaid(self);
                    ((void (*)(id, SEL, NSInteger))gives)(self, style, to);
                }));
        }
        SEL sel = @selector(presentViewController:animated:completion:);
        Method m = vc_class ? class_getInstanceMethod(vc_class, sel) : nullptr;
        if (!m) return;
        __block IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^(UIViewController* self,
                                                UIViewController* shown,
                                                BOOL animated,
                                                void (^done)(void)) {
            // Behind a dismissal in the dialogue window that UIKit has put
            // off: made when that is done, through here again.
            if (Ios32WaitsForADismissal(self, shown, animated, done)) return;
            // A guest's popover, put up on the bridge's own window by
            // Ios32PopoverController, stays the popover it was made as.
            if (shown && objc_getAssociatedObject(shown, &kIos32PopoverContent)) {
                ((void (*)(id, SEL, id, BOOL, id))was)(self, sel, shown, animated,
                                                       done);
                return;
            }
            ObjCBridge* bridge = ObjCBridge::live();
            // A screen of the host's (Ios32SideOf) goes up on the host's side
            // where one of the guest's controllers is presenting it -- UIKit
            // presents a document's preview, or a web page's file picker, on
            // the guest's controller without a send of the guest's -- and is
            // never given what a presentation of the guest's own is given
            // below: the full screen, the safe area taken back, a portrait
            // view turned on its side. A guest's subclass of a picker answers
            // guestOwnsController, and the arm in msgSend has already moved
            // the ones the guest sent: those come here from the dialogue
            // window's controller, already marked as moved. Which controller
            // is the guest's is its window's to say: the launcher presents
            // screens of the host's of its own, from windows of its own, and
            // those go on as they did.
            if (shown && bridge && Ios32HostScreensWanted() &&
                Ios32SideOf(object_getClass(shown), shown) != kIos32TheGuestsOwn) {
                UIViewController* from = nil;
                UIWindow* window = self.viewIfLoaded.window;
                const auto& guests = bridge->guestWindows();
                UIViewController* host = nil;
                if (window && !bridge->isShutDown() && !bridge->isDead() &&
                    std::find(guests.begin(), guests.end(), (void*)window) != guests.end() &&
                    (host = Ios32HostPresenter()) != nil) {
                    Ios32MoveFromTheGuest(shown, self, host,
                                          "the hook on -presentViewController:animated:completion:");
                    from = host;
                } else if (objc_getAssociatedObject(shown, &kIos32MovedFrom)) {
                    from = self;
                }
                if (from) {
                    ((void (*)(id, SEL, id, BOOL, id))was)(from, sel, shown, animated, done);
                    // Put off behind a dismissal under way in the dialogue
                    // window, as one may be in the guest's; see
                    // noteWaitingPresentation.
                    if (!shown.presentingViewController)
                        bridge->noteWaitingPresentation((void*)shown, (void*)from);
                    return;
                }
            }
            if (shown && bridge &&
                (bridge->guestOwnsController(shown) || Ios32GuestPresentsAPlainOne(shown))) {
                // Before the call: the style is read as the presentation
                // begins, so setting it afterwards is setting it too late.
                Ios32PresentFullScreen(shown);
                // And marked as a presentation of the guest's, for the
                // orientation check UIKit makes inside the call; see
                // Ios32StandsAsItIs.
                Ios32MarkGuestPresented(shown, self,
                                        "the hook on -presentViewController:animated:completion:");
                // And which way up the app is shown with it, as UIKit before
                // iOS 6 settled that first.
                if (g_page_hook && !self.presentedViewController)
                    g_page_hook((void*)shown, (void*)self, true);
                ((void (*)(id, SEL, id, BOOL, id))was)(self, sel, shown, animated,
                                                       done);
                // Not made yet when UIKit has put it off until a transition
                // under way is done; see noteWaitingPresentation.
                if (!shown.presentingViewController)
                    bridge->noteWaitingPresentation((void*)shown, (void*)self);
                bridge->settleGuestPresentation((void*)shown);
                bridge->finishTransition((void*)shown, true, animated);
                return;
            }
            ((void (*)(id, SEL, id, BOOL, id))was)(self, sel, shown, animated, done);
        });
        method_setImplementation(m, now);
    });

    // A dismissal, by either of UIViewController's two methods, of a screen
    // the guest presented over a view whose shape is kept: the view is
    // looked at again once the screen is gone, and a quarter turn of the
    // guest's that UIKit returned it without is put back. See
    // Ios32WatchPresentersTurn. On UIViewController itself and once for the
    // process, like the presentation above; both selectors, because nothing
    // says the deprecated one goes on through the newer by a message this
    // can see. A dismissal watched twice is watched once.
    //
    // And a dismissal of a guest's controller that has nothing presented,
    // while a screen of the host's it presented is up on the host's side, is
    // that screen's: see Ios32DismissalGoesTo, which says where it goes.
    static dispatch_once_t dismiss_once;
    dispatch_once(&dismiss_once, ^{
        Class vc_class = objc_getClass("UIViewController");
        SEL sel = @selector(dismissViewControllerAnimated:completion:);
        Method m = vc_class ? class_getInstanceMethod(vc_class, sel) : nullptr;
        if (m) {
            __block IMP was = method_getImplementation(m);
            IMP now = imp_implementationWithBlock(^(UIViewController* self, BOOL animated,
                                                    void (^done)(void)) {
                UIViewController* to = Ios32DismissalGoesTo(self);
                Ios32WatchPresentersTurn(to);
                UIViewController* going = to.presentedViewController ?: to;
                if (!Ios32NoteADismissal(to, &done)) return;
                ((void (*)(id, SEL, BOOL, id))was)(to, sel, animated, done);
                if (ObjCBridge* bridge = ObjCBridge::live()) {
                    bridge->finishTransition((void*)going, false, animated);
                    if (g_page_hook) g_page_hook((void*)going, (void*)to, false);
                }
            });
            method_setImplementation(m, now);
        }
        SEL old_sel = sel_registerName("dismissModalViewControllerAnimated:");
        Method old_m = vc_class ? class_getInstanceMethod(vc_class, old_sel) : nullptr;
        if (old_m) {
            __block IMP old_was = method_getImplementation(old_m);
            IMP old_now = imp_implementationWithBlock(^(UIViewController* self, BOOL animated) {
                UIViewController* to = Ios32DismissalGoesTo(self);
                Ios32WatchPresentersTurn(to);
                UIViewController* going = to.presentedViewController ?: to;
                ((void (*)(id, SEL, BOOL))old_was)(to, old_sel, animated);
                if (ObjCBridge* bridge = ObjCBridge::live()) {
                    bridge->finishTransition((void*)going, false, animated);
                    if (g_page_hook) g_page_hook((void*)going, (void*)to, false);
                }
            });
            method_setImplementation(old_m, old_now);
        }
    });

    // -shouldAutorotate, for a controller the guest presented whose
    // orientations have none in common with the launcher's: NO, so that it is
    // shown as things are instead of raised for. See Ios32StandsAsItIs. On
    // UIViewController itself, which is where a class that does not answer
    // the question for itself is asked, and installed once for the process
    // like the presentation above.
    static dispatch_once_t no_turn_once;
    dispatch_once(&no_turn_once, ^{
        Class vc_class = objc_getClass("UIViewController");
        SEL sel = @selector(shouldAutorotate);
        Method m = vc_class ? class_getInstanceMethod(vc_class, sel) : nullptr;
        if (!m) return;
        __block IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^BOOL(UIViewController* self) {
            if (Ios32StandsAsItIs(self)) return NO;
            return ((BOOL (*)(id, SEL))was)(self, sel);
        });
        method_setImplementation(m, now);
    });

    // -[NSXMLParser parse] from inside another parse on the same thread, which
    // the era's parser allowed and today's raises "NSXMLParser does not
    // support reentrant parsing". A guest that loads each scene's XML from a
    // delegate callback of the XML that names it loses every scene after the
    // first.
    // The test is one entry in the thread's dictionary, set for the length of
    // a parse; a nested parse is run with it put aside and then puts it back,
    // which leaves both parsers' callbacks as they were (measured: the outer
    // parse goes on and finishes after the inner one has).
    // MediaPlayer's two UIViewController methods, for the controller that
    // stands in for its MPMoviePlayerViewController. Theirs were written for
    // their own class; this one is put up full screen, which every modal on the
    // phone of the day was, and marked so that it takes itself down when the
    // film ends -- the half of this call's contract that lives in the
    // controller. Anything else is passed to MediaPlayer as before.
    // A controller is initialised when one of UIViewController's designated
    // initialisers has run, however the guest reached it: its own -init may
    // call [super init], or not at all. See noteFreshController. One decoded
    // also has what its archive says of resizing its view from a nib noted;
    // see archivedViewResizes.
    static dispatch_once_t fresh_once;
    dispatch_once(&fresh_once, ^{
        Class vcc = [UIViewController class];
        SEL by_nib = @selector(initWithNibName:bundle:);
        Method nm = class_getInstanceMethod(vcc, by_nib);
        if (nm) {
            __block IMP was = method_getImplementation(nm);
            method_setImplementation(nm, imp_implementationWithBlock(^id(id self, id nib, id bundle) {
                freshControllerInitialised((__bridge const void*)self);
                return ((id(*)(id, SEL, id, id))was)(self, by_nib, nib, bundle);
            }));
        }
        SEL by_coder = @selector(initWithCoder:);
        Method cm = class_getInstanceMethod(vcc, by_coder);
        if (cm) {
            __block IMP was = method_getImplementation(cm);
            method_setImplementation(cm, imp_implementationWithBlock(^id(id self, id coder) {
                freshControllerInitialised((__bridge const void*)self);
                id made = ((id(*)(id, SEL, id))was)(self, by_coder, coder);
                noteTheArchivedResize(made, (NSCoder*)coder);
                return made;
            }));
        }
    });

    // A navigation controller made with -initWithRootViewController:. The
    // era's UIKit made it through the designated initialiser -- [self
    // initWithNibName:nil bundle:nil], then the root pushed -- and today's
    // goes around it, so a subclass that sets itself up in its own
    // -initWithNibName:bundle: is never set up. Such a subclass can note there
    // whether it is on a phone; left unset, its first-run screens were looked
    // for in the iPad bundle the iPhone app does not ship, and came up empty.
    // Only for a class the guest made that overrides it -- found by the live
    // bridge, never one captured here, because this outlives the session -- and
    // today's path for the rest.
    static dispatch_once_t nav_root_once;
    dispatch_once(&nav_root_once, ^{
        Class ncc = [UINavigationController class];
        SEL by_root = @selector(initWithRootViewController:);
        SEL by_nib = @selector(initWithNibName:bundle:);
        Method m = class_getInstanceMethod(ncc, by_root);
        if (!m) return;
        __block IMP was = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^id(id self, UIViewController* root) {
            bool overrides = false;
            if (ObjCBridge* b = ObjCBridge::live()) {
                for (Class k = object_getClass(self); k && k != ncc && !overrides;
                     k = class_getSuperclass(k)) {
                    if (!b->synthesised_classes_.count((const void*)k)) continue;
                    overrides = class_getMethodImplementation(k, by_nib) !=
                                class_getMethodImplementation(class_getSuperclass(k), by_nib);
                }
            }
            if (!overrides) return ((id(*)(id, SEL, id))was)(self, by_root, root);
            id made = ((id(*)(id, SEL, id, id))objc_msgSend)(self, by_nib, nil, nil);
            if (made && root) [(UINavigationController*)made pushViewController:root animated:NO];
            return made;
        }));
    });

    // A view the guest gives a second controller. The era's UIKit let the last
    // controller have it -- the view's own pointer to its controller was
    // overwritten and the first controller kept its view as it was -- and
    // today's raises instead: "A view can only be associated with at most one
    // view controller at a time!". A main nib that connects its GL view to the
    // view outlet of two controllers never finishes loading. The view's pointer
    // is cleared first, which is the old overwrite in two steps. This is the
    // one place it is done: the guest's own -setView: reaches it as a nib's
    // connection does.
    //
    // The pointer is UIView's _viewDelegate, which the SDK does not declare,
    // and nothing published clears it but the first controller's
    // -setView:nil, which takes the view from that controller -- the era's
    // left it there. Measured on Mac Catalyst 26.7
    // (check_a_view_for_a_second_controller_is_let_go_by_the_setter_alone):
    // UIKit's own setter raises UIViewControllerHierarchyInconsistency for the
    // second controller; after the first's -setView:nil it does not, and the
    // first no longer has the view; with this, there is no raise, the first
    // keeps its view and the second is the view's next responder. Reading the
    // pointer through UIView's -nextResponder instead would leave the write,
    // so it is read where it is written. Every runtime looked at has the
    // ivar: iOS 16.4's UIKitCore has its offset among its symbols, Mac
    // Catalyst 26.7's UIView lists it, and iOS 27.3's shared cache has the
    // name.
    static dispatch_once_t shared_view_once;
    dispatch_once(&shared_view_once, ^{
        Class vcc = [UIViewController class];
        SEL set_view = @selector(setView:);
        Method m = class_getInstanceMethod(vcc, set_view);
        Ivar owner_ivar = class_getInstanceVariable([UIView class], "_viewDelegate");
        if (!m || !owner_ivar) return;
        __block IMP was = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id self, UIView* view) {
            bool anothers = false;
            if (view) {
                id owner = object_getIvar(view, owner_ivar);
                anothers = owner && owner != self;
                // One given a view it has already is given nothing: the view
                // stays the later one's, as on an iPhone 5
                // (tools/devprobe/cases/fw_shared_view.m).
                if (owner && owner != self && ((UIViewController*)self).viewIfLoaded != view) {
                    static int said = 0;
                    if (said++ < 3) {
                        NSLog(@"ios32: a %s was given the view of a %s; the view goes to "
                              @"the later one, as it did",
                              object_getClassName(self), object_getClassName(owner));
                    }
                    object_setIvar(view, owner_ivar, nil);
                    if (ObjCBridge* const b = view.window && [NSThread isMainThread] ? live() : nullptr)
                        b->aLaterControllerHasItsView((const void*)owner, (const void*)self);
                }
            }
            const bool its_own = !view || ((UIViewController*)self).viewIfLoaded == view;
            ((void (*)(id, SEL, id))was)(self, set_view, view);
            if (its_own || ![NSThread isMainThread]) return;
            if (ObjCBridge* const b = live()) b->aControllerIsGivenAView((void*)self, (void*)view, anothers);
        }));
    });

    // A scroll view that comes into a window of the guest's later on: its
    // edges are left as they are drawn. See leaveEdgesAlone.
    static dispatch_once_t scroll_edge_once;
    dispatch_once(&scroll_edge_once, ^{
        if (@available(iOS 26.0, *)) {
            Class scroll = UIScrollView.class;
            const SEL moved = @selector(didMoveToWindow);
            Method m = class_getInstanceMethod(scroll, moved);
            const IMP was = method_getImplementation(m);
            const IMP now = imp_implementationWithBlock(^(UIScrollView* self) {
                ((void (*)(id, SEL))was)(self, moved);
                ObjCBridge* const b = live();
                if (!b || !self.window) return;
                const auto& windows = b->guestWindows();
                if (std::find(windows.begin(), windows.end(), (void*)self.window) != windows.end())
                    leaveEdgesAlone(self);
            });
            if (!class_addMethod(scroll, moved, now, method_getTypeEncoding(m))) method_setImplementation(m, now);
        }
    });

    // A table view controller of the guest's, of the framework's own class or
    // of one of the guest's whose -loadView calls [super loadView], its table
    // made by UIKit's -loadView with no size: given the era's application
    // frame's, as a guest subclass's with no -loadView is. See
    // fitAFrameworkControllersMadeView.
    installFrameworkLoadViewFit();
    installGuestNibsUnderTheirOwnLoadView();
    hearTheFirstHalves();
    tellTheGuestOfItsSplitView();

    // A date picker of the guest's with the era's wheels, a table with the
    // era's estimated heights, a text view's font once it has text, a bar the
    // told screen's width, the proximity sensor the guest turned on, the
    // fixed coordinate space's conversions and the guest's controllers kept
    // out of iOS 27.1's vertical bar; and what a nib of the guest's makes, marked
    // as the guest's; and the launcher's application, named as UIApplication
    // to the guest. See installEraUIKitDefaults.
    observeAppLifecycle();
    hearTheKeyboard();
    installGuestNibMarks();
    installEraUIKitDefaults();
    installSaidParents();
    noteTheHostsApplicationClass();

    // A tab bar that a tab bar controller manages, given another delegate.
    // Interface Builder of the first SDKs let the bar inside a
    // UITabBarController be wired to anything, and a main nib may connect its
    // delegate outlet to the application's delegate -- an object that
    // implements nothing of UITabBarDelegate. iPhone OS 2 made the connection
    // and the tabs went on working. Today's UIKit raises
    // NSInternalInconsistencyException, "Changing the delegate of a tab bar
    // managed by a tab bar controller is not allowed.", out of the nib's
    // connections, the main nib never finishes loading and the app never
    // launches.
    //
    // The connection is refused quietly instead: the raise is caught, the bar
    // keeps whatever delegate it had, and the nib goes on to its next
    // connection.
    //
    // Which raise that is, is read off the raise. The first version of this
    // asked the bar: it caught only where the bar's delegate was a
    // UITabBarController at that moment, and it did not take -- the main nib
    // still raised, and the line this logs was never written. What the bar's
    // delegate is while a nib is being connected is UIKit's business and
    // changes with it, and UIKit decides "managed" from a flag of its own, not
    // from the delegate. The exception says it in words: its name is
    // NSInternalInconsistencyException and its reason names the tab bar
    // controller that manages the bar. That, and a new delegate that is not
    // itself a tab bar controller -- one of those UIKit sets for itself and
    // may refuse for itself -- is the whole test. Anything else the setter
    // raises is raised on, and what was seen is said once either way.
    //
    // In two places, because the setter is not always reached by sending it.
    // On the setter: UITabBar's own, where the raise is, whatever class below
    // it was sent to. The subclasses with a setter of their own were looked
    // for once too, by reading every class of the process -- a second of a
    // launch on an iPad that had not read them yet -- and there are none:
    // UITabBar has no loaded subclass at all with every public framework of
    // iPadOS 16.7 and iOS 27.3 open. And on key-value coding's way to it,
    // -setValue:forKey:, which is how a nib's outlet connection sets the
    // delegate: Foundation keeps the setter it found for a class and a key,
    // and where a bar's delegate was set by key before the setter was
    // replaced, the connection goes on to UITabBar's own setter and raises
    // past it (measured on Mac Catalyst's UIKit).
    static dispatch_once_t tab_bar_delegate_once;
    dispatch_once(&tab_bar_delegate_once, ^{
        Class bar = objc_getClass("UITabBar");
        Class controller = objc_getClass("UITabBarController");
        SEL set_delegate = @selector(setDelegate:);
        if (!bar || !controller || !class_getInstanceMethod(bar, set_delegate)) return;
        // The raise this is about, whoever raised it and whatever the bar's
        // delegate is. UIKit's own assertion: an NSException of Foundation's
        // class, raised by UITabBar's setter with strings of its own. What
        // reaches these @catch blocks may instead be the guest's -- a class of
        // its own below UITabBar has a -setDelegate: of its own, and a guest's
        // delegate runs its own code inside the connection -- and a guest's
        // exception class may answer -name and -reason with its own code. So
        // they are asked only where NSException's own methods answer them and
        // the strings are a framework's, the name compared as the same
        // constant first and the reason searched with -rangeOfString:options:
        // alone (frameworkExceptionIs, frameworkExceptionSays), and an
        // exception they may not be asked is not this raise: it is raised on,
        // which is what this does with every raise it does not recognise. The
        // kind is the class chain's, not -isKindOfClass:'s. See
        // framework_object.h.
        BOOL (^refusal)(id) = ^BOOL(id raised) {
            return ios32::frameworkExceptionIs(raised, @selector(name),
                                               NSInternalInconsistencyException) &&
                   ios32::frameworkExceptionSays(raised, @selector(reason),
                                                 @"tab bar controller", NSCaseInsensitiveSearch);
        };
        // Once for the refusal and once for anything else, with all of what
        // the first version could not see.
        void (^said)(const char*, NSException*, id, id, BOOL) =
            ^(const char* where, NSException* e, id self, id delegate, BOOL kept) {
                static int kept_said = 0, other_said = 0;
                if ((kept ? kept_said : other_said)++ >= 1) return;
                // The delegate it had, asked only of a bar whose -delegate is
                // still UITabBar's: the bar may be a class of the guest's with
                // its own, and this is a log line's question. The raise named
                // through the rule.
                id had = nil;
                const bool asked =
                    ios32::frameworkMethodsOfKind(self, bar, {@selector(delegate)});
                @try {
                    if (asked) had = [self delegate];
                } @catch (id) {
                }
                NSLog(@"ios32: %s of a %s raised %@ setting a %s for a delegate "
                      @"where it had %s%s; %s",
                      where, self ? object_getClassName(self) : "nil",
                      ios32::exceptionNameAndReasonForTheLog(e),
                      delegate ? object_getClassName(delegate) : "nil",
                      !asked ? "(not asked)" : had ? "a " : "",
                      !asked ? "" : had ? object_getClassName(had) : "nil",
                      kept ? "the bar keeps the delegate it had, as a tab bar its "
                             "controller manages"
                           : "raised on");
            };
        SEL set_value = @selector(setValue:forKey:);
        using Set = void (*)(id, SEL, id);
        if (Method m = class_getInstanceMethod(bar, set_delegate)) {
            const Set was = reinterpret_cast<Set>(method_getImplementation(m));
            IMP refused = imp_implementationWithBlock(^(id self, id delegate) {
                @try {
                    was(self, set_delegate, delegate);
                } @catch (NSException* e) {
                    const BOOL kept =
                        refusal(e) && !ios32::objectOfKind(delegate, controller);
                    said("-setDelegate:", e, self, delegate, kept);
                    if (!kept) @throw;
                }
            });
            // Replaced on UITabBar itself, whichever class the method was
            // found on.
            class_replaceMethod(bar, set_delegate, refused, method_getTypeEncoding(m));
        }
        // And the setter by key, a nib's connection's way to it, for the key
        // "delegate" alone. The bar is the receiver; the key is asked only
        // where it is a framework's string, and the new delegate -- usually
        // the guest's object -- by its class chain.
        using SetValue = void (*)(id, SEL, id, NSString*);
        if (Method m = class_getInstanceMethod(bar, set_value)) {
            const SetValue was = reinterpret_cast<SetValue>(method_getImplementation(m));
            IMP refused = imp_implementationWithBlock(^(id self, id value, NSString* key) {
                @try {
                    was(self, set_value, value, key);
                } @catch (NSException* e) {
                    const BOOL kept = refusal(e) &&
                                      ios32::frameworkObjectToAsk(key, [NSString class],
                                                                  {@selector(isEqualToString:)}) &&
                                      [key isEqualToString:@"delegate"] &&
                                      !ios32::objectOfKind(value, controller);
                    if (refusal(e)) said("-setValue:forKey:", e, self, value, kept);
                    if (!kept) @throw;
                }
            });
            class_replaceMethod(bar, set_value, refused, method_getTypeEncoding(m));
        }
    });

    // A table's section index measured before the table has a height.
    //
    // A table answers -sectionIndexTitlesForTableView: with four one-character
    // titles, and UIKit sizes the index while a navigation transition is still
    // setting the table's frame. Today's UITableViewIndex works out that no
    // title fits, then reads the first of none -- -[__NSArrayM objectAtIndex:]
    // on an empty array, raised out of a CoreAnimation commit with nothing to
    // catch it -- and the launcher went. iOS 4 measured the same index without
    // raising. A raise there now means "no room for an index yet": it is
    // measured as nothing, and the next pass, with a height, draws it.
    //
    // Where it raises, read from the simulator runtimes' UIKitCore and
    // measured on Mac Catalyst 26.7: -sizeThatFits: measures the titles
    // through -_displayTitles, which, where the index's height over the
    // number of titles is less than the least line spacing, drops the titles
    // that are a bullet (U+2022) and reads -objectAtIndex:0 of what is left.
    // Mac Catalyst raised so for titles that were all bullets at heights of 0
    // and -10, and not at 200, nor for four letters or for no titles at any of
    // the three. The code of iOS 16.4's raises for no titles too at a height
    // of 0 or less, which iOS 27.3's answers before it measures. -setTitles:
    // measures the same way.
    //
    // UITableViewIndex is not in the SDK. A published call could keep the
    // index from being measured while the table has no height -- the table's
    // sectionIndexMinimumDisplayRowCount raised, or the guest's titles
    // answered as nil until there is room, then -reloadSectionIndexTitles --
    // but that leaves the index out rather than measuring it as nothing, and
    // neither was shown to keep UIKit from the raise the guest met: without a
    // window it did not come for heights of 0 to 480, 1, 4 or 26 titles,
    // plain and grouped, a phone's idiom or the Mac's.
    //
    // Its -layoutSubviews is wrapped the same way where the class has one of
    // its own. None of those read has -- not iOS 16.4's, not 27.3's, not Mac
    // Catalyst 26.7's, and the UIKit accessibility bundle of neither runtime
    // gives it one -- so there that wrap reaches nothing; it stays for the
    // versions between, which were not read, where it costs nothing either.
    static dispatch_once_t table_index_once;
    dispatch_once(&table_index_once, ^{
        Class idx = objc_getClass("UITableViewIndex");
        if (!idx) return;
        // Only the class's own: an inherited Method is UIView's, and setting
        // its implementation would change every view in the process.
        auto own = [&](SEL sel) -> Method {
            Method m = class_getInstanceMethod(idx, sel);
            return m && m != class_getInstanceMethod(class_getSuperclass(idx), sel) ? m : nullptr;
        };
        if (Method m = own(@selector(sizeThatFits:))) {
            __block IMP was = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^CGSize(UIView* self, CGSize fit) {
                @try {
                    return ((CGSize (*)(id, SEL, CGSize))was)(self, @selector(sizeThatFits:), fit);
                } @catch (NSException* e) {
                    static int said = 0;
                    if (said++ < 2)
                        NSLog(@"ios32: a table's section index could not be measured (%@); "
                              @"it is nothing until the table has room",
                              ios32::exceptionForTheLog(e));
                    return CGSizeZero;
                }
            }));
        }
        if (Method m = own(@selector(layoutSubviews))) {
            __block IMP was = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^(UIView* self) {
                @try {
                    ((void (*)(id, SEL))was)(self, @selector(layoutSubviews));
                } @catch (NSException*) {
                }
            }));
        }
    });

    // A controller asked what only a view answers.
    //
    // An app of this era moved a view's layer under a plain CALayer of its own
    // and made its controller that layer's delegate: a menu controller's
    // -viewDidLoad gives each button and image a layer of its own to animate,
    // delegated to self, and adds the button's layer to it. Today's UIKit reads
    // a view's superview through the layer tree for its safe area, finds the
    // controller there, and sends it -bounds; nothing answered, and the raise
    // ended the app at the first touch. What it is standing in for is the
    // controller's own view, so a selector that UIView has and UIViewController
    // does not goes there.
    static dispatch_once_t controller_as_view_once;
    dispatch_once(&controller_as_view_once, ^{
        Class vcc = [UIViewController class];
        SEL fwd = @selector(forwardingTargetForSelector:);
        Method had = class_getInstanceMethod(vcc, fwd);
        __block IMP was = had ? method_getImplementation(had) : nullptr;
        IMP now = imp_implementationWithBlock(^id(UIViewController* self, SEL asked) {
            if (asked && self.isViewLoaded &&
                [UIView instancesRespondToSelector:asked] &&
                ![UIViewController instancesRespondToSelector:asked]) {
                static int said = 0;
                if (said++ < 4)
                    NSLog(@"ios32: a %s was sent -%s, which is its view's; the view "
                          @"answers", object_getClassName(self), sel_getName(asked));
                return self.view;
            }
            return was ? ((id (*)(id, SEL, SEL))was)(self, fwd, asked) : nil;
        });
        // Added to UIViewController itself when it only inherits NSObject's,
        // so that NSObject's stays what every other class gets.
        if (!class_addMethod(vcc, fwd, now, "@@::")) method_setImplementation(had, now);
    });

    static dispatch_once_t movie_once;
    dispatch_once(&movie_once, ^{
        // Opens MediaPlayer, so that the methods are there to be replaced.
        (void)Ios32MovieNotification("MPMoviePlayerPlaybackDidFinishNotification");
        // A window whose transform is set has the films in it laid out again,
        // by the turn it has now; see Ios32MovieHolders. On UIWindow itself,
        // added where it only inherits UIView's, so that UIView's stays what
        // every other view gets: a window's turn is set a few times in a
        // session, a view's on every frame of an animation. And a window that
        // the guest turns is given that turn over the fit it has; see
        // Ios32WindowTurn.
        {
            Class wc = [UIWindow class];
            SEL turn = @selector(setTransform:);
            Method had = class_getInstanceMethod(wc, turn);
            IMP twas = had ? method_getImplementation(had) : nullptr;
            IMP tnow = imp_implementationWithBlock(^(UIWindow* self, CGAffineTransform t) {
                ((void (*)(id, SEL, CGAffineTransform))twas)(
                    self, turn, Ios32WindowTurn(self, t));
                Ios32LayFilmsOutAgain(self);
            });
            if (twas && !class_addMethod(wc, turn, tnow, method_getTypeEncoding(had)))
                method_setImplementation(had, tnow);
        }
        Class vcc = [UIViewController class];
        SEL present = sel_registerName("presentMoviePlayerViewControllerAnimated:");
        SEL dismiss = sel_registerName("dismissMoviePlayerViewControllerAnimated");
        Method pm = class_getInstanceMethod(vcc, present);
        __block IMP pwas = pm ? method_getImplementation(pm) : nullptr;
        IMP pnow = imp_implementationWithBlock(^(UIViewController* self, id movie) {
            // A controller handed to itself: [film
            // presentMoviePlayerViewControllerAnimated:film]. A guest can do
            // that with its film controller, then add the controller's view
            // to its window on the next lines and wait for the film's end.
            // MediaPlayer of its years made an ordinary modal presentation of
            // the call and nothing was raised for a controller presenting
            // itself -- the guest's film played, from the view it placed.
            // Today's UIKit raises ("Application tried to present modal view
            // controller on itself"), the lines after the call never ran, and
            // the screen stayed black. Nothing is presented and nothing is
            // marked as presented: the film is one the guest places itself,
            // which starts as its view reaches a window and is not taken
            // down from here when it ends.
            if (movie == self) {
                static int said = 0;
                if (said++ < 3)
                    NSLog(@"ios32: a %s asked to present itself as a film; nothing is "
                          @"presented, as nothing was raised for it then",
                          object_getClassName(self));
                return;
            }
            if ([movie isKindOfClass:[Ios32MoviePlayerViewController class]]) {
                Ios32MoviePlayerViewController* m = movie;
                // Not a film that has already played out. A controller of
                // this era that presented one was gone by the time the next
                // film loaded; today UIKit holds it (a retain count of 15 has
                // been seen as the guest let it go), so it is still observing every
                // player with object:nil, and the next film's load put the
                // finished one back up over the guest -- the new presentation
                // was refused and the new film never played.
                if ([[m moviePlayer] ios32Ended]) {
                    static int said = 0;
                    if (said++ < 3)
                        NSLog(@"ios32: a %s asked to present a film that has already "
                              @"ended; left down", object_getClassName(self));
                    return;
                }
                m->ios32_presentedForMovie = YES;
                // What the guest adds to its window after this line stays
                // above the film; see -ios32PresentingOverWindow:.
                [m ios32PresentingOverWindow:self.viewIfLoaded.window];
                m.modalPresentationStyle = UIModalPresentationFullScreen;
                [self presentViewController:m animated:YES completion:nil];
                return;
            }
            if (pwas) ((void (*)(id, SEL, id))pwas)(self, present, movie);
        });
        if (pm) method_setImplementation(pm, pnow);
        else class_addMethod(vcc, present, pnow, "v@:@");
        Method dm = class_getInstanceMethod(vcc, dismiss);
        __block IMP dwas = dm ? method_getImplementation(dm) : nullptr;
        IMP dnow = imp_implementationWithBlock(^(UIViewController* self) {
            UIViewController* shown = self.presentedViewController;
            if ([shown isKindOfClass:[Ios32MoviePlayerViewController class]]) {
                ((Ios32MoviePlayerViewController*)shown)->ios32_presentedForMovie = NO;
                [self dismissViewControllerAnimated:YES completion:nil];
                return;
            }
            if (dwas) ((void (*)(id, SEL))dwas)(self, dismiss);
        });
        if (dm) method_setImplementation(dm, dnow);
        else class_addMethod(vcc, dismiss, dnow, "v@:");
    });

    // -[NSXMLParser parse] inside another parse, which the note further up
    // this function describes. The entry's key, __CurrentNSXMLParser, is not
    // in the SDK, and no published call lets a second parse begin on the
    // thread. The entry's value is the parser (measured on macOS 26), so it
    // could be found by that instead; but that would take only the name out
    // of the binary and leave Foundation's own entry taken out and put back
    // as now, so the key stays where it can be seen. Running the inner parse
    // on a thread of its own, whose dictionary has no entry, does not fit the
    // bridge: the guest's delegate would be called on another host thread
    // under a callback context's identity, while the thread that sent -parse
    // waits holding the turn and whatever guest mutexes the outer callback
    // took, so an inner callback that takes one of those waits for ever; and
    // a parse sent on the main thread would wait while a callback's UIKit
    // call hops to it.
    static dispatch_once_t xml_once;
    dispatch_once(&xml_once, ^{
        Class parser = objc_getClass("NSXMLParser");
        Method m = parser ? class_getInstanceMethod(parser, @selector(parse)) : nullptr;
        if (!m) return;
        __block IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^BOOL(NSXMLParser* self) {
            static NSString* const kCurrent = @"__CurrentNSXMLParser";
            NSMutableDictionary* td = [NSThread currentThread].threadDictionary;
            id outer = [[td objectForKey:kCurrent] retain];
            if (outer) [td removeObjectForKey:kCurrent];
            const BOOL ok = ((BOOL (*)(id, SEL))was)(self, @selector(parse));
            if (outer) {
                [td setObject:outer forKey:kCurrent];
                [outer release];
            }
            return ok;
        });
        method_setImplementation(m, now);
    });

    // Meant for NSArray alone, and reached by every class: NSArray has no
    // -doesNotRecognizeSelector: of its own, so the Method found on it is
    // NSObject's. What keeps that from changing every other class's raise is
    // the test at the end of the block, which raises wherever a return would
    // not have been survived anyway.
    static dispatch_once_t array_once;
    dispatch_once(&array_once, ^{
        Class arr = objc_getClass("NSArray");
        Method m = arr ? class_getInstanceMethod(
                             arr, @selector(doesNotRecognizeSelector:))
                       : nullptr;
        if (!m) return;
        __block IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^(id self, SEL missing) {
            // Once, not again from inside itself.
            //
            // The receiver is already the wrong object, and this block asks
            // it two things -- count, and an enumeration -- to say what it
            // holds. When the receiver does not answer those either, each
            // one comes back here through the same forwarding, and with the
            // raise gone (see below) nothing stopped it: the phone died of a
            // stack overflow in snprintf, this block twelve hundred frames
            // deep, each level asking the receiver for its count. A level
            // that finds itself already inside this block says nothing and
            // returns, which is the zero answer the outer level wanted.
            static thread_local bool inside = false;
            if (inside) return;
            inside = true;
            struct Out { ~Out() { inside = false; } } out;
            NSMutableString* had = [NSMutableString string];
            // Asked only of something whose class chain really is an array.
            // The method lives on NSArray, so dispatch found the receiver
            // there -- but a dead object's memory can carry an isa that still
            // resolves, and a read of it is the crash this is here to avoid.
            // object_getClass reads the same word the runtime just did to
            // get here, and no further.
            //
            // And only of a framework's object whose -count and enumeration
            // are the framework's. Every object in the process arrives here
            // (see below), the guest's among them, and this is a log's
            // question: a guest's class below NSArray would answer it with the
            // guest's code, and one with no -count of its own makes Foundation
            // raise "only defined for abstract class". See framework_object.h.
            Class cls = object_getClass(self);
            const bool framework = ios32::frameworkObjectToAsk(self, [NSObject class], {});
            const bool array =
                framework && ios32::frameworkObjectToAsk(
                                 self, [NSObject class],
                                 {@selector(count),
                                  @selector(countByEnumeratingWithState:objects:count:)});
            // NSArray does not declare -doesNotRecognizeSelector: of its own,
            // so the method replaced above is NSObject's and every object in
            // the process arrives here, not only arrays. Saying "an array" of
            // an NSDecimalNumber sent -length sent a triage looking for an
            // array that was never there; the class says what it was.
            const bool listed = classDescendsFrom((__bridge const void*)cls, arr);
            if (!framework) {
                [had appendFormat:@"(a %s, not asked what it holds)", object_getClassName(self)];
            } else if (!array) {
                [had appendString:@"(not readable as an array)"];
            } else @try {
                NSArray* a = (NSArray*)self;
                [had appendFormat:@"%lu:", (unsigned long)a.count];
                NSUInteger n = 0;
                for (id one in a) {
                    [had appendFormat:@" %s", object_getClassName(one)];
                    if (++n >= 6) { [had appendString:@" ..."]; break; }
                }
            } @catch (NSException* e) {
                [had appendFormat:@" (could not be read: %@)", ios32::exceptionForTheLog(e)];
            }
            // And who asked, because the class and the contents say what the
            // array is and not one word about how it got where a layer
            // belongs. The crash report has these frames as an image and an
            // offset; here the public ones still have their names.
            void* frames[24];
            const int n = backtrace(frames, 24);
            char** names = backtrace_symbols(frames, n);
            if (listed) {
                NSLog(@"ios32: an array was sent -%s, which is a view's or a "
                      @"layer's. It holds %@. The send is answered zero rather "
                      @"than raised: the receiver is already the wrong object",
                      sel_getName(missing), had);
            } else {
                NSLog(@"ios32: -[%s %s] is not recognized", class_getName(cls),
                      sel_getName(missing));
            }
            for (int i = 0; names && i < n && i < 20; ++i) {
                NSLog(@"ios32:   asked from %s", names[i]);
            }
            free(names);
            // And not raised.
            //
            // This is reached with the receiver already wrong: UIKit's event
            // queue asked something for its CAContext and what answered was
            // an array holding a FramePacing command buffer -- the memory of
            // an object that has gone, handed out again. The original
            // doesNotRecognizeSelector: reads the receiver's class to build
            // its message, and on that receiver that read is the crash: three
            // reports on the phone and one on the simulator, all of them
            // objc_opt_class or objc_retain under __processEventQueue.
            //
            // Returning instead lets __forwarding__ answer the sender zero,
            // which for -_identifierOfCAContext means "no context" and costs
            // one touch. The line above is the whole of what the raise was
            // ever worth here, and it has already been said.
            //
            // But only where __forwarding__ has somewhere to go afterwards. On
            // its last path -- no signature, the point of no return -- the
            // instruction after its call is a brk, and a return is SIGTRAP:
            // four guests ended "signal 5 in ___forwarding___" straight after
            // the line above, where the raise would have reached the bridge's
            // @try and cost the guest one send. So that path raises as it
            // always did; the one that goes through SwiftUI's delegate, which
            // returns, still answers zero. Measured on macOS's CoreFoundation
            // too: d4200020 follows the call.
            //
            // The callers' return addresses rather than this function's own,
            // because -[UIResponder doesNotRecognizeSelector:] overrides and
            // calls up to this one: a call that comes through it has its brk a
            // frame further out.
            bool trap = false;
            for (int i = 1; i < n && i <= 3 && !trap; ++i) {
                // A no-op where return addresses are not signed.
                const uint32_t* after = (const uint32_t*)ptrauth_strip(
                    frames[i], ptrauth_key_return_address);
                trap = after && (*after & 0xFFE0001Fu) == 0xD4200000u;
            }
            if (trap) {
                ((void (*)(id, SEL, SEL))was)(self, @selector(doesNotRecognizeSelector:),
                                              missing);
            }
        });
        method_setImplementation(m, now);
    });

    // -[UIView _containsView:], where both readings of one reported crash end
    // walking a layer chain that had been freed, was wrapped here once to log
    // its receiver and argument, a diagnosis that has done its work: the
    // method is in no header, and the cause is answered below (the edit menu
    // assistant's registration). No line names who asked it now.
    installQuietStoreKit();
    installEraUniqueIdentifier();

    // What a modern text selection follows, and a guest of this era has none
    // of.
    //
    // A UITextView today builds itself a private
    // _UITextInteractionEditMenuAssistant, and that assistant registers for
    // UITextSelectionWillScroll and UITextSelectionDidScroll so it can move an
    // open edit menu while the text scrolls under it. It keeps an unowned
    // reference to the _UITextLayoutCanvasView it was built over. The canvas
    // is UIKit's own view, not the guest's, and UIKit throws one away and
    // makes another whenever the text is laid out again -- without telling the
    // assistant, which outlives several of them. Both names are posted by
    // -[UIScrollView _scrollViewWillBeginDragging] for any scroll view
    // anywhere in the process, so the next drag of anything at all reaches the
    // assistant, and -[UIView _containsView:] walks a freed layer. The host
    // dies inside UIKit, in code the guest never called and long after the text
    // view it belonged to is gone: a panel of text, closed, then a drag of a
    // list somewhere else.
    //
    // The registration is refused instead of the assistant being taken apart
    // afterwards, because the assistant is made by a private route and
    // there is no moment at which it can be found. Refusing it costs nothing
    // that can be seen: what the assistant does on those two names is
    // reposition an edit menu, and an era text view is never editable and
    // holds no selection to put one over. It is refused for the whole process
    // rather than for guest views alone for the same reason -- the assistant
    // does not say whose canvas it is holding, and a launcher's own menu that
    // fails to slide with a scroll is a smaller thing than the launcher dying.
    //
    // Neither name is in the SDK (UIKitCore exports both as constants of its
    // own), nor is the assistant, and nothing published keeps it from
    // registering or takes it off again. It is made with the text view: on
    // Mac Catalyst 26.7, -[UITextView initWithFrame:] alone registered one for
    // both names, so nothing set on the view afterwards stops it -- a view
    // then made not editable, or not selectable, registered the same, with a
    // selection set or without. Read from the simulator runtimes' UIKitCore:
    // in iOS 27.3 -[_UITextInteractionEditMenuAssistant
    // initWithInteractionAssistant:] registers for both, beside observers the
    // test below lets through (_UITextChoiceAccelerationAssistant,
    // UIKBAutoFillContextMenuInteraction, UIKeyboardImpl); iOS 16.4 has no
    // such assistant, and what refers to the pair there -- UIKeyboardImpl,
    // UITextField, UIWebPDFView -- carries none of the names the test looks
    // for, so there it refuses nothing.
    static dispatch_once_t selection_once;
    dispatch_once(&selection_once, ^{
        Method m = class_getInstanceMethod(
            [NSNotificationCenter class],
            @selector(addObserver:selector:name:object:));
        if (!m) return;
        __block IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(
            ^(id self, id observer, SEL sel, NSString* name, id object) {
                const char* cls =
                    observer ? object_getClassName(observer) : "";
                // Every text helper that registers for anything, named with
                // what it asked for. Bounded. There is more than one of these
                // and they do not all follow the same names: the edit menu
                // assistant follows the scroll pair, and something else takes
                // a lifecycle notification and walks a text field on it.
                if (getenv("IOS32_SELECTIONWATCH") && name &&
                    (strstr(cls, "Text") || strstr(cls, "Selection") ||
                     strstr(cls, "EditMenu"))) {
                    static uint64_t said = 0;
                    if (++said <= 60) {
                        NSLog(@"ios32: %s registers for %@", cls, name);
                    }
                }
                const bool follows_a_scroll =
                    (strstr(cls, "TextInteraction") ||
                     strstr(cls, "EditMenu")) &&
                    ([name isEqualToString:@"UITextSelectionWillScroll"] ||
                     [name isEqualToString:@"UITextSelectionDidScroll"]);
                // And the other one, which walks its text field when the app
                // leaves the screen and when it comes back.
                //
                // Measured with IOS32_SELECTIONWATCH: a
                // UITextSelectionDisplayInteraction registers for eleven names
                // -- the dictation family, the viewport layout, an
                // accessibility setting, and this pair. The other nine happen
                // while a field is being typed into and are left alone, so a
                // field that really is editable keeps its caret where it
                // belongs. This pair happens on a lifecycle transition, which
                // is the one moment the helper touches every field the process
                // ever had, whether or not it is still there.
                //
                // The failure: a guest running, the phone locked or the app put
                // away, and the host aborts. -[UIApplication
                // _applicationDidEnterBackground] posts, the interaction
                // answers, and -[UITextField _selectionClipRect] asks a freed
                // field for its bounds -- by then a guest's own array holding
                // one CTFeatureSetting, which is what the unrecognized selector
                // names.
                const bool follows_the_app =
                    strstr(cls, "TextSelectionDisplayInteraction") &&
                    ([name isEqualToString:UIApplicationDidEnterBackgroundNotification] ||
                     [name isEqualToString:UIApplicationWillEnterForegroundNotification]);
                if (name && (follows_a_scroll || follows_the_app)) {
                    static uint64_t refused = 0;
                    if (++refused <= 8) {
                        NSLog(@"ios32: %s asked to follow %@; refused, because "
                              @"a text object of this era has no selection to "
                              @"show",
                              cls, name);
                    }
                    return;
                }
                ((void (*)(id, SEL, id, SEL, NSString*, id))was)(
                    self, @selector(addObserver:selector:name:object:),
                    observer, sel, name, object);
            });
        method_setImplementation(m, now);
    });

    // A drawable that was refused, said out loud and always.
    //
    // -[EAGLContext renderbufferStorage:fromDrawable:] answering NO is the one
    // failure in this whole path that leaves nothing at all to look at: the
    // colour renderbuffer keeps no storage, the framebuffer is incomplete, and
    // the guest goes on running its loop and drawing into nothing. From
    // outside that is a black screen, and from the log it is one line the app
    // itself prints -- Xcode's OpenGL ES template prints "Failed to make
    // complete framebuffer object 8cd6" -- which says the attachment was bad and not
    // why. So the why is said here: which layer, how big, at what scale,
    // whether it is on a screen, and which context was current when it was
    // asked. On the phone this happens for the second GL game of a session and
    // never for the first, which none of those numbers is visible in.
    // Which context the guest is working in, in order, and bounded. A GL
    // object belongs to the context that was current when it was made, and a
    // guest that makes one in the wrong context gets a name that means nothing
    // where it is used -- which is a NO from
    // -renderbufferStorage:fromDrawable: with no GL error to go with it. On
    // the phone the second GL game of a guest that hosts several in one
    // session binds renderbuffer 2 in a context that has only just been created, and a fresh context's first
    // name is 1.
    static dispatch_once_t current_once;
    dispatch_once(&current_once, ^{
        Class ctx = objc_getClass("EAGLContext");
        Method m = ctx ? class_getClassMethod(ctx, @selector(setCurrentContext:))
                       : nullptr;
        if (!m) return;
        __block IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^(id self, EAGLContext* to) {
            static uint64_t said = 0;
            if (++said <= 40) {
                NSLog(@"ios32: the current context becomes %p (was %p)",
                      (void*)to, (void*)[EAGLContext currentContext]);
            }
            // Under the Metal backend the guest's context is an
            // Ios32MetalContext, which is an NSObject and answers the EAGL
            // surface by name rather than by inheritance. OpenGLES does not
            // ask: it takes what it is handed and reads an EAGLContext's
            // fields out of it, and the read is a fault outside the guest that
            // no @catch is anywhere near. Nothing this side calls arrives
            // here; the callers are GLKit's own teardown paths, and what they
            // want -- that this context be the current one -- is already true
            // of the renderer the object belongs to.
            if (to && ![to isKindOfClass:[EAGLContext class]]) {
                static bool declined = false;
                if (!declined) {
                    declined = true;
                    NSLog(@"ios32: +[EAGLContext setCurrentContext:] asked for "
                          @"a %s, which OpenGLES would read as one of its own; "
                          @"declined",
                          object_getClassName(to));
                }
                return (BOOL)YES;
            }
            return ((BOOL (*)(id, SEL, EAGLContext*))was)(
                self, @selector(setCurrentContext:), to);
        });
        method_setImplementation(m, now);
    });

    static dispatch_once_t drawable_once;
    dispatch_once(&drawable_once, ^{
        Class ctx = objc_getClass("EAGLContext");
        Method m = ctx ? class_getInstanceMethod(
                             ctx, @selector(renderbufferStorage:fromDrawable:))
                       : nullptr;
        if (!m) return;
        __block IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^(id self, NSUInteger target,
                                                id drawable) {
            // Given the surface this side has rather than the one the guest
            // asked for, and only ever upwards.
            //
            // kEAGLColorFormatRGB565 was a memory decision in 2010 and it is
            // not one any more, but what it also decides is whether the
            // surface has an alpha channel at all -- and GL answers 1.0 for
            // the destination alpha of a surface that has none. A guest that
            // blends with GL_DST_ALPHA is then drawing its whole quad wherever
            // it meant to draw through a mask it had written: sprites come up
            // as opaque white boxes with the art inside them. The Metal backend
            // has always given every guest a BGRA8 drawable whatever it asked
            // for, and under it the same picture is correct. The two backends
            // have to agree, and this is the one that was answering the letter
            // of a request nobody benefits from.
            if ([drawable respondsToSelector:@selector(drawableProperties)] &&
                [drawable respondsToSelector:@selector(setDrawableProperties:)]) {
                NSDictionary* had = [(id)drawable drawableProperties];
                id format = had[kEAGLDrawablePropertyColorFormat];
                if (format && ![format isEqual:kEAGLColorFormatRGBA8]) {
                    NSMutableDictionary* want = [had mutableCopy];
                    want[kEAGLDrawablePropertyColorFormat] = kEAGLColorFormatRGBA8;
                    // And one without alpha hides what is behind it.
                    if ([format isEqual:kEAGLColorFormatRGB565]) [(CALayer*)drawable setOpaque:YES];
                    [(id)drawable setDrawableProperties:want];
                    static bool told = false;
                    if (!told) {
                        told = true;
                        NSLog(@"ios32: the guest asked for a %@ drawable and is "
                              @"given RGBA8: a surface with no alpha answers 1.0 "
                              @"for every destination-alpha blend",
                              format);
                    }
                }
            }
            const BOOL ok = ((BOOL (*)(id, SEL, NSUInteger, id))was)(
                self, @selector(renderbufferStorage:fromDrawable:), target,
                drawable);
            // The ones that worked as well, and bounded. A refusal on its own
            // says what the layer was and not what is different about it: the
            // same app's first game is refused nothing, so the answer is in
            // the difference between two of these lines and not in either.
            static uint64_t said = 0;
            if (ok && ++said > 40) return ok;
            CALayer* layer =
                [drawable isKindOfClass:[CALayer class]] ? (CALayer*)drawable : nil;
            id owner = layer.delegate;
            UIView* view = [owner isKindOfClass:[UIView class]] ? (UIView*)owner
                                                                : nil;
            UIWindow* window = view.window;
            // What the call actually acts on. -renderbufferStorage:fromDrawable:
            // gives storage to whatever is bound to GL_RENDERBUFFER in the
            // current context, and nothing bound is a NO with no GL error --
            // which is exactly the signature the phone gives.
            GLint bound_rb = -1, bound_fb = -1;
            glGetIntegerv(GL_RENDERBUFFER_BINDING, &bound_rb);
            glGetIntegerv(GL_FRAMEBUFFER_BINDING, &bound_fb);
            // What the surface is *made of*, which the rest of this line does
            // not say and which decides pictures. A guest that blends against
            // GL_DST_ALPHA is reading a channel the drawable may not have: the
            // specification answers 1.0 for a format with no alpha, so a mask
            // written into the alpha of an RGB surface reads as "everywhere"
            // and the sprite that was meant to appear through it covers its
            // whole quad instead, an opaque box around it.
            GLint chan[4] = {-1, -1, -1, -1};
            if (ok && bound_rb > 0) {
                const GLenum which[4] = {
                    GL_RENDERBUFFER_RED_SIZE, GL_RENDERBUFFER_GREEN_SIZE,
                    GL_RENDERBUFFER_BLUE_SIZE, GL_RENDERBUFFER_ALPHA_SIZE};
                for (int i = 0; i < 4; ++i) {
                    glGetRenderbufferParameteriv(GL_RENDERBUFFER, which[i],
                                                 &chan[i]);
                }
            }
            // Which renderbuffer last took a drawable in this context, so that
            // the attachment can be given back when a second one is asked for.
            auto& prev_rb = renderbuffer_of_context_;
            if (ok && bound_rb > 0)
                prev_rb[(void*)self] = static_cast<GLuint>(bound_rb);
            // A second guest surface in one process. Everything the
            // fixed-function shim holds is this side's copy of what the last
            // guest said -- the current colour above all -- and a guest that
            // hosts several games of its own in one session left one game's
            // colour multiplying the next under both backends. Forgotten here, where a
            // new surface is unmistakable and no frame is in flight, rather
            // than in ffBegin: that is reached from GL entry points with any
            // context current, and resetting there wiped a running guest's
            // matrices mid-frame and turned its own screen dark.
            if (ok && drawable &&
                !contexts_with_a_drawable_.count((void*)self)) {
                if (!contexts_with_a_drawable_.empty()) {
                    // Which of the two paths said it, and whose session. The
                    // shim is shared, both backends have this hook, and the
                    // session number is the half that mattered.
                    NSLog(@"ios32: a second guest surface (gl) on context %p, "
                          @"session %u; the fixed-function state of the one "
                          @"before it is forgotten",
                          (void*)self, session_);
                    // This bridge's own, never "the one live bridge".
                    //
                    // ios32ForgetFixedFunction() resolves to whichever
                    // GlesBridge last ran ffBegin, which is the *running*
                    // session's. A session that has ended still has guest
                    // views in UIKit's hierarchies -- UIKit goes on laying
                    // them out for the rest of the process -- and a
                    // -layoutSubviews on one of those rebuilds its surface
                    // and arrives here on the old bridge. It then wiped the
                    // live guest's matrix stacks: under the OpenGL ES backend a
                    // second launch came up as two red triangles on black, the
                    // same picture the process-wide `last drawable` produced
                    // under Metal, and from the same sentence written twice.
                    //
                    // Forgetting its own costs a dead session nothing and is
                    // exactly right for a live one.
                    gles_.ffForget((const void*)self);
                }
                contexts_with_a_drawable_.insert((void*)self);
            }
            // Once, without the turn on the window.
            //
            // The two lines this is read from differ in one thing: the layer
            // that was taken is 320x480 on a screen of the same shape, and the
            // one refused is 480x320 in a window this side has rotated a
            // quarter turn because the screen has not caught up yet. A guest
            // launched on its own turns the screen before it boots and never
            // meets that; the second GL game of a guest that hosts several in
            // one session always does.
            // So the turn is taken off and the same call made again -- which
            // both says whether that was it and leaves the guest with the
            // storage it asked for.
            if (!ok && window && !CGAffineTransformIsIdentity(window.transform)) {
                const CGAffineTransform had = window.transform;
                window.transform = CGAffineTransformIdentity;
                const BOOL again = ((BOOL (*)(id, SEL, NSUInteger, id))was)(
                    self, @selector(renderbufferStorage:fromDrawable:), target,
                    drawable);
                window.transform = had;
                if (again) {
                    static bool told = false;
                    if (!told) {
                        told = true;
                        NSLog(@"ios32: the drawable was refused for the turn on "
                              @"its window and taken with the window upright; "
                              @"the guest has its storage");
                    }
                    return again;
                }
            }
            // ...and once after the context has let go of the drawable it
            // already had.
            //
            // An EAGLContext is attached to one drawable at a time. A guest
            // that hosts several games of its own in one session can share one
            // context among them: one game's renderbuffer made as name 1 and
            // the next one's as name 2 in the same context pointer, and the
            // second attachment refused with no GL error at all.
            //
            // Which renderbuffer is holding it is the part that has to be
            // remembered, because GL will not say: -bind it, hand it nil --
            // the documented way to give a drawable back -- put the guest's
            // own binding back, and ask again. Releasing the *guest's* new
            // renderbuffer, which is what this did first, releases nothing.
            if (!ok && bound_rb > 0 && prev_rb.count(self) &&
                prev_rb[self] != static_cast<GLuint>(bound_rb)) {
                glBindRenderbuffer(static_cast<GLenum>(target), prev_rb[self]);
                ((BOOL (*)(id, SEL, NSUInteger, id))was)(
                    self, @selector(renderbufferStorage:fromDrawable:), target,
                    nil);
                glBindRenderbuffer(static_cast<GLenum>(target),
                                   static_cast<GLuint>(bound_rb));
                const BOOL again = ((BOOL (*)(id, SEL, NSUInteger, id))was)(
                    self, @selector(renderbufferStorage:fromDrawable:), target,
                    drawable);
                if (again) {
                    static bool told = false;
                    if (!told) {
                        told = true;
                        NSLog(@"ios32: the context was already attached to a "
                              @"drawable; it was given back and the new one "
                              @"taken");
                    }
                    prev_rb[self] = static_cast<GLuint>(bound_rb);
                    return again;
                }
            }
            NSLog(@"ios32: a drawable was %s: %s %@ at scale %g, "
                  @"super %s, view %s%s%s, window %s%s%s on %s, "
                  @"context %p%s API %ld, sharegroup %p, gl %#x, "
                  @"rb %d (%d%d%d%d) fb %d, asked for %@, "
                  @"window transform %@, screen %@ at %g",
                  ok ? "taken" : "refused",
                  object_getClassName(drawable),
                  layer ? NSStringFromCGRect(layer.bounds) : @"(not a layer)",
                  layer.contentsScale,
                  layer.superlayer ? object_getClassName(layer.superlayer)
                                   : "none",
                  view ? object_getClassName(view) : "none",
                  view && view.hidden ? " hidden" : "",
                  layer.contents ? " with contents" : "",
                  window ? object_getClassName(window) : "none",
                  window && window.hidden ? " hidden" : "",
                  window && window.windowScene ? "" : " with no scene",
                  window && window.screen ? "a screen" : "no screen",
                  (void*)self,
                  [EAGLContext currentContext] == self ? " (current)"
                                                       : " (NOT current)",
                  (long)((EAGLContext*)self).API,
                  (void*)((EAGLContext*)self).sharegroup,
                  glGetError(), bound_rb, chan[0], chan[1], chan[2], chan[3],
                  bound_fb,
                  [layer respondsToSelector:@selector(drawableProperties)]
                      ? [(id)layer drawableProperties]
                      : (id)@"(not an EAGL layer)",
                  window ? NSStringFromCGAffineTransform(window.transform)
                         : @"(no window)",
                  NSStringFromCGRect([UIScreen mainScreen].bounds),
                  [UIScreen mainScreen].scale);
            return ok;
        });
        method_setImplementation(m, now);
    });

    // IOS32_LAYOUTWATCH=part-of-a-class-name: who marks a view of that class
    // as needing layout, with the host frames that did it. A layout pass that
    // never settles has its cause outside the pass -- a view can set the same
    // three frames on every pass and be asked again regardless -- and only the
    // caller of setNeedsLayout names it. Watched on CALayer, which UIView's
    // setter and UIKit's private paths both end in.
    static dispatch_once_t layout_once;
    dispatch_once(&layout_once, ^{
        const char* want = getenv("IOS32_LAYOUTWATCH");
        if (!want || !*want) return;
        Class layer = objc_getClass("CALayer");
        Method m = layer ? class_getInstanceMethod(layer, @selector(setNeedsLayout)) : nullptr;
        if (!m) return;
        __block IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^(id self) {
            static std::atomic<int> said{0};
            id d = ((CALayer*)self).delegate;
            if (d && strstr(object_getClassName(d), want) && said.fetch_add(1) < 40) {
                NSArray<NSString*>* stack = [NSThread callStackSymbols];
                NSMutableString* from = [NSMutableString string];
                for (NSUInteger i = 1; i < MIN(stack.count, (NSUInteger)16); ++i) {
                    // "3   UIKitCore   0x00000001 -[UIView setNeedsLayout] + 40":
                    // the symbol is what follows the address.
                    NSString* line = stack[i];
                    const NSRange hex = [line rangeOfString:@" 0x"];
                    NSString* sym = line;
                    if (hex.location != NSNotFound) {
                        const NSRange gap = [line rangeOfString:@" " options:0
                            range:NSMakeRange(hex.location + 1, line.length - hex.location - 1)];
                        if (gap.location != NSNotFound) sym = [line substringFromIndex:gap.location + 1];
                    }
                    [from appendFormat:@"\n    %@", sym];
                }
                NSLog(@"ios32: layout watch: %s %p needs layout at %@, from%@",
                      object_getClassName(d), (void*)d,
                      NSStringFromCGRect(((CALayer*)self).frame), from);
            }
            ((void (*)(id, SEL))was)(self, @selector(setNeedsLayout));
        });
        method_setImplementation(m, now);
    });

    // IOS32_SCROLLWATCH: every move of a guest scroll view, and what moved it.
    //
    // "It does not scroll" has two halves that look identical from outside --
    // the pan never begins, or it begins and something puts the offset back --
    // and no screenshot separates them. Watched at -setBounds: rather than at
    // -setContentOffset:, because a drag moves the bounds origin directly and
    // need not go through the public setter at all.
    //
    // Only views whose delegate is the guest's, so the launcher's own scrolling
    // stays out of it.
    static dispatch_once_t scroll_once;
    dispatch_once(&scroll_once, ^{
        if (!getenv("IOS32_SCROLLWATCH")) return;
        Class sv = objc_getClass("UIScrollView");
        Method m = sv ? class_getInstanceMethod(sv, @selector(setBounds:)) : nullptr;
        if (!m) return;
        __block IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^(id self, CGRect bounds) {
            const CGRect before = ((UIView*)self).bounds;
            ((void (*)(id, SEL, CGRect))was)(self, @selector(setBounds:), bounds);
            if (CGPointEqualToPoint(before.origin, bounds.origin)) return;
            id d = ((UIScrollView*)self).delegate;
            const char* dn = d ? object_getClassName(d) : "";
            if (strncmp(dn, "ios32_", 6) != 0) return;
            UIGestureRecognizer* pan = ((UIScrollView*)self).panGestureRecognizer;
            NSLog(@"ios32: scroll: %s %.0f,%.0f -> %.0f,%.0f, pan state %ld, "
                  @"delegate %s",
                  object_getClassName(self), before.origin.x, before.origin.y,
                  bounds.origin.x, bounds.origin.y, (long)pan.state, dn);
        });
        method_setImplementation(m, now);
        // ...and what the window was given to move it with. "The pan never
        // began" has two halves as well: the touches did not arrive, or they
        // arrived and the recogniser did not act on them.
        Class win = objc_getClass("UIWindow");
        Method sm = win ? class_getInstanceMethod(win, @selector(sendEvent:)) : nullptr;
        if (!sm) return;
        __block IMP sent = method_getImplementation(sm);
        // The scroll view the touch began in, so that a move need not hit test
        // again to find it.
        __block __unsafe_unretained UIScrollView* watched = nil;
        IMP watch = imp_implementationWithBlock(^(id self, UIEvent* e) {
            NSSet<UITouch*>* touches = [e touchesForWindow:(UIWindow*)self];
            if (touches.count) {
                NSMutableString* said = [NSMutableString string];
                for (UITouch* t in touches) {
                    const CGPoint p = [t locationInView:nil];
                    // With the frame the guest has presented by now. A press
                    // that begins and ends inside one frame is a press the
                    // guest never sampled: it polls its key state once a frame
                    // and both callbacks land between two of them.
                    [said appendFormat:@" %ld@%.0f,%.0f f%llu", (long)t.phase,
                          p.x, p.y, (unsigned long long)g_bridge->presentedFrames()];
                    // What the scroll view under the finger makes of the
                    // move, in its own coordinates. A pan that begins and a
                    // view that does not move is either a translation the view
                    // cannot use or a refusal, and only the number tells them
                    // apart.
                    //
                    // The view is the one the hit test found when the touch
                    // began, kept rather than looked up again: -hitTest: is not
                    // free of side effects and this runs inside UIKit's own
                    // delivery, where re-running it can move the very
                    // arbitration being measured.
                    if (t.phase == UITouchPhaseMoved && watched) {
                        const CGPoint tr =
                            [watched.panGestureRecognizer translationInView:watched];
                        [said appendFormat:@" [pan %ld moved %.0f,%.0f, at %.0f,%.0f]",
                              (long)watched.panGestureRecognizer.state, tr.x, tr.y,
                              watched.contentOffset.x, watched.contentOffset.y];
                    }
                    // ...and what the window says is under it, which is what
                    // decides which recognisers ever see the touch at all.
                    if (t.phase != UITouchPhaseBegan) {
                        if (t.phase != UITouchPhaseMoved) watched = nil;
                        continue;
                    }
                    UIView* hit = [(UIWindow*)self hitTest:p withEvent:nil];
                    [said appendFormat:@" -> %s",
                          hit ? object_getClassName(hit) : "nothing"];
                    // The two shapes a touch is converted between, and the
                    // turn between them. A guest asks -locationInView: for its
                    // own view and lays its world out in its own numbers; when
                    // those two spaces disagree the tap lands somewhere the app
                    // never drew anything. A button in a corner reads {20.5,
                    // 14.2} where this is identity and {382.7, 273.4} where it
                    // is not, in a 480x320 world -- and the difference is only
                    // visible from a corner, because a tap in the middle
                    // converts to the middle whatever the transform is.
                    const CGAffineTransform wt = ((UIView*)self).transform;
                    [said appendFormat:@", window %@%s", 
                          NSStringFromCGSize(((UIView*)self).bounds.size),
                          CGAffineTransformIsIdentity(wt) ? "" : " turned"];
                    if (hit && hit != (UIView*)self) {
                        const CGAffineTransform ht = hit.transform;
                        const CGPoint in = [hit convertPoint:p fromView:nil];
                        [said appendFormat:@", hit %@%s at %.0f,%.0f",
                              NSStringFromCGSize(hit.bounds.size),
                              CGAffineTransformIsIdentity(ht) ? "" : " turned",
                              in.x, in.y];
                    }
                    for (UIView* up = hit; up; up = up.superview) {
                        if (![up isKindOfClass:UIScrollView.class]) continue;
                        watched = (UIScrollView*)up;
                        [said appendFormat:@" (inside %s, scroll %s)",
                              object_getClassName(up),
                              ((UIScrollView*)up).isScrollEnabled ? "on" : "OFF"];
                        break;
                    }
                    // IOS32_VIEWDUMP: the whole tree under the window, once
                    // per touch. The hit test's answer names one view; when
                    // that view is not the one the app draws with, the
                    // question becomes where the app's view went -- not in the
                    // window at all, behind something, deaf, or zero-sized --
                    // and only the tree separates those. The case is a GL view
                    // that runs at sixty frames a second while a tap in the
                    // middle of it lands on a plain UIView.
                    static const bool viewdump = getenv("IOS32_VIEWDUMP") != nullptr;
                    if (viewdump) {
                        struct Walk {
                            static void go(UIView* v, int depth,
                                           NSMutableString* into) {
                                if (depth > 12) return;
                                [into appendFormat:@"\n    %*s%s %@%s%s%s alpha %.2f",
                                      depth * 2, "", object_getClassName(v),
                                      NSStringFromCGRect(v.frame),
                                      v.hidden ? " hidden" : "",
                                      v.userInteractionEnabled ? "" : " deaf",
                                      CGAffineTransformIsIdentity(v.transform)
                                          ? "" : " turned",
                                      v.alpha];
                                // Which turn, and the bounds it turns: a
                                // quarter either way gives the same frame, and
                                // a view that turns its own content (Adobe
                                // AIR's CTStandaloneView) is told apart only
                                // by the two together.
                                if (!CGAffineTransformIsIdentity(v.transform)) {
                                    const CGAffineTransform t = v.transform;
                                    [into appendFormat:@" [%.2f %.2f %.2f %.2f] bounds %@",
                                          t.a, t.b, t.c, t.d,
                                          NSStringFromCGRect(v.bounds)];
                                }
                                for (UIView* k in v.subviews) go(k, depth + 1, into);
                            }
                        };
                        // Every window, not only the one the touch arrived
                        // in: "the app's view is not here" and "the app's view
                        // is nowhere" are different answers and only the second
                        // is a defect this side can act on.
                        for (UIWindow* w in UIApplication.sharedApplication.windows) {
                            [said appendFormat:@"\n  window %s%s",
                                  object_getClassName(w),
                                  w == (UIWindow*)self ? " (this one)" : ""];
                            Walk::go(w, 1, said);
                        }
                    }
                    // ...and, when it is not inside one, every scroll view in
                    // the window and why the point missed it. "The pan never
                    // saw the touch" is a hit test answer, and the hit test
                    // has only three ways to skip a view.
                    NSMutableArray<UIView*>* work =
                        [NSMutableArray arrayWithObject:(UIWindow*)self];
                    while (work.count) {
                        UIView* one = work.lastObject;
                        [work removeLastObject];
                        [work addObjectsFromArray:one.subviews];
                        if (![one isKindOfClass:UIScrollView.class]) continue;
                        const CGPoint in = [one convertPoint:p fromView:nil];
                        [said appendFormat:@"\n    %s at %@ in %s: point %.0f,%.0f "
                                           @"%s%s%s alpha %.2f",
                              object_getClassName(one),
                              NSStringFromCGRect(one.frame),
                              one.superview ? object_getClassName(one.superview) : "-",
                              in.x, in.y,
                              [one pointInside:in withEvent:nil] ? "inside" : "OUTSIDE",
                              one.userInteractionEnabled ? "" : ", deaf",
                              one.hidden ? ", hidden" : "", one.alpha];
                    }
                }
                NSLog(@"ios32: touch: %s%@", object_getClassName(self), said);
            }
            ((void (*)(id, SEL, UIEvent*))sent)(self, @selector(sendEvent:), e);
        });
        method_setImplementation(sm, watch);
        // ...and which recogniser took it, when one did. A touch that arrives
        // as began and then cancelled, with no moves in between, is a
        // recognised gesture seen from the view's side; the only question left
        // is whose.
        Class gr = objc_getClass("UIGestureRecognizer");
        Method gm = gr ? class_getInstanceMethod(gr, @selector(setState:)) : nullptr;
        if (!gm) return;
        __block IMP staged = method_getImplementation(gm);
        IMP note = imp_implementationWithBlock(^(id self, NSInteger state) {
            const NSInteger was = ((UIGestureRecognizer*)self).state;
            ((void (*)(id, SEL, NSInteger))staged)(self, @selector(setState:), state);
            if (state == was) return;
            UIView* v = ((UIGestureRecognizer*)self).view;
            const bool onScroll = [v isKindOfClass:UIScrollView.class];
            if (!onScroll && state != 1 && state != 3) return;
            NSString* more = @"";
            if (onScroll) {
                UIScrollView* sv = (UIScrollView*)v;
                const UIEdgeInsets ai = sv.adjustedContentInset;
                more = [NSString stringWithFormat:
                            @", content %.0fx%.0f in %.0fx%.0f at %.0f,%.0f, "
                            @"inset %.0f/%.0f/%.0f/%.0f, scroll %s, bounces %d, "
                            @"cancels %d, delays %d, locked %d",
                            sv.contentSize.width, sv.contentSize.height,
                            sv.bounds.size.width, sv.bounds.size.height,
                            sv.contentOffset.x, sv.contentOffset.y,
                            ai.top, ai.left, ai.bottom, ai.right,
                            sv.isScrollEnabled ? "on" : "OFF", (int)sv.bounces,
                            (int)sv.canCancelContentTouches,
                            (int)sv.delaysContentTouches,
                            (int)sv.isDirectionalLockEnabled];
            }
            NSLog(@"ios32: gesture: %s on %s went to %ld%@",
                  object_getClassName(self),
                  v ? object_getClassName(v) : "-", (long)state, more);
        });
        method_setImplementation(gm, note);
        // Who takes the touch away from it. A recogniser that stops being fed
        // mid-drag has either been told to ignore the touch or has had the
        // touch cancelled out from under it, and -ignoreTouch:forEvent: is the
        // first of those said out loud.
        Method im = class_getInstanceMethod(gr, @selector(ignoreTouch:forEvent:));
        if (im) {
            __block IMP ignored = method_getImplementation(im);
            IMP say = imp_implementationWithBlock(^(id self, UITouch* t, UIEvent* e) {
                UIView* v = ((UIGestureRecognizer*)self).view;
                // ...and who decided so, which is the only thing that names
                // the rule being applied. Four frames is enough to reach the
                // UIKit function that made the call.
                void* frames[6] = {nullptr};
                const int n = backtrace(frames, 6);
                NSMutableString* who = [NSMutableString string];
                if (char** names = backtrace_symbols(frames, n)) {
                    for (int k = 2; k < n; ++k) {
                        const char* line = names[k];
                        const char* at = strstr(line, " 0x");
                        [who appendFormat:@"\n      %s", at ? at + 1 : line];
                    }
                    free(names);
                }
                NSLog(@"ios32: gesture: %s on %s was told to ignore a touch "
                      @"(phase %ld)%@", object_getClassName(self),
                      v ? object_getClassName(v) : "-", (long)t.phase, who);
                ((void (*)(id, SEL, UITouch*, UIEvent*))ignored)(
                    self, @selector(ignoreTouch:forEvent:), t, e);
            });
            method_setImplementation(im, say);
        }
        // ...and whether it is being fed at all. The pan that will not scroll
        // a page stops changing after two moves; this says whether the moves
        // stop arriving or arrive and do nothing.
        Method tm = class_getInstanceMethod(gr, @selector(touchesMoved:withEvent:));
        if (tm) {
            __block IMP moved = method_getImplementation(tm);
            IMP count = imp_implementationWithBlock(^(id self, NSSet* touches, UIEvent* e) {
                UIView* v = ((UIGestureRecognizer*)self).view;
                if ([v isKindOfClass:UIScrollView.class]) {
                    NSLog(@"ios32: gesture: %s on %s was fed a move, state %ld",
                          object_getClassName(self), object_getClassName(v),
                          (long)((UIGestureRecognizer*)self).state);
                }
                ((void (*)(id, SEL, NSSet*, UIEvent*))moved)(
                    self, @selector(touchesMoved:withEvent:), touches, e);
            });
            method_setImplementation(tm, count);
        }
        // And whether an observer of the notification a beginning drag posts
        // raises out of it. -[UIScrollView _updatePanGesture] does reach
        // -_scrollViewWillBeginDragging on the page that will not scroll -- the
        // crash report says so -- and what it does there is post a notification
        // that a _UITextInteractionEditMenuAssistant listens to. A raise inside
        // that post would unwind the drag before it moved anything, which is
        // exactly the shape being chased.
        Class nc = objc_getClass("NSNotificationCenter");
        Method pm = nc ? class_getInstanceMethod(
                             nc, @selector(postNotificationName:object:userInfo:))
                       : nullptr;
        if (pm) {
            __block IMP posted = method_getImplementation(pm);
            IMP guard = imp_implementationWithBlock(
                ^(id self, NSString* name, id object, NSDictionary* info) {
                    @try {
                        ((void (*)(id, SEL, NSString*, id, NSDictionary*))posted)(
                            self, @selector(postNotificationName:object:userInfo:),
                            name, object, info);
                    } @catch (NSException* e) {
                        // The observer is often the guest's, and so may be
                        // what it raised; the name the poster gave too.
                        NSLog(@"ios32: notify: %@ raised out of an observer: %@",
                              ios32::forTheLog(name, NSString.class),
                              ios32::exceptionNameAndReasonForTheLog(e));
                        @throw;
                    }
                });
            method_setImplementation(pm, guard);
        }
    });
    // A nib carrying a UISearchDisplayController names the class by name and
    // UINibDecoder resolves it out of the runtime, so the bind-site
    // substitution above never sees it. Answered where the raise is instead:
    // an initialiser may hand back a different object than the one it was
    // sent, and this one hands back the rebuilt class. Once per process,
    // because it is a change to UIKit's own class and not to a session's.
    static dispatch_once_t search_once;
    dispatch_once(&search_once, ^{
        Class real = objc_getClass("UISearchDisplayController");
        if (!real) return;
        IMP swap = imp_implementationWithBlock(^id(id self, NSCoder* coder) {
            [self release];
            return [[objc_getClass("Ios32SearchDisplay") alloc] initWithCoder:coder];
        });
        class_replaceMethod(real, @selector(initWithCoder:), swap, "@@:@");
        // And the two initialisers code calls, for the callers the bind-site
        // substitution never sees: the host's own frameworks. A guest's store
        // pages are iTunesStoreUI's SUStorePageViewController, whose -loadView
        // builds its search field's controller with
        // -initWithSearchBar:contentsController:searchResultsTableViewStyle: --
        // the same raise, from the first page the guest pushes.
        //
        // That one is not in the SDK. It is put on UIKit's class here and
        // UIKit's own is never called; Ios32SearchDisplay answers to the same
        // name, so the name stays in the binary whatever is done here. The
        // rebuilt class handed back from the class's +allocWithZone: would
        // reach that initialiser without putting anything on UIKit's, but it
        // would move the swap for every caller, a nib's decoding among them,
        // from the initialiser to the allocation, which nothing here has
        // measured, and the store page that needs it cannot be opened on a Mac.
        IMP swap2 = imp_implementationWithBlock(^id(id self, UISearchBar* bar, id contents) {
            [self release];
            return [[objc_getClass("Ios32SearchDisplay") alloc] initWithSearchBar:bar
                                                               contentsController:contents];
        });
        class_replaceMethod(real, @selector(initWithSearchBar:contentsController:), swap2,
                            "@@:@@");
        IMP swap3 = imp_implementationWithBlock(
            ^id(id self, UISearchBar* bar, id contents, UITableViewStyle style) {
                [self release];
                return [[objc_getClass("Ios32SearchDisplay") alloc]
                              initWithSearchBar:bar
                             contentsController:contents
                    searchResultsTableViewStyle:style];
            });
        class_replaceMethod(real,
                            @selector(initWithSearchBar:contentsController:searchResultsTableViewStyle:),
                            swap3, "@@:@@q");
    });
    // A quit the guest asks of the application. An app of the era quit with
    // `[[UIApplication sharedApplication] performSelector:@selector(terminate:)
    // withObject:nil afterDelay:0]` from -applicationWillTerminate:, or from a
    // quit button, and no UIApplication here answers -terminate:. The perform
    // comes due from a run loop timer -- after the session, for the first of
    // those -- with nothing of the guest's on the stack, and the
    // unrecognized-selector raise ended the launcher. Answered as a quit the
    // launcher does not take, and said. Only where UIKit has no such method.
    static dispatch_once_t quit_once;
    dispatch_once(&quit_once, ^{
        Class app = objc_getClass("UIApplication");
        if (!app || class_respondsToSelector(app, @selector(terminate:))) return;
        IMP quit = imp_implementationWithBlock(^(id self, id sender) {
            NSLog(@"ios32: the guest asked the application to -terminate:; a session "
                  @"is the launcher's to end, so nothing was done");
        });
        class_addMethod(app, @selector(terminate:), quit, "v@:@");
    });
    // A custom class a nib names, when a framework has a class of that name
    // too. Interface Builder writes a view of the guest's own class as a
    // UIClassSwapper holding the name under "UIClassName", and the swapper
    // looks the name up in the runtime. For a name only the guest has, the
    // runtime fails and asks the getClass hook (guestClassForName), which
    // answers with the guest's class. A name the system also uses never
    // reaches the hook: a guest's own AVPlayerView, which AVKit has a private
    // class of as well, is built as AVKit's, and the guest's first
    // -setPlayer: on its outlet is an unknown selector. So the name is
    // answered at the decode instead, as the one the guest's class is
    // registered under (see registeredGuestClassName), on both of UIKit's
    // nib coders. The key is the swapper's own, and nothing else reads it.
    //
    // NSKeyedUnarchiver reads a nib in the older keyed form and is public.
    // UINibDecoder reads one in the NIBArchive form and is not in the SDK
    // (UIFoundation's in the iOS 16.4 simulator runtime, there still in iOS
    // 27.3's); its -decodeObjectForKey: is replaced here, the class found by
    // its name. Nothing published reaches the name the swapper reads.
    // Measured on macOS 26.7.3's Mac Catalyst UIKit, with a guest's class
    // registered under another name than a framework class's that the nib
    // names, in a keyed nib and in a NIBArchive: a class map for that name,
    // NSKeyedUnarchiver's +setClass:forClassName: or an unarchiver's own,
    // changes nothing, as the name is a string the swapper holds and not the
    // class of an archived object, and a UINibDecoder answers no
    // -setClass:forClassName:; the getClass hook is asked only for a name no
    // class has; an unarchiver's delegate is never asked
    // -unarchiver:cannotDecodeObjectOfClassName:originalClasses: for a class
    // that exists, and is told of the object only once the framework's class
    // has decoded it; and UINib hands neither its unarchiver nor its decoder
    // to anyone. The class map does reach a NIBArchive's objects: with
    // UIClassSwapper itself mapped to a class of ours that reads the two
    // names and builds the class, both kinds of nib built the guest's. But
    // that answers a class the SDK does not declare, by its name, with a
    // stand-in no table has today, which AGENTS.md says is not added; and it
    // would stand in for UIKit's swapper in every
    // nib and storyboard the process reads, where UIKit's -initWithCoder: does
    // more than look the name up: it asks the coder's storyboard decoding
    // context, which no header has, for the block given to
    // -instantiateViewControllerWithIdentifier:creator: and a segue action's
    // selector, and asserts that the controller so made called
    // -[super initWithCoder:]. A published call reaches none of that. The name
    // could be written into a guest's nib before UIKit reads it, but UIKit
    // reads a controller's nib and a storyboard's by itself, past the bridge;
    // that was not tried.
    static dispatch_once_t swapper_once;
    dispatch_once(&swapper_once, ^{
        for (const char* coder_name : {"NSKeyedUnarchiver", "UINibDecoder"}) {
            Class coder = objc_getClass(coder_name);
            Method m = coder ? class_getInstanceMethod(coder, @selector(decodeObjectForKey:)) : nullptr;
            if (!m) continue;
            using Decode = id (*)(id, SEL, NSString*);
            const Decode was = reinterpret_cast<Decode>(method_getImplementation(m));
            // And a calendar an old nib holds, which this Foundation refuses
            // and takes the rest of the nib with it: see
            // Ios32ArchivedCalendar. Said to the unarchiver when it is asked
            // for one of the nib's own keys -- UINibTopLevelObjectsKey and its
            // neighbours, which come before any object is decoded -- so that
            // it is a nib's unarchiver that is told and never one the guest
            // made for its own data. A UINibDecoder reads another format,
            // which no iPhone OS that wrote such a calendar produced.
            const bool keyed = strcmp(coder_name, "NSKeyedUnarchiver") == 0;
            IMP swap = imp_implementationWithBlock(^id(id self, NSString* key) {
                if (keyed && [key hasPrefix:@"UINib"] &&
                    [self isKindOfClass:[NSKeyedUnarchiver class]]) {
                    [(NSKeyedUnarchiver*)self setClass:[Ios32ArchivedCalendar class]
                                          forClassName:@"NSCalendar"];
                }
                id got = was(self, @selector(decodeObjectForKey:), key);
                if (got && key.length == 11 && [key isEqualToString:@"UIClassName"]) {
                    return registeredGuestClassName(got);
                }
                return got;
            });
            class_replaceMethod(coder, @selector(decodeObjectForKey:), swap,
                                method_getTypeEncoding(m));
        }
    });
    // The store's dialogues, kept off SpringBoard -- see quietTheStore.
    quietTheStore();
    quietTheStoreAsImagesArrive();
    // And UIWebView, for the same reason and in the same way -- see
    // Ios32WebView's -initWithCoder:. Only UIWebView itself: a guest's own
    // subclass arrives here through its [super initWithCoder:], and swapping
    // the object under it would lose the subclass, so it goes on to what was
    // there before.
    static dispatch_once_t web_once;
    dispatch_once(&web_once, ^{
        Class real = objc_getClass("UIWebView");
        Class ours = objc_getClass("Ios32WebView");
        if (!real || !ours) return;
        // The method's, not class_getMethodImplementation's answer: that sends
        // UIWebView +initialize, which starts JavaScriptCore -- 0.13 s of an
        // iPad's launch, for a guest that may never show a page.
        IMP was = method_getImplementation(class_getInstanceMethod(real, @selector(initWithCoder:)));
        IMP swap = imp_implementationWithBlock(^id(id self, NSCoder* coder) {
            if (object_getClass(self) != real) {
                return ((id (*)(id, SEL, NSCoder*))was)(self, @selector(initWithCoder:), coder);
            }
            // Not released. The decoder's +alloc is a UIWebView that was never
            // initialised, and -[UIWebView dealloc] takes its internals apart
            // without asking whether there are any: releasing it here took
            // the launcher down at the first nib that held a web view. What is left behind is
            // one zeroed allocation per web view a nib makes.
            (void)self;
            return [[ours alloc] initWithCoder:coder];
        });
        class_replaceMethod(real, @selector(initWithCoder:), swap, "@@:@");
    });
    // And UISplitViewController, for an app of before iOS 8: see
    // Ios32SplitViewController. As the web view's, and what the decoder made is
    // left behind for the same reason.
    static dispatch_once_t split_once;
    dispatch_once(&split_once, ^{
        Class const real = UISplitViewController.class;
        IMP const was = method_getImplementation(class_getInstanceMethod(real, @selector(initWithCoder:)));
        IMP const swap = imp_implementationWithBlock(^id(id self, NSCoder* coder) {
            if (object_getClass(self) != real || !ObjCBridge::live() || !Ios32SplitViewsAreTheEras())
                return ((id (*)(id, SEL, NSCoder*))was)(self, @selector(initWithCoder:), coder);
            return [[Ios32SplitViewController alloc] initWithCoder:coder];
        });
        class_replaceMethod(real, @selector(initWithCoder:), swap, "@@:@");
    });
    // A storyboard segue with nothing to do it with: a plain
    // UIStoryboardSegueTemplate, which names only its destination -- no
    // segue class and no kind, so the segue made is the abstract
    // UIStoryboardSegue with no perform handler. Today's UIKit raises
    // "A segue must either have a performHandler or it must override
    // -perform" from inside the button's action, which no guest frame can
    // catch, and the launcher goes with it: a guest can make every button one.
    // Shown instead, the way the Show kind shows: pushed where the source is in
    // a navigation controller, presented where it is not. Only for exactly that
    // class with no handler, so a segue that does have either still does what
    // it says.
    //
    // Whether it has a handler is not asked: no header has the handler. The
    // segue is performed as UIKit performs it, and only the refusal is
    // caught: NSInternalInconsistencyException, of NSException's own class,
    // with a reason that says the segue has no handler. -perform raises it
    // before it does anything else -- its code in iOS 16.4's UIKit and in Mac
    // Catalyst's of macOS 26 calls the handler where there is one and
    // otherwise only makes the exception and throws it, and the source and
    // destination are asked nothing (measured on Mac Catalyst's UIKit). Any
    // other raise, the handler's own included, is raised on.
    static dispatch_once_t segue_once;
    dispatch_once(&segue_once, ^{
        Class base = objc_getClass("UIStoryboardSegue");
        Method pm = base ? class_getInstanceMethod(base, @selector(perform)) : nullptr;
        if (!pm) return;
        __block IMP original = method_getImplementation(pm);
        IMP shown = imp_implementationWithBlock(^(UIStoryboardSegue* self) {
            if (object_getClass(self) != base) {
                ((void (*)(id, SEL))original)(self, @selector(perform));
                return;
            }
            BOOL handlerless = NO;
            @try {
                ((void (*)(id, SEL))original)(self, @selector(perform));
            } @catch (NSException* e) {
                handlerless = ios32::frameworkExceptionIs(e, @selector(name),
                                                          NSInternalInconsistencyException) &&
                              ios32::frameworkExceptionSays(
                                  e, @selector(reason),
                                  @"must either have a performHandler or it must override -perform",
                                  0);
                if (!handlerless) @throw;
            }
            if (!handlerless) return;
            UIViewController* from = self.sourceViewController;
            UIViewController* to = self.destinationViewController;
            if (!from || !to) return;
            static uint32_t said = 0;
            if (said++ < 8) {
                NSLog(@"ios32: a segue with no kind from %s to %s is shown",
                      object_getClassName(from), object_getClassName(to));
            }
            if (UINavigationController* nav = from.navigationController) {
                [nav pushViewController:to animated:YES];
            } else {
                [from presentViewController:to animated:YES completion:nil];
            }
        });
        method_setImplementation(pm, shown);
    });
#endif
    // Whether the guest brought libraries of its own. Only such an app can
    // read a class as memory: everything that reads metadata rather than
    // messaging it -- Swift's inline dispatch, swift_getObjCClassMetadata,
    // the metadata walk -- lives in a dylib beside the executable, and an app
    // that loads none of them never looks at one. Not decided from the
    // imports, which by this point hold only what nothing has satisfied, and
    // libswiftCore satisfies every _swift_ symbol the executable names.
    //
    // The app's own, so the injected ones are subtracted. A dylib somebody
    // dropped into mods/<id>/dylib is a second image and says nothing about
    // what the app does with a class -- but counting it turned the whole
    // read-a-class-as-memory path on for a pure Objective-C app of 2009. Its
    // first `[[NSAutoreleasePool alloc] init]` then went to guestShellFor,
    // which retains before the one guard that knows a pool cannot be retained,
    // and Foundation raised through the bridge and took the launcher with it.
    // An injection has to be able to fail without changing how the app it was
    // put beside is run.
    // Nor do the ones the app opens as it runs count, which are no runtime of
    // its own: that is linked.
    swift_present_ = loader_.brought() > 0;
    // The guest's view of the class reach: zeros, readable, and no region of
    // the guest's, so nothing here takes an address in it for an object. Only
    // where a Swift runtime may come and read a class through an instance's
    // first word -- see allocateClassPairAsRegistered.
    if (swift_present_) {
        std::string reach_err;
        if (!memory_.openUnlisted(kClassReachBase, kClassReachSize, &reach_err))
            NSLog(@"ios32: the class reach could not be opened: %s", reach_err.c_str());
    }
    // The guest never names Metal. It asks its view for a CAEAGLLayer and asks
    // an EAGLContext to give that layer storage, and both of those are answered
    // here by classes of ours -- which is the entire substitution. Everything
    // else the guest does to draw a frame is unchanged.
    const bool metal = metalGlActive();
    for (const Import& imp : loader_.imports()) {
        if (imp.symbol.compare(0, plen, kPrefix) != 0) continue;
        const char* want = imp.symbol.c_str() + plen;
        want = substitutedClassName(want, metal);
        Class cls = objc_getClass(want);
        // A class the host has never mentioned lives in a framework the host
        // never linked, and nothing brings it in on the launcher's behalf --
        // the guest's own list of libraries is the only record of what it
        // expects to be there. Each bind names the library it came from, so a
        // class that is missing is asked for again once that library is in the
        // process. Loading is by path rather than by handle: the point is the
        // side effect of registering its classes with the runtime.
        if (!cls && !imp.library.empty()) {
            loadImportLibrary(imp.library, want);
            cls = objc_getClass(want);
        }
        // And where the library named is one that used to bring another with
        // it. The bind names the image the class was found through at link
        // time, which for a re-exported framework is the umbrella: a guest that
        // links Social has its ACAccountStore bound to Social, which
        // re-exported Accounts then and does not now. Loaded, Social has no
        // such class, and the guest's +alloc went to a trap. Only the
        // frameworks whose classes are known to have arrived this way are
        // named.
        if (!cls) {
            static const struct { const char* prefix; const char* framework; } kMoved[] = {
                {"AC", "Accounts"},
            };
            for (const auto& m : kMoved) {
                const size_t n = strlen(m.prefix);
                if (strncmp(want, m.prefix, n) != 0 || !isupper((unsigned char)want[n])) continue;
                if (loadImportLibrary(m.framework, want)) cls = objc_getClass(want);
                break;
            }
        }
        if (!cls) continue;  // keep the trap so a missing class fails by name
#if TARGET_OS_IPHONE
        // The earliest honest moment to ask about the camera: the app has said
        // it means to use one. See askForCaptureAccess.
        if (strcmp(want, "AVCaptureDevice") == 0) {
            askForCaptureAccess(AVMediaTypeVideo);
        }
#endif
        // A class whose calls may put up a system prompt the guest's iOS
        // never showed -- a Bluetooth manager, LAContext -- is watched from
        // the moment the guest has it. See system_prompts.mm.
        watchClassForSystemPrompts(want, (void*)cls);
        // A Swift guest reads a class rather than messaging it -- inline
        // dispatch, swift_getObjCClassMetadata, the metadata walk -- so a
        // handle in this slot is a number it will dereference. Given a
        // guest-readable class_t instead wherever the app carries a Swift
        // runtime; every other app keeps the handle it has always had, and
        // both resolve back through objectFor.
        uint32_t handle = swift_present_ ? guestShadowClass((void*)cls) : 0;
        if (!handle) handle = handleFor((void*)cls);
        // Except inside the guest's own class structures, where the word is
        // a superclass or a metaclass's isa and code walks it as memory. A
        // handle there reads as the next handle's word, which is another
        // class's handle, and so on round the table: a +load that walks each of
        // the guest's classes up to NSObject by name, through class_ro_t, never
        // arrives while the handle range is readable. A shadow class is a real
        // class_t whose chain ends where the framework's does, and
        // materialiseClass resolves it back the way it resolves a handle.
        uint32_t shadow = 0;
        for (uint32_t site : imp.sites) {
            if (!swift_present_ && inGuestClassData(site)) {
                if (!shadow) shadow = guestShadowClass((void*)cls);
                memory_.write<uint32_t>(site, shadow ? shadow : handle);
            } else {
                memory_.write<uint32_t>(site, handle);
            }
        }
        ++bound;
    }
    // And a framework class's metaclass, where the guest names it outside its
    // own class structures. A class method in a category on a framework class
    // makes its super send through __objc_superrefs, and the word there is
    // _OBJC_METACLASS_$_ of the class the category is on: a category's +[UIView
    // initialize] sent [super initialize] with the import's trap address as its
    // class, the super send could resolve nothing, and so did its
    // +allocWithZone: -- until a stack ran out. Only there: inside the guest's
    // own class_t and Swift's metadata the same import is a metaclass's isa or
    // superclass, which materialiseClass and the Swift runtime read for
    // themselves, and those words are left as they were.
    const char* kMetaPrefix = "_OBJC_METACLASS_$_";
    const size_t mlen = strlen(kMetaPrefix);
    for (const Import& imp : loader_.imports()) {
        if (imp.symbol.compare(0, mlen, kMetaPrefix) != 0) continue;
        const char* want = substitutedClassName(imp.symbol.c_str() + mlen, metal);
        Class cls = objc_getClass(want);
        if (!cls && !imp.library.empty()) {
            loadImportLibrary(imp.library, want);
            cls = objc_getClass(want);
        }
        if (!cls) continue;
        const uint32_t handle = handleFor((void*)object_getClass(cls));
        for (uint32_t site : imp.sites) {
            if (!inGuestSection(site, "__objc_superrefs")) continue;
            memory_.write<uint32_t>(site, handle);
        }
    }
    return bound;
}

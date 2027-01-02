// Part of core/host/guest_runtime.mm: Ios32Runtime: stopping, the crash handler, the screen's settings, and turning the guest.
+ (void)setCrashHandler:(void (^)(Ios32Crash*))handler {
    // Copied, because a block written at a call site lives on that site's
    // stack and this one is kept across every launch the process makes.
    [g_crash_handler release];
    g_crash_handler = [handler copy];
}

+ (Ios32Crash*)takeCrashFromLastRun {
    NSString* path = crashFilePath();
    NSString* line = [NSString stringWithContentsOfFile:path
                                               encoding:NSUTF8StringEncoding
                                                  error:nil];
    if (!line.length) return nil;
    // Deleted before it is parsed rather than after: a record this cannot make
    // sense of would otherwise be re-read, and re-fail, on every launch for
    // the rest of the app's life.
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    NSArray<NSString*>* parts = [line componentsSeparatedByString:@"\t"];
    if (parts.count < 3) return nil;
    NSString* detail = [parts[2] stringByTrimmingCharactersInSet:
                                     NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [[[Ios32Crash alloc] initWithIdentifier:parts[0]
                                             title:parts[1]
                                              kind:Ios32CrashKindFatalSignal
                                            detail:detail] autorelease];
}

+ (void)stop {
    if (!g_session) return;
    logf("ios32: stopping %s", g_session->app.identifier.UTF8String);
    logFootprint("with the guest still up");
    // Before the teardown and while the guest can still run: an app of this
    // era saves in -applicationWillTerminate:, and closing a session used to
    // be the one way out that told it nothing. See tellGuestItIsGoingAway.
    g_session->bridge->tellGuestItIsGoingAway();
    g_session->bridge->shutdown();
    // The renderer's half of what the session made -- its textures, buffers,
    // programs and the drawables its layer was showing -- given back now that
    // nothing of the guest's can draw, rather than when the next app is
    // launched. Until then it was the last app's for as long as the list was
    // up, which is where a person who has stopped playing spends their time.
    // The next launch resets again and finds nothing to do.
    metalGlReset();
    // The bridge and the threads behind it stay allocated on purpose, so that
    // the callbacks the guest left scheduled have something to be refused by.
    // The space stays as it is; the next launch empties it -- see g_space.
    // What the image costs is nobody's insurance, though; see retireSession.
    Session* finished = g_session;
    g_session = nullptr;
    // Taken apart once UIKit has run what the stop left it for after the next
    // commit, not in this turn; see g_closing.
    g_closing.push_back(finished);
    afterUIKitFlushes(2, ^{
      retireClosing();
      logFootprint("after stopping");
      footprintOnceGuestThreadsFinish();
      // After the teardown rather than before it, because a crash inside the
      // teardown is still this app's: what it takes apart is the object graph
      // the guest built. What must not carry the app's name is a crash in a
      // launcher sitting idle half an hour later -- nor the next app's, which
      // a launch that came before the flushes has already named.
      if (!g_session) noteRunningGuest(nil);
    });
    // The OpenAL side, when the engine backend answered it: was it asked, and
    // did anything come of it. Here rather than beside the other audio counts
    // in objc_bridge, because that block is inside a branch this teardown does
    // not always take -- which is how the line came to be missing from every
    // session it was supposed to describe.
    ios32::alengine::Report();
    ios32::alengine::Reset();

    // The guest's own word about which way up it is, forgotten with the guest.
    //
    // It was already cleared at the *start* of a launch, with the note that
    // "each app speaks for itself; the last one's word must not outlive it" --
    // and it does outlive it, by exactly the distance that matters. The
    // launcher turns the host to suit an app *before* running any of its code,
    // because that is where iOS turned it and because
    // -[UIApplication statusBarOrientation] is the one thing a landscape guest
    // is told about its own orientation. That turn asks +orientationsFor:,
    // which prefers the guest's own -setStatusBarOrientation: over the plist,
    // and at that moment the only guest that has made one is the app before.
    //
    // So a portrait app launched after a landscape one was turned landscape
    // before its first instruction, read that, laid a 480-wide world across a
    // 320-wide window, and never turned it back -- one after the
    // other, and quitting and relaunching the second fixed it because
    // by then the mask had been cleared by its own launch. Cleared here, the
    // question is answered from the new app's plist, which is what it means.
    g_declared_mask = 0;
    g_launch_turn = 0;
    g_following_the_device = false;
    g_device_set_in_the_launch = 0;
    g_turned_by_the_guest = 0;
    g_turned_for_a_page = 0;
    [g_running_orientation_name release];
    g_running_orientation_name = nil;
    // And the launcher's bar no longer follows a guest that has gone; the next
    // one's launcher says again before its boot.
    ios32::setHostBarFollowsTheGuest(false);
    snapshotLog();
}

+ (BOOL)isRunning {
    return g_session != nullptr && !g_session->bridge->isShutDown();
}

+ (uint64_t)framesPresented {
    Session* s = g_session;
    return s && s->bridge ? s->bridge->presentedFrames() : 0;
}

+ (void)setGpuTimeWanted:(BOOL)on { g_gpu_time.setWanted(on); }

+ (double)takeGpuSeconds { return g_gpu_time.take(); }

+ (BOOL)gpuTimeIsMeasured { return [self isRunning] && metalGlActive(); }

+ (void)setExpandedScreen:(CGSize)size { g_expanded_screen = size; }
+ (CGSize)expandedScreen { return g_expanded_screen; }
+ (void)setHostLibxml2:(BOOL)host { g_host_libxml2 = host; }
+ (void)setPaymentsAllowed:(BOOL)allowed { ios32SetPaymentsAllowed(allowed); }

+ (BOOL)guestSaidLandscape {
    return guestSaidLandscape() ? YES : NO;
}

+ (void)aViewWasShapedForItsWindow {
    ios32::aViewWasShapedForItsWindow();
}

+ (void)setTurnOfOurs:(NSInteger)quarter on:(UIView*)view {
    ios32::aViewHasATurnOfOurs((__bridge void*)view, (int)quarter);
}
+ (NSInteger)turnOfOursOn:(UIView*)view {
    return ios32::theTurnOfOursOn((__bridge void*)view);
}

+ (void)resize:(UIView*)view to:(CGSize)size keepingWhatFits:(NS_NOESCAPE void (^)(void))resize {
    ios32::resizeKeepingWhatFits((__bridge void*)view, size.width, size.height, [&] { resize(); });
}

+ (BOOL)guestShowsTheStatusBarNow {
    Session* s = g_session;
    if (!s || !s->bridge) return YES;
    return s->bridge->guestShowsItsBarToTheHost() ? YES : NO;
}

+ (void)setHostBarFollowsTheGuest:(BOOL)follows {
    ios32::setHostBarFollowsTheGuest(follows);
}

+ (void)askTheGuestAboutItsStatusBar {
    // Before anything else, a guest whose bar the launcher's does not follow:
    // nothing reads its controllers' answer, so they are not asked, no turn is
    // waited for and nothing of the guest's runs.
    if (!ios32::hostBarFollowsTheGuest()) return;
    Session* s = g_session;
    if (!s || !s->bridge || ![NSThread isMainThread]) return;
    ObjCBridge* const b = s->bridge;
    if (b->isShutDown() || !b->guestBarIsItsControllers()) return;
    // The turn for the question, as askGuestController takes it: a quarter of
    // a second at most, and a guest too busy to take it keeps the answer it
    // gave last until the next settle asks again.
    GuestTurn turn(*b, 0.25);
    if (!turn.held()) return;
    const bool showed = b->guestShowsItsBarToTheHost();
    b->askTheControllersAboutTheBar();
    b->tellTheHostIfItsBarWordChanged(showed);
}

+ (NSInteger)guestStatusBarStyleNow {
    Session* s = g_session;
    return s && s->bridge ? s->bridge->guestStatusBarStyleNow() : 0;
}

+ (BOOL)guestDrawsBehindItsBars {
    Session* s = g_session;
    return s && s->bridge && s->bridge->guestDrawsBehindItsBars() ? YES : NO;
}

+ (BOOL)barIsSeenThrough:(UIView*)bar {
    Session* s = g_session;
    return s && s->bridge && s->bridge->barIsSeenThrough((void*)bar) ? YES : NO;
}

+ (UIView*)groundOfABar:(UIView*)bar {
    Session* s = g_session;
    return s && s->bridge ? (UIView*)s->bridge->groundOfABar((void*)bar) : nil;
}

+ (BOOL)isAFixedSpace:(UIBarButtonItem*)item {
    Session* s = g_session;
    return s && s->bridge && s->bridge->isAFixedSpace((void*)item) ? YES : NO;
}

+ (BOOL)guestTurnsItself {
    // IOS32_TURN=1/0 forces the answer for a debugging session, the way
    // IOS32_SCREEN forces the screen. The two are the pair a landscape guest is
    // decided by and testing one without the other says nothing, so the
    // environment can reach both.
    if (const char* v = getenv("IOS32_TURN")) return *v == '1' ? YES : NO;
    // Except a guest whose screen follows its orientation, which was handed
    // the landscape rectangle and is drawing into it the right way up. Turning
    // its window as well is the same quarter turn applied twice: one such game
    // is Unity against the iOS 9.1 SDK, its window came out 568x320, and the
    // fit put that into a 190x338 slot -- the picture on its side with the
    // aspect ratio inverted. See guestScreen, which decides this by the app's
    // own SDK the way iOS decides it by link time.
    if (screenFollowsOrientation()) return NO;
    // Nor one that is being turned for a controller whose view is the one left in its window,
    // whatever it has said of the bar: see turnForTheControllerLeftInTheWindow.
    if (g_turned_for_a_later_one && g_turned_for_a_later_one == g_session_number) return NO;
    // Every landscape guest turns itself, because in its day there was no other
    // way to be landscape: UIScreen answered 320x480 to everyone (see
    // guestScreen) and UIKit did not rotate an app that had not asked to be
    // rotated, so an app that wanted the long side across drew it that way
    // itself. What it needs from here is the upright screen to draw into and
    // then a quarter turn of its window, which is the turn a person made by
    // holding the phone sideways.
    //
    // Asked of the running app rather than of the guest's own statement alone:
    // the statement is -[UIApplication setStatusBarOrientation:], which one
    // guest makes and another does not -- it reads the bar instead of setting
    // it. The plist covers the ones that only read, and orientationsFor:
    // already prefers the statement where there is one.
    //
    // Against the landscape pair rather than "not portrait", because there is a
    // third answer: a guest that sets the bar upside down names
    // PortraitUpsideDown, which is not landscape and must not be turned.
    const UIInterfaceOrientationMask mask =
        [self orientationsFor:(g_session ? g_session->app : nil)];
    return (mask & UIInterfaceOrientationMaskLandscape) != 0;
}

// The controller a guest window's interface hangs from, however the guest hung
// it there.
//
// `rootViewController` where the guest set one, and otherwise the responder
// behind the window's own subview, the first put in where there are more -- an
// app of this era ends its delegate with
// `[window addSubview:controller.view]` and leaves the property nil. See
// GuestChrome.adoptGuestRoots, which reaches the same controller the same way
// and for the same reason, and which runs *after* this: the question below has
// to be answered before the windows are placed.
static UIViewController* guestRootController() {
    for (UIWindow* w in [Ios32Runtime guestWindows]) {
        if (w.rootViewController) return w.rootViewController;
        if (void* const first = g_session->bridge->firstControllerIn((__bridge void*)w))
            return (__bridge UIViewController*)first;
    }
    return nil;
}

// Whether a guest window holds a view drawn with GL -- a CAEAGLLayer, which
// is a CAMetalLayer here unless the OpenGL ES backend made a real one. Only a
// few levels down: an app's drawing view is its window's child or that
// child's, and the walk is made at every settle until it is answered.
static bool guestWindowsDrawWithGL() {
    static Class const metal_layer = NSClassFromString(@"CAMetalLayer");
    static Class const eagl_layer = NSClassFromString(@"CAEAGLLayer");
    __block bool (^draws)(UIView*, int) = nil;
    draws = ^bool(UIView* v, int depth) {
        if ((metal_layer && [v.layer isKindOfClass:metal_layer]) ||
            (eagl_layer && [v.layer isKindOfClass:eagl_layer]))
            return true;
        if (depth >= 3) return false;
        for (UIView* sub in v.subviews)
            if (draws(sub, depth + 1)) return true;
        return false;
    };
    for (UIWindow* w in [Ios32Runtime guestWindows])
        if (draws(w, 0)) return true;
    return false;
}

// Whether `drawn`, a view that is not inside `other`, is seen in front of it.
static bool isSeenInFrontOf(UIView* drawn, UIView* other) {
    for (UIView* v = drawn; v; v = v.superview) {
        if (v.hidden || v.alpha <= 0.01) return false;
        UIView* const around = v.superview;
        if (![other isDescendantOfView:around]) continue;
        UIView* with = other;
        while (with && with.superview != around) with = with.superview;
        return with && [around.subviews indexOfObjectIdenticalTo:v] > [around.subviews indexOfObjectIdenticalTo:with];
    }
    return false;
}

// A GL view of the window's own, outside the root controller's view, as big
// as half the window -- or nil. UIKit only ever turned a controller's view,
// so a GL view the app put straight into its window beside the controller
// stayed upright, and the app turned its picture inside it. Only where the
// controller has nothing of its own to show: a guest's controller can hold
// its menu's buttons over its GL view, and those UIKit did turn. A view that
// draws with GL itself is something to show, whatever lies behind it: a
// guest's main nib can hold an EAGLView the app never makes a surface for,
// under the one its controller has from a nib of its own, and taken for the
// window's that one had the game given an upright screen for the picture it
// draws the long side across.
//
// And none of that where the GL view is in front of the controller's: what is seen is
// the GL view then, whatever lies behind it. A game puts the pages of its controllers
// into the window and brings its GL view to the front of them with
// -bringSubviewToFront:, for its title; its first controller accepts landscape and has
// a page full of labels. Given the landscape screen for that, the title came up on its
// side, with a page of the help beside it.
//
// Half the window, not all of it: this is asked mid-settle, while the window
// is still being given its shape, and an autoresizing view is between sizes.
// A guest's EAGLView can be 576x768 in a window of 1024x768 at the moment
// of asking, and 1024x768 a frame later.
static UIView* guestGLViewBesideTheController(UIViewController* vc) {
    // The controller's view as it is, never -view, which would load one.
    UIView* const vc_view = vc.viewIfLoaded;
    // The stand-in's layer is a CAMetalLayer; see metal_gl.
    static Class const metal_layer = NSClassFromString(@"CAMetalLayer");
    static Class const eagl_layer = NSClassFromString(@"CAEAGLLayer");
    bool shows = vc_view && !vc_view.hidden &&
                 ((metal_layer && [vc_view.layer isKindOfClass:metal_layer]) ||
                  (eagl_layer && [vc_view.layer isKindOfClass:eagl_layer]));
    for (UIView* sub in vc_view.subviews) shows |= !sub.hidden && sub.alpha > 0.01;
    // Wherever in the window it is, short of the controller's own tree: a
    // guest can put its EAGLView into a plain UIView and that into the window.
    struct Find {
        static UIView* gl(UIView* v, UIView* skip, CGFloat need, int depth) {
            if (!v || v == skip || depth > 4) return nil;
            const bool drawn_with_gl = (metal_layer && [v.layer isKindOfClass:metal_layer]) ||
                                       (eagl_layer && [v.layer isKindOfClass:eagl_layer]);
            if (drawn_with_gl && v.bounds.size.width * v.bounds.size.height >= need) return v;
            for (UIView* sub in v.subviews)
                if (UIView* found = gl(sub, skip, need, depth + 1)) return found;
            return nil;
        }
    };
    for (UIWindow* w in [Ios32Runtime guestWindows]) {
        const CGFloat need = 0.5 * w.bounds.size.width * w.bounds.size.height;
        for (UIView* sub in w.subviews)
            if (UIView* found = Find::gl(sub, vc_view, need, 0))
                if (!shows || isSeenInFrontOf(found, vc_view)) return found;
    }
    return nil;
}

// A root controller's view that will not take the turn UIKit gave it, or that
// its guest means to stay upright.
//
// Before iOS 8 UIKit turned a landscape app's interface by turning its root
// controller's view: a quarter turn through -setTransform:, with the bounds
// swapped round it. A view whose class answers -setTransform: itself and
// drops it stayed upright in the upright window, and the app turned its own
// world inside it. A guest's view can be that: its -setTransform: empty,
// its -setBounds: locked from -loadView on, and the guest reading UIScreen
// (768x1024 to a binary of its age), setting a 1536x2048 viewport once and
// rotating its 2048x1536 world a quarter into it. Given the landscape screen,
// such a window was made 1024x768 and today's UIKit framed the view to that
// without asking -setBounds:, so the storage came out 2048x1536 under the
// portrait viewport and the picture came up on its side.
//
// Asked only of a view whose guest class has its own -setTransform:, and
// asked by trying it, then putting back what it had: an override that passes
// the turn on is one UIKit turned. A framework view is never asked; UIKit's
// classes take the turn.
static UIView* guestViewRefusingTheTurn(UIViewController* vc) {
    UIView* const v = vc.viewIfLoaded;
    if (!v || !g_session || !g_session->bridge) return nil;
    // And one that would take it, whose guest has laid everything in it on
    // its side already.
    if (ios32::aViewIsLaidOutOnItsSide((__bridge void*)v)) {
        logf("ios32: the guest laid every subview of %s on its side by hand, so it draws its "
             "landscape in the upright view",
             class_getName(object_getClass(v)));
        return v;
    }
    if (!g_session->bridge->guestImplements((__bridge void*)v, "setTransform:")) return nil;
    const CGAffineTransform had = v.transform;
    v.transform = CGAffineTransformRotate(had, M_PI_2);
    const bool took = !CGAffineTransformEqualToTransform(v.transform, had);
    if (took) v.transform = had;
    logf("ios32: %s has a -setTransform: of its own, and a quarter turn %s",
         class_getName(object_getClass(v)), took ? "takes" : "is dropped");
    return took ? nil : v;
}

// The upright screen spec turned over, which is the shape an app UIKit rotated
// was actually drawing into. "320x480" becomes "480x320" and nothing else is
// touched; an unparseable spec is left exactly as it was.
static std::string turnedScreenSpec(const std::string& upright) {
    unsigned w = 0, h = 0;
    if (sscanf(upright.c_str(), "%ux%u", &w, &h) != 2) return upright;
    // The scale goes with it: turning the screen does not change it.
    const size_t at = upright.find('@');
    return std::to_string(h) + "x" + std::to_string(w) +
           (at == std::string::npos ? std::string() : upright.substr(at));
}

// The rotation question put to the guest's controller, and whether anybody
// answered it.
//
// The send is a callback like any other: it goes through the guest's
// trampoline, which waits for the guest turn and, if the turn does not come,
// declines the call and returns zero. Zero from
// -shouldAutorotateToInterfaceOrientation: is "no", so a controller nobody
// could ask read as one that refuses every orientation, and the question is
// put once a session. A guest can name no orientation and have a controller
// that accepts only landscape. Where its workers held the turn for the two
// seconds the settle waited, all four answers came back zero, and the menu
// stayed in the upright window with its right side cut off for the rest of the
// run.
//
// The turn is taken here first, for a quarter of a second at most, so a busy
// guest costs the main thread that rather than the trampoline's two seconds a
// question -- it is put again until it is answered. Held, the send's own wait
// passes straight through; the count is still compared, for a send that
// declines for a reason of its own.
static BOOL askGuestController(UIViewController* vc, SEL asks, long orientation) {
    ObjCBridge* const b = g_session ? g_session->bridge : nullptr;
    // The answer is read as the byte a guest's BOOL is, and is YES when it is
    // not zero; see guestBoolAsThisSides.
    if (!b) return ((GuestBOOL (*)(id, SEL, long))objc_msgSend)(vc, asks, orientation) != 0;
    // A controller with no method of the guest's for the question is asked
    // outright: UIKit answers for it, no guest code runs, and there is no
    // turn to wait for. A plain UIViewController as a window's root was
    // "busy" while a worker of the guest's held the turn, the judgement was
    // put off half a second, and the settle that had asked went on to give
    // the window the landscape screen's size in the meantime -- the guest's
    // GL view laid out for it, and laid out again when the answer came. As
    // -supportedInterfaceOrientations is asked below: only where the guest
    // answers it is the turn taken.
    if (!b->guestImplements((__bridge void*)vc, sel_getName(asks)))
        return ((GuestBOOL (*)(id, SEL, long))objc_msgSend)(vc, asks, orientation) != 0;
    GuestTurn turn(*b, 0.25);
    if (!turn.held()) {
        g_rotation_unanswered = true;
        return NO;
    }
    const uint64_t before = b->mainDeclinedCalls();
    const BOOL said =
        ((GuestBOOL (*)(id, SEL, long))objc_msgSend)(vc, asks, orientation) != 0;
    if (b->mainDeclinedCalls() != before) g_rotation_unanswered = true;
    return said;
}

// The landscape an app of before iOS 6 is held in whose controller refuses
// `now`, the one its plist names, or 0 for a controller that has none.
//
// The other landscape is asked before the app is taken for one that turns its
// own world. Before iOS 6 the plist only set where the status bar began, and
// the controller was asked again each time the device was turned; one that
// accepts the other landscape and neither portrait was turned to it the
// moment the device was held that way, and that is the only way such an app
// was ever the right way up. An SDK's controller can read
// UIInterfaceOrientation from its own plist and accept the orientation with
// the number the *device* orientation of that name has -- LandscapeLeft
// named, and yes to 3 alone, which is UIInterfaceOrientationLandscapeRight.
// Refused the one question it was put, its guest was left a portrait window
// turned by the launcher: a picture 480 wide in 320 points, on its side, with
// the right-hand third of it -- the menu's buttons -- off the edge and out of
// reach. Which answers hold an app in the other landscape is
// landscapeARefusingControllerIsHeldIn's to say; it is nought for a
// controller that also accepts a portrait, which is left as it was. Only a
// binary from before iOS 6, whose UIKit asked this. A question the guest was
// too busy for leaves g_rotation_unanswered up, and 0 is then no answer.
static long otherLandscapeARefusalIsHeldIn(UIViewController* vc, SEL asks, long now) {
    if ((now != UIInterfaceOrientationLandscapeLeft &&
         now != UIInterfaceOrientationLandscapeRight) ||
        !guestLinkedBefore(g_session->app.directory, 6.0))
        return 0;
    const long other = now == UIInterfaceOrientationLandscapeLeft
                           ? UIInterfaceOrientationLandscapeRight
                           : UIInterfaceOrientationLandscapeLeft;
    const bool accepts_other = askGuestController(vc, asks, other);
    const bool accepts_upright =
        askGuestController(vc, asks, UIInterfaceOrientationPortrait) ||
        askGuestController(vc, asks, UIInterfaceOrientationPortraitUpsideDown);
    if (g_rotation_unanswered) return 0;
    return ios32::landscapeARefusingControllerIsHeldIn(now, accepts_other, accepts_upright);
}

// The landscape an app of before iOS 6 that names no orientation is in whose
// controller refuses both ways up, or 0 for one that takes either, or neither
// landscape. LandscapeLeft is asked for first and is the answer of one that
// takes both, as on an iPhone 5 held upright (fw.turned.gl of a bundle linked
// with 4.3, which names all four or nothing). A question the guest was too busy
// for leaves g_rotation_unanswered up, and 0 is then no answer.
static long landscapeOfAControllerThatRefusesPortrait(UIViewController* vc, SEL asks) {
    auto accepts = [&](long o) { return askGuestController(vc, asks, o) != NO; };
    const bool upright = accepts(UIInterfaceOrientationPortrait) ||
                         accepts(UIInterfaceOrientationPortraitUpsideDown);
    const bool left = !upright && accepts(UIInterfaceOrientationLandscapeLeft);
    const bool right = !upright && !left && accepts(UIInterfaceOrientationLandscapeRight);
    if (g_rotation_unanswered) return 0;
    return left ? UIInterfaceOrientationLandscapeLeft
                : right ? UIInterfaceOrientationLandscapeRight : 0;
}

// And the host turned to it.
//
// The guest is told the landscape its controller accepts from here on, and
// the host is turned to it as the held-sideways arm of the settle turns its
// app's: the plist's landscape is the one way up this controller will not
// have. Kept as the orientation the host is turned by too, where the guest's
// own statement is kept, so that a later settle does not turn the host back
// by the plist; a guest that sets the bar itself still has the last word.
static void turnTheHostToTheOtherLandscape(UIViewController* vc, long now, long held_in) {
    setGuestDeclaredOrientation((int)held_in);
    if (ios32::theGuestsWordStands()) ios32::noteTheGuestWasTurnedTo((int)held_in);
    const UIInterfaceOrientationMask mask =
        static_cast<UIInterfaceOrientationMask>(1u << held_in);
    g_declared_mask = mask;
    logf("ios32: %s refuses orientation %ld, which the app began in, accepts "
         "orientation %ld and refuses portrait, so a person held it that way and "
         "UIKit turned it; %s is told orientation %ld and the host is turned",
         object_getClassName(vc), now, held_in, g_session->app.identifier.UTF8String,
         held_in);
    if (g_orientation_handler) {
        void (^handler)(UIInterfaceOrientationMask) = [g_orientation_handler retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            handler(mask);
            [handler release];
        });
    }
}

// What follows a question nobody answered: nothing is decided, and the
// question is put again a moment later by a settle of its own -- the settle
// that asked may be the last one the launch makes. True when the caller is to
// stop there. Bounded, because a guest that holds the turn for good would
// otherwise be asked for good; after that the zero stands, as it always did.
static bool rotationWentUnanswered(UIViewController* vc) {
    if (!g_rotation_unanswered) return false;
    g_rotation_unanswered = false;
    constexpr int kRetries = 20;
    if (++g_rotation_retries > kRetries) {
        logf("ios32: %s was asked which way up it runs %d times and the guest "
             "never took the question; its silence is taken as a no",
             object_getClassName(vc), kRetries + 1);
        return false;
    }
    g_asked_controller_rotation = false;
    logf("ios32: %s could not be asked which way up it runs; the guest was busy "
         "and declined it, so nothing is decided and it is asked again in 0.5 s",
         object_getClassName(vc));
    const uint64_t session = g_session_number;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (!g_session || g_session_number != session || g_asked_controller_rotation)
            return;
        if (g_settle_handler) {
            g_settle_handler();
        } else {
            [Ios32Runtime reconsiderGuestRotationWithTurnedFurniture:NO];
        }
    });
    return true;
}

// Whether a root controller's yes to the landscape its guest is in leaves
// the app one that turns its own picture, in the upright view it started
// with. True when the settle is to stop there: the app is settled so, or the
// guest was too busy to be asked and nothing is decided yet.
//
// A yes to the landscape the guest itself put the bar in is not yet a view
// UIKit turned. A plist that lists Portrait and names no landscape to launch
// in started the app upright on a phone of its day, with its root view
// upright and nothing turned; an app that then sets the bar to a landscape
// is announcing a turn it makes itself, and a controller that accepts
// Portrait and, of the landscapes, only the one the bar is in is answering
// about the bar. A guest's GL view can be its root controller's view, the
// guest setting its viewport once from the screen's size, short side first,
// turning its picture a quarter inside that and setting the bar to
// LandscapeLeft, and its controller accepting 1 and 4. Taken at its yes
// it was given the landscape screen, its view was laid 480x320, the
// drawable made again at 960x640 under a 640x960 viewport, and the picture
// lay on its side in a square of the window. It is left an app that turns
// its own world: the upright screen it has, its window turned by the
// launcher, and the view as it started -- the bridge is told too, so that
// it neither turns that controller's view nor tells it of a turn (see
// keepTheUprightViewOf). A controller that accepts the other landscape as
// well is one UIKit turned whichever way the device was held, and goes on
// as before. Which answers
// these are is aGuessedLandscapeIsTheGuestsOwnTurn's to say; only a binary
// from before iOS 6, whose UIKit asked this.
static bool aYesLeavesTheGuestItsOwnTurn(UIViewController* vc, SEL asks,
                                         UIInterfaceOrientation now) {
    if (now != UIInterfaceOrientationLandscapeLeft && now != UIInterfaceOrientationLandscapeRight)
        return false;
    NSString* const directory = g_session->app.directory;
    const bool before_6 = guestLinkedBefore(directory, 6.0);
    const bool starts_upright =
        guestDeclaresNoOrientation(directory) &&
        (guestSupportedOrientationMask(directory) & UIInterfaceOrientationMaskPortrait) != 0;
    const bool said_landscape = guestSaidLandscape();
    // The controller is asked the other two only where they could decide.
    if (!ios32::aGuessedLandscapeIsTheGuestsOwnTurn(before_6, starts_upright, said_landscape,
                                                    true, false))
        return false;
    const long other = now == UIInterfaceOrientationLandscapeLeft
                           ? UIInterfaceOrientationLandscapeRight
                           : UIInterfaceOrientationLandscapeLeft;
    const bool accepts_portrait = askGuestController(vc, asks, UIInterfaceOrientationPortrait);
    const bool accepts_other = askGuestController(vc, asks, other);
    if (rotationWentUnanswered(vc)) return true;
    if (!ios32::aGuessedLandscapeIsTheGuestsOwnTurn(before_6, starts_upright, said_landscape,
                                                    accepts_portrait, accepts_other))
        return false;
    g_asked_controller_rotation = true;
    ios32::keepTheUprightViewOf((__bridge const void*)vc);
    logf("ios32: %s set the bar to orientation %ld itself under a plist that started it "
         "upright, and %s accepts portrait and no landscape but that one, so it turns "
         "its own picture in the upright view it started with; its window is turned "
         "and the view is left as it is",
         g_session->app.identifier.UTF8String, (long)now, object_getClassName(vc));
    return true;
}

// Whether `vc`, a controller of a class of the guest's in a binary from before
// iOS 6, accepts neither landscape, so that UIKit left its view upright
// whatever the plist said.
//
// On an iPhone 5 (tools/devprobe's fw.turned.refused.gl) UIKit asked such a
// controller for every orientation as its view went into the window, had a no
// to each, turned nothing and left the status bar portrait: the view stayed
// 320x568 in an upright window for good. A game that then draws a landscape
// menu draws it a quarter round in that view, for a person who holds the phone
// sideways.
//
// Asked only of a controller that UIKit's turn has not reached already (a no
// after a yes never undid one: see controllerTurnedTo), and once: the settles
// go on for as long as the app runs, and a guest hears each question. A guest
// too busy to be asked has refused nothing, and leaves g_rotation_unanswered up.
static bool refusesBothLandscapes(UIViewController* vc) {
    static uint64_t asked_in = 0;
    static const void* asked_of = nullptr;
    if (asked_in == g_session_number && asked_of == (__bridge const void*)vc) return false;
    SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);
    if (!guestLinkedBefore(g_session->app.directory, 6.0) || ![vc respondsToSelector:asks] ||
        g_session->bridge->controllerTurnedTo((__bridge const void*)vc,
                                              ios32::hostInterfaceOrientation()))
        return false;
    const bool accepts = askGuestController(vc, asks, UIInterfaceOrientationLandscapeLeft) ||
                         askGuestController(vc, asks, UIInterfaceOrientationLandscapeRight);
    if (g_rotation_unanswered) return false;
    asked_in = g_session_number;
    asked_of = (__bridge const void*)vc;
    return !accepts;
}

// Whether UIKit of the guest's day turned `controller`'s view to the landscape
// its interface is in.
//
// A view a controller owns was taken for one UIKit had turned, and owned is
// not turned. Before iOS 6 the whole of the decision was the controller's
// -shouldAutorotateToInterfaceOrientation:, and a controller without one
// accepted portrait and nothing else: its view stayed upright in the upright
// window for good, and an app that wanted the long side across drew its world
// a quarter round into it. A guest can hang its menus from a navigation
// controller that accepts landscape and put the GL view of a second
// controller, which has no such method, straight into the window when play
// begins. Counted as turned, that view was laid 480x320 with nothing noted,
// and the portrait picture landed sideways in two thirds of the window.
//
// And a root is not turned for being the root, nor a later SDK's controller
// for being one. A window the guest gave no root has one here because the
// launcher adopted the controller of the first controller-backed view in it
// (GuestChrome.adoptGuestRoots); the device's window had none. From iOS 6
// UIKit turned a window's root view controller and what that presented, and
// a controller whose view was added to the window with -addSubview: was not
// turned at all; before iOS 6 such a controller was turned where it accepted
// the orientation, like any other. An iPad guest linked against iOS 6 can add
// its controller's view to its window and set no root, with a controller that
// has no rotation method of either year, so on every device its GL view stayed
// 768x1024 and the guest turned its world into it. Its controller answered
// yes here twice over -- "linked from iOS 6" before the launcher adopted it,
// "the window's root" after -- so the view was laid 1024x768 with nothing
// noted: the portrait picture on its side in three quarters of the window,
// and its buttons a quarter turn from the touches. Whose turn it is by the
// SDK, the root and who set it is ios32::whoseTurnAControllersViewIs's to
// say. A guest linked from iOS 8 is asked none of it: its window is the
// landscape's own shape, and nothing in it was turned or left upright.
//
// Nor is the root the guest set turned whatever it says, on iOS 6 and 7: UIKit
// turned a root's view through its autorotation and asked the root
// -shouldAutorotate first. A guest linked against iOS 6.1 can play from a
// root whose -shouldAutorotate answers no from iOS 6 on, and draw its
// world a quarter round into the 640x1136 surface of a GL view UIKit left
// 320x568; read as a root UIKit had turned, the view had the landscape
// window's shape with nothing noted, and the picture was squeezed into it.
// So that root is asked, where the guest has a -shouldAutorotate of its
// own: UIKit's answers yes.
//
// Yes wherever nothing says otherwise, which is what was assumed of every
// controller before:
//  - the window's root controller where the guest set it, whose turn the
//    settle and the bridge decide between them; see
//    +reconsiderGuestRotationWithTurnedFurniture: and
//    ObjCBridge::tellControllerWhichWayUp -- unless, on iOS 6 or 7, it
//    answers -shouldAutorotate with a no;
//  - from iOS 6, a controller another presented;
//  - from iOS 8, every controller;
//  - before iOS 6, a controller of no class of the guest's: UIKit's own take
//    the turn;
//  - an interface that is not in a landscape, where nothing was turned;
//  - a controller the bridge has turned to this orientation already. A no
//    from it later is a controller declining to turn again; see
//    controllerTurnedTo;
//  - a question the guest was too busy to take. That is no answer, and it is
//    put again the next time somebody asks.
// No from iOS 6 for every other controller, which UIKit's turn never reached,
// and for a root that refuses to autorotate; and before iOS 6 for a
// controller that does not answer the question at all, and for one that
// refuses the orientation the interface is in.
//
// An answer is kept with the controller, for the orientation it was given
// for: this is asked at every settle, and a controller is not to be put the
// question each time. A root the guest sets later, and a controller
// presented later, are answered before what was kept is read, and the
// answer to the later question is kept apart from the others: a controller
// that was not the root when it was first judged may be the root now.
//
// IOS32_TURN_OWNER=0 answers yes for every controller, as before that;
// IOS32_TURN_ADOPTED=0 answers for an adopted root and a later SDK's
// controller as before this, and IOS32_TURN_REFUSED_ROOT=0 for the root the
// guest set.
// Looks for the scene in the orientation a queued turn of the host was
// decided for, every quarter second until it is there, so that the answer
// given ahead of the scene ends when the scene can give it and not at the
// guest's next question, which may be minutes later and about another turn.
// Seeing it is ios32::aTurnOfTheHostIsAwaited's to do. A turn that has not
// come after `tries` looks is left as it is: the app has the landscape
// screen all the same, and the answer goes with that.
static void watchTheTurnLand(int tries) {
    if (tries <= 0 || !ios32::aTurnOfTheHostIsAwaited(ios32::sceneInterfaceOrientation())) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ watchTheTurnLand(tries - 1); });
}

static char kTurnsItsViewAnswer;
static char kAutorotatesAnswer;

+ (void)settleViewsLeftUprightInWindow:(UIWindow*)window {
    if (g_session && g_session->bridge)
        g_session->bridge->settleViewsLeftUpright((__bridge void*)window);
}

+ (BOOL)controllerTurnsItsView:(UIViewController*)controller inWindow:(UIWindow*)window {
    if (!controller || !g_session || !g_session->bridge) return YES;
    static const bool off = [] {
        const char* v = getenv("IOS32_TURN_OWNER");
        return v && *v == '0';
    }();
    if (off) return YES;
    if (ios32::itsWindowNeverHeardOf((__bridge const void*)controller)) return NO;
    const bool root = window.rootViewController == controller;
    const bool adopted = root && ios32::isARootTheLauncherAdopted(
                                     (__bridge const void*)window,
                                     (__bridge const void*)controller);
    const ios32::ViewsTurn whose = ios32::whoseTurnAControllersViewIs(
        guestLinkedBefore(g_session->app.directory, 6.0),
        guestLinkedBefore(g_session->app.directory, 8.0), root, adopted,
        controller.presentingViewController != nil);
    if (whose == ios32::ViewsTurn::kUIKits) return YES;
    const bool asked_then = whose == ios32::ViewsTurn::kTheErasQuestion;
    const bool asked_since = whose == ios32::ViewsTurn::kTheLaterQuestion;
    ObjCBridge* const b = g_session->bridge;
    // UIKit's own -shouldAutorotate answers yes; only a guest's is put.
    if (asked_since && !b->guestImplements((__bridge void*)controller, "shouldAutorotate"))
        return YES;
    if (asked_then) {
        const std::string& prefix = b->classPrefix();
        bool of_the_guest = false;
        for (Class c = object_getClass(controller); c && !of_the_guest;
             c = class_getSuperclass(c))
            of_the_guest = strncmp(class_getName(c), prefix.c_str(), prefix.size()) == 0;
        if (!of_the_guest) return YES;
    }
    const long now = ios32::hostInterfaceOrientation();
    if (now != UIInterfaceOrientationLandscapeLeft && now != UIInterfaceOrientationLandscapeRight)
        return YES;
    if (b->controllerTurnedTo((__bridge const void*)controller, now)) return YES;
    // Twice the orientation, and one more for a yes.
    const void* const answer = asked_since ? &kAutorotatesAnswer : &kTurnsItsViewAnswer;
    NSNumber* const kept = objc_getAssociatedObject(controller, answer);
    if (kept && kept.longValue / 2 == now) return kept.longValue % 2 ? YES : NO;
    // The later question takes no orientation, and the one passed with it
    // is not read.
    SEL asks = asked_since ? @selector(shouldAutorotate)
                           : @selector(shouldAutorotateToInterfaceOrientation:);
    // A controller with no opinion is one UIKit never turned, and from iOS 6
    // UIKit did not ask this one for it.
    const bool has_an_opinion =
        asked_since || (asked_then && [controller respondsToSelector:asks]);
    BOOL turns = NO;
    if (has_an_opinion) {
        // A declined question is no answer; the mark askGuestController leaves
        // is for the settle's own asking and is put back as it was.
        const bool pending = g_rotation_unanswered;
        turns = askGuestController(controller, asks, now);
        const bool unanswered = g_rotation_unanswered && !pending;
        g_rotation_unanswered = pending;
        if (unanswered) return YES;
    }
    objc_setAssociatedObject(controller, answer, @(now * 2 + (turns ? 1 : 0)),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!turns && asked_since) {
        logf("ios32: %s is the root its guest set and answers -shouldAutorotate with a "
             "no, so UIKit of iOS 6 and 7 never turned its view",
             object_getClassName(controller));
    } else if (!turns && !asked_then) {
        logf("ios32: %s is %s and nothing presented it, so UIKit from iOS 6 never "
             "turned its view",
             object_getClassName(controller),
             adopted ? "its window's root by the launcher's doing, not the guest's"
                     : "not its window's root");
    } else if (!turns) {
        logf("ios32: %s is %s and %s orientation %ld, so UIKit never turned its view",
             object_getClassName(controller),
             adopted ? "its window's root by the launcher's doing, not the guest's"
                     : "not its window's root",
             has_an_opinion ? "refuses" : "was never asked about", now);
    }
    return turns;
}

+ (void)reconsiderGuestRotationWithTurnedFurniture:(BOOL)furnitureTurned {
    // Whether this app is one UIKit turned, asked of the app itself and in the
    // words UIKit used.
    //
    // guestIsLandscapeOnly answers this from the bundle, and for some guests
    // the bundle cannot answer it at all. Two guests can
    // both declare `UIInterfaceOrientation = LandscapeRight`, both ship a
    // MainWindow.nib holding a 320x480 window, and both ship a view
    // controller nib holding one empty full-screen 320x460 view and nothing
    // else. Every byte the launcher can read before the app runs says the same
    // thing about the two, and they need opposite treatment: one turns
    // its own world and its window is turned back, the other lays a 480x320
    // world out flat and needs the landscape screen. Turned as well, the
    // second's screen comes up a quarter turn out, reading up the
    // side of the display with its right-hand third off the edge.
    //
    // What separates them is what the era's UIKit asked before it turned an
    // app's view: -shouldAutorotateToInterfaceOrientation:. A controller that
    // said yes had its view given the swapped bounds and a quarter turn, and
    // the app then built a landscape interface inside it -- which is exactly
    // what the app laid out flat does, and others besides. A
    // controller that said no was never turned, so an app that wanted the long
    // side across had to turn itself -- which is exactly what the other does,
    // and its controller returns NO for every orientation there is: `movs r0,
    // #0; bx lr`, the whole method.
    //
    // Asked here rather than at the boot because there is nowhere earlier to
    // ask it: the controller is made by the app's own main nib, so it does not
    // exist until the app is running. The cost of the late answer is that the
    // window is placed once the wrong way and then again the right way, inside
    // the same settle -- see GuestChrome.settleGuestWindows, which calls this
    // before it places anything.
    //
    // In the orientation the interface is actually in, which is the argument
    // ObjCBridge::tellControllerWhichWayUp uses for the same question, so the
    // answer here and the callbacks the guest has already had agree. The apps
    // of the era are not fussy about which landscape they name -- a guest can
    // declare LandscapeRight in its plist with a controller that accepts only
    // orientation 3, which is LandscapeLeft -- and the one that is true of the
    // running app is the one it is being shown in.
    if (g_asked_controller_rotation || !g_session) return;
    // Nor once it has been settled the other way: a guest given the upright
    // screen because it turns its own world keeps it, and a controller that
    // appears later -- an SDK's modal panel, such as Crystal's -- is not one
    // UIKit turned the app's interface by.
    if (guestTurnedItselfAfterAll()) return;
    // The environment still wins, exactly as it does in guestTurnsItself and
    // screenOverride: a debugging session that has forced the pair must not
    // have one of them taken back.
    if (getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;
    // And the other way round: an app the boot put on the landscape screen,
    // because its plist names landscape and nothing else, that turns its own
    // world all the same. UIKit only ever turned a view controller's view, so
    // an app with none had nothing turned for it, whatever its plist said --
    // and one that then sets the bar to landscape is announcing the turn it
    // is about to make itself. cocos2d 0.99's -[CCDirector
    // setDeviceOrientation:] is that call: a guest can put its EAGLView
    // straight into its window and have its director rotate the projection,
    // and given the landscape screen as well, such a view was turned a second
    // time and the picture came up a quarter of it off the edge. Asked once
    // the window holds something, so that "no controller" means none rather
    // than none yet.
    if (screenFollowsOrientation()) {
        bool built = false;
        for (UIWindow* w in [Ios32Runtime guestWindows])
            if (w.rootViewController || w.subviews.count) built = true;
        if (!built) return;
        // Saying so is one way to tell; drawing with GL in a window no
        // controller owns, in a binary from before iOS 8, is the other. An
        // app of that age had a portrait window whatever its plist said, and
        // with no controller nothing turned anything for it, so a GL world
        // that came out landscape was one the app turned itself -- by asking
        // the device rather than by setting the bar. A guest can be just
        // that: no controller at all, its own renderer handed
        // -setDeviceOrientation: and rotating the projection to match, and
        // given the landscape screen its menus came up on their side. Only
        // with a drawing view in the window, because a splash image put
        // there before the app's controller is made also leaves "no
        // controller" true for a while, and such an app is one UIKit turns. And
        // only with no controller at all: one that has a controller and never
        // says landscape is left to the controller's rotation, as before --
        // such a guest's controller is turned the way UIKit turned it,
        // and asked the refusal question below it would have lost that turn.
        // A controller of UIViewController's own class, in a binary from
        // before iOS 6, is no controller for this: its own
        // -shouldAutorotateToInterfaceOrientation: accepted portrait alone,
        // so UIKit never turned what it held (aControllerUIKitNeverTurned),
        // and the refusal below is its answer of the day, not today's
        // UIKit's. The main nib asks the same of a controller it holds (see
        // mainNibIsAWindowNobodyTurned); this is for one made in code.
        //
        // Nor is a controller of the guest's that refuses both landscapes,
        // where the app draws with GL and nothing below tells it apart: see
        // refusesBothLandscapes. A guest can answer no to every orientation,
        // never set the bar, and draw its menu a quarter round in the upright
        // view that leaves it; on the landscape screen that view was laid
        // 480x320 and the menu came up on its side, cut off above and below.
        //
        // And the third: a controller that UIKit did turn, beside a GL view of
        // the window's own that it never did. A guest's main nib can put its
        // EAGLView straight into the window and its app delegate -- a view
        // controller as well -- add its own empty view beside it; the engine
        // asks the device which way up it is and rotates the projection to
        // match. Given the landscape screen, the GL view was landscape too and
        // the picture came up on its side. Before iOS 8 only, for the same
        // reason as the line above it: a later app's window followed the
        // screen round.
        const bool old_binary = guestLinkedBefore(g_session->app.directory, 8.0);
        UIViewController* const owner = guestRootController();
        const bool plain = owner && [owner class] == [UIViewController class];
        UIView* const beside = old_binary && owner ? guestGLViewBesideTheController(owner) : nil;
        // And the fourth: a controller UIKit would have turned whose view
        // will not be turned. See guestViewRefusingTheTurn.
        UIView* const stays =
            old_binary && owner && !beside ? guestViewRefusingTheTurn(owner) : nil;
        const bool refuses = owner && !plain && !beside && !stays && !guestSaidLandscape() &&
                             guestWindowsDrawWithGL() && refusesBothLandscapes(owner);
        if (rotationWentUnanswered(owner)) return;
        const bool owner_turned_nothing =
            owner && ios32::aControllerUIKitNeverTurned(
                         plain || refuses, guestLinkedSdk(g_session->app.directory));
        if (!guestSaidLandscape() &&
            !(old_binary && (!owner || owner_turned_nothing) && guestWindowsDrawWithGL()) &&
            !beside && !stays)
            return;
        g_asked_controller_rotation = true;
        // Unless what it draws in has had its quarter turn already. A view
        // the app made upright, filling an upright window, is turned with it
        // when the launcher moves the app to the landscape screen -- and an
        // upright view turned a quarter is exactly what the turned window
        // below would give it. Moving it now would change nothing it shows,
        // and it would undo a settle the app has already laid itself out
        // under. A guest that starts its engine from its view's -layoutSubviews
        // and sets the bar to landscape while doing so was laid out a second
        // time by the move: the engine started over with a 0x0 canvas and
        // threw before its first frame.
        if (furnitureTurned) {
            logf("ios32: %s says it is landscape with no controller, but the "
                 "view it draws in is turned already; left as it is",
                 g_session->app.identifier.UTF8String);
            return;
        }
        // Or one that refuses the landscape it says it is in. Before iOS 6
        // that question was the whole of what UIKit asked a controller before
        // turning it, so a no is a controller UIKit left upright -- and an app
        // that says landscape all the same turns its own view. An iPad guest
        // can name LandscapeRight alone, with a root controller that
        // answers no and a -viewWillAppear: that puts a quarter turn on its GL
        // view itself; given the landscape screen as well, the menu came up on
        // its side with a third of it off the edge. A later SDK's UIKit never
        // asks this, so its answer means nothing there.
        //
        // Not a controller that has said yes already. The bridge asked it the
        // same question when it came on screen and, on a yes, gave it the
        // rotation callbacks and the turn (see tellControllerWhichWayUp); a no
        // from it later is UIKit's "do not turn from here", which never undid
        // a turn made. An iPad guest's root controller can answer no to every
        // orientation while an SDK's overlay is up, and that SDK set the bar
        // to the landscape it is already in on the way -- asked then, the guest
        // read as one that turns its own world, and its window went on its
        // side for the rest of the session.
        UIViewController* root = guestRootController();
        bool refused = false;
        if (root && guestLinkedBefore(g_session->app.directory, 6.0)) {
            SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);
            const long want = ios32::hostInterfaceOrientation();
            if ([root respondsToSelector:asks] &&
                !g_session->bridge->controllerTurnedTo((__bridge const void*)root, want)) {
                refused = (root == owner && owner_turned_nothing) ||
                          !askGuestController(root, asks, want);
            }
        }
        if (rotationWentUnanswered(root)) return;
        if (root && !refused && !beside && !stays) return;
        guestTurnsItselfAfterAll();
        logf("ios32: %s has %s and %s, so it turns its own "
             "world; it gets the upright screen and its window is turned",
             g_session->app.identifier.UTF8String,
             beside ? "a GL view of the window's own beside its controller"
             : refused && owner_turned_nothing
                 ? refuses ? "a view controller that refuses both landscapes"
                           : "a view controller of UIViewController's own class, which "
                             "UIKit before iOS 6 never turned"
             : refused ? "a view controller that refuses the turn"
             : stays ? "a controller's view that stays upright"
                     : "no view controller for UIKit to have turned",
             guestSaidLandscape() ? "says it is landscape"
             : stays ? "keeps that view upright"
                     : "draws with GL in a binary from before iOS 8");
        return;
    }
    // An app that says nothing about which way up it runs, whose controller
    // UIKit would only ever have shown landscape. Before iOS 6 the plist could
    // name nothing and the root controller's
    // -shouldAutorotateToInterfaceOrientation: was the whole of the decision:
    // held upright, a controller that refuses portrait was left as it was;
    // held sideways, UIKit turned it. A person holds such an app sideways,
    // because that is the only way it is the right way up. A guest that
    // names no orientation, with a menu's controller that accepts only
    // landscape, had its 1024x768 menu come up in the upright window with its
    // right-hand quarter off the edge and white below it. It gets the
    // landscape screen, as an app UIKit turned does, and the host is turned
    // to the landscape it accepts. A GL view of the window's own beside the
    // controller changes nothing in that: on an iPhone 5 the controller is
    // asked and turned all the same and the GL view stays as it was on the glass
    // (fw.asked.gl), which GuestTransition.keepFurnitureToTheGlass does here.
    //
    // Nor once it has said a landscape itself and been laid out for it in the
    // upright screen. A baseball game sets the bar to LandscapeRight as it
    // starts, and upright for its news page, which it turns back inside its
    // turned view: asked again there, it was given the landscape screen under
    // the page, which came up small and upside down.
    const bool by_its_controller = guestDeclaresNoOrientation(g_session->app.directory) &&
                                   guestLinkedBefore(g_session->app.directory, 6.0);
    if (by_its_controller && [self guestTurnsItself] && guestSaidLandscape() && guestRootController())
        g_turned_by_its_own_word = true;
    if (by_its_controller && ![self guestTurnsItself] && !g_turned_by_its_own_word) {
        UIViewController* vc = guestRootController();
        // Nothing to ask yet; the next settle asks again.
        if (!vc) return;
        g_asked_controller_rotation = true;
        SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);
        // The answer this arm gives stands in for one given as the view went
        // into its window, which was the scene's to come: see
        // onGuestControllerViewInItsWindow.
        const auto notHeldSideways = [] { ios32::forgetTheTurnOnItsWay(); };
        if (![vc respondsToSelector:asks]) return notHeldSideways();
        // And where the controller's own interface is drawn with GL, the
        // same. For a while it was not: a GL view that had made its storage
        // already was taken for one that had measured itself for good, after
        // a guest's cocos2d view -- its root controller's own view, given
        // storage at 320x480 before it was in a window at all -- went
        // 480x320 to 800x800 to 960x640 inside a 480x320 window after the
        // move, with the picture its black top-left quarter. That was not
        // the engine failing to follow; the view measures again at every
        // -layoutSubviews, as a root view on a device had to. It was this:
        // the host is turned below, UIKit's rotation of the scene sends the
        // window's root controller -willRotateToInterfaceOrientation:, and
        // the cocos2d template's writes the screen's size times the content
        // scale factor into the view there -- 960x640 on a screen of scale
        // two. UIKit's turn of the day set the bounds after that callback;
        // today's only turns the window with the scene, 480x320 to 320x480,
        // and the launcher's settle gives it 480x320 again, and the view
        // went through both by its autoresizing mask from the size the
        // callback had left: 800x800, then 960x640. The size is put back as
        // the callback is left now (see ToldSizeGuard), so there is nothing
        // to keep such an app upright for. Left upright for its storage,
        // every guest of the template -- a controller that
        // accepts the two landscapes and nothing else, under a plist that
        // says nothing -- drew a landscape scene in an upright window, its
        // right-hand third off the edge.
        const long landscape = landscapeOfAControllerThatRefusesPortrait(vc, asks);
        if (rotationWentUnanswered(vc)) return;
        if (!landscape) return notHeldSideways();
        const bool right = landscape == UIInterfaceOrientationLandscapeRight;
        Ios32AppEntry* app = g_session->app;
        // What the guest has said already survives the screen change, which
        // clears it as launch state: a cocos2d director may have set the bar to
        // landscape a moment before, and a GL view made later is measured
        // against that statement. See turnToTheWindow.
        const bool said = guestSaidLandscape();
        setScreenOverride(turnedScreenSpec(guestScreen(app.directory)));
        setScreenFollowsOrientation(true);
        setScreenBoundsUpright(guestLinkedBeforeIOS8(app.directory));
        keepGuestSaidLandscape(said);
        logf("ios32: %s leaves its orientation to its controller and %s refuses "
             "portrait and accepts landscape, so a person held it sideways; it gets "
             "the landscape screen and the host is turned",
             app.identifier.UTF8String, object_getClassName(vc));
        const UIInterfaceOrientationMask mask = right ? UIInterfaceOrientationMaskLandscapeRight
                                                      : UIInterfaceOrientationMaskLandscapeLeft;
        if (g_orientation_handler) {
            // The turn is queued, and the guest may be inside its launch
            // callback still, where this arm is reached from
            // -makeKeyAndVisible: what it asks about its orientation before
            // the scene has turned is answered with the landscape decided
            // here, as UIKit had turned it inside that send. After the
            // screen's settings above, which forget the last one. See
            // ios32::noteTheHostIsBeingTurnedTo.
            ios32::noteTheHostIsBeingTurnedTo(right ? UIInterfaceOrientationLandscapeRight
                                                    : UIInterfaceOrientationLandscapeLeft);
            void (^handler)(UIInterfaceOrientationMask) = [g_orientation_handler retain];
            dispatch_async(dispatch_get_main_queue(), ^{
                handler(mask);
                [handler release];
                watchTheTurnLand(40);
            });
        }
        return;
    }
    // An app of iOS 6 or 7 whose plist leaves the way up to its root
    // controller, and whose root controller holds it to landscape. From iOS 6
    // -shouldAutorotateToInterfaceOrientation: was no longer asked: the
    // orientations an app ran in were the plist's array and the root
    // controller's -supportedInterfaceOrientations taken together, and UIKit
    // launched the app in one both allowed and turned the root view for it.
    // A guest's array can name both landscapes and Portrait, as its editor's
    // boxes were ticked, with a root controller that answers the two
    // landscapes; on its device it was landscape and nothing else. Here the two
    // halves of the launcher read the array apart: the host's mask found a
    // portrait in it and stayed upright, the guest's orientation was the
    // first one named, a landscape, and so the window was turned as for an
    // app that turns its own world -- a small band on its side in the middle
    // of an upright screen, with a scene laid out for the full width.
    //
    // So the root is asked, with the guest turn held as every question here
    // is, and only a root the guest wrote the answer for: UIKit's own answer
    // is today's and says nothing about that app. Where what it allows of the
    // plist's is landscape alone, the app is one UIKit turned -- the same
    // settings the held-sideways arm above gives its app of before iOS 6, and
    // the host turned to that landscape. Before iOS 8 only, as that arm is
    // before iOS 6: a later app's window followed its screen round and its
    // launch is the scene's. Which answers hold an app to landscape is
    // landscapeARootHoldsItsAppTo's to say.
    if (guestLinkedBefore(g_session->app.directory, 8.0) &&
        !guestLinkedBefore(g_session->app.directory, 6.0) &&
        ios32::landscapeARootHoldsItsAppTo(
            guestSupportedOrientationMask(g_session->app.directory),
            UIInterfaceOrientationMaskLandscape)) {
        UIViewController* vc = guestRootController();
        // Nothing to ask yet; the next settle asks again.
        if (!vc) return;
        g_asked_controller_rotation = true;
        ObjCBridge* const b = g_session->bridge;
        unsigned long allows = 0;
        if (b && b->guestImplements((__bridge void*)vc, "supportedInterfaceOrientations")) {
            GuestTurn turn(*b, 0.25);
            if (!turn.held()) {
                g_rotation_unanswered = true;
            } else {
                const uint64_t before = b->mainDeclinedCalls();
                allows = ((NSUInteger (*)(id, SEL))objc_msgSend)(
                    vc, @selector(supportedInterfaceOrientations));
                if (b->mainDeclinedCalls() != before) g_rotation_unanswered = true;
            }
        }
        if (rotationWentUnanswered(vc)) return;
        Ios32AppEntry* app = g_session->app;
        const unsigned long named = guestSupportedOrientationMask(app.directory);
        const unsigned long held = ios32::landscapeARootHoldsItsAppTo(named, allows);
        if (held) {
            const bool said = guestSaidLandscape();  // see the held-sideways arm above
            setScreenOverride(turnedScreenSpec(guestScreen(app.directory)));
            setScreenFollowsOrientation(true);
            setScreenBoundsUpright(guestLinkedBeforeIOS8(app.directory));
            keepGuestSaidLandscape(said);
            logf("ios32: %s names portrait and landscape (0x%lx) and %s allows 0x%lx, "
                 "landscape alone, so UIKit launched it landscape and turned its view; "
                 "it gets the landscape screen and the host is turned",
                 app.identifier.UTF8String, named, object_getClassName(vc), allows);
            // One landscape, not both: the one the guest is told it is in,
            // which is the first the plist names where the root allows both.
            UIInterfaceOrientationMask mask = held;
            if (held == UIInterfaceOrientationMaskLandscape) {
                mask = [guestOrientationName(app.directory) hasSuffix:@"LandscapeLeft"]
                           ? UIInterfaceOrientationMaskLandscapeLeft
                           : UIInterfaceOrientationMaskLandscapeRight;
            }
            if (g_orientation_handler) {
                void (^handler)(UIInterfaceOrientationMask) = [g_orientation_handler retain];
                dispatch_async(dispatch_get_main_queue(), ^{
                    handler(mask);
                    [handler release];
                });
            }
            return;
        }
    }
    // Said once a session, where the two readers of the plist have come apart:
    // the launcher turns this guest's window, because the orientation the
    // guest is told names a landscape, and the mask the host is turned by
    // allows portrait as well, so a phone held upright keeps the host upright
    // and the app is a band on its side in it. Nothing is changed here, and
    // only what was compared is stated -- the two answers, not where the
    // host is. An app that has said which way up it is has the host follow
    // that, and is not this.
    if (!g_declared_mask && [self guestTurnsItself]) {
        static uint64_t said_for = 0;
        const UIInterfaceOrientationMask host = [self declaredOrientationsFor:g_session->app];
        constexpr UIInterfaceOrientationMask upright =
            UIInterfaceOrientationMaskPortrait | UIInterfaceOrientationMaskPortraitUpsideDown;
        if (said_for != g_session_number && (host & upright) &&
            (host & UIInterfaceOrientationMaskLandscape)) {
            said_for = g_session_number;
            logf("ios32: %s's window is turned by the launcher, as a guest told it is %s, "
                 "and the mask its host is turned by allows portrait as well as "
                 "landscape (0x%lx); the plist was read two ways",
                 g_session->app.identifier.UTF8String,
                 guestOrientationName(g_session->app.directory).UTF8String,
                 (unsigned long)host);
        }
    }
    // Only an app whose window the launcher is turning. A portrait app is not
    // turned at all.
    if (![self guestTurnsItself]) return;
    // And only where the bundle had nothing left to say. Every app that names
    // a supported-orientations array has answered this already, whichever way
    // -- a guest can name one that says Portrait, turn its own world, and have
    // a controller that would say yes to the question below. See
    // guestLandscapeIsAGuess.
    if (!guestLandscapeIsAGuess(g_session->app.directory)) return;
    UIViewController* vc = guestRootController();
    // Nothing to ask yet. Left unanswered rather than answered no, because the
    // second settle a transition later is another chance at it.
    if (!vc) return;
    // And not when what the app draws with is not the controller's. UIKit
    // only ever turned a controller's view; a GL view the app put straight
    // into its window beside the controller stayed upright, and the app
    // turned its own picture inside it. A guest can do exactly
    // that: its EAGLView goes into the window first, a root controller
    // that accepts every orientation is set afterwards, and the guest turns
    // its world from the orientation it is told. Given the landscape screen
    // as well, its menu came up turned a quarter twice. Its window is left
    // for the launcher to turn, as one with no controller is.
    // The controller's view as it is, never -view, which would load one.
    UIView* const vc_view = vc.viewIfLoaded;
    // Nor when that view has its quarter turn already. UIKit's turn was a
    // transform set outright -- the swapped bounds and a rotation about the
    // centre -- so an app that made the same turn itself, in the portrait
    // window it was given, was turned once on a device and not twice: a
    // guest's renderer can swap its EAGLView's bounds and rotate it a quarter
    // before handing it to a controller that accepts LandscapeRight. On the
    // landscape screen as well, its menus came up on their side. A view in
    // that state is already what the turned window shows the right way up,
    // whoever turned it -- the bridge makes the same turn for a controller
    // UIKit would have rotated; see tellControllerWhichWayUp.
    //
    // Unless it is the turn made as the view went into the window for just
    // such a guess (turnTheControllerWhoseViewWentIntoItsTurnedWindow). That
    // one stands in for UIKit's until this question is put, and the settle
    // takes it off again once the window is the long side across.
    if (vc_view && ![[vc_view.layer valueForKey:@"ios32TurnedInItsWindow"] boolValue]) {
        const CGAffineTransform t = vc_view.transform;
        const bool quarter = fabs(t.a) < 1e-3 && fabs(t.d) < 1e-3 &&
                             fabs(fabs(t.b) - 1) < 1e-3 && fabs(t.b + t.c) < 1e-3;
        if (quarter) {
            g_asked_controller_rotation = true;
            logf("ios32: %s's view carries a quarter turn already, the one UIKit "
                 "would have made; its window is turned for it",
                 object_getClassName(vc));
            return;
        }
    }
    // A root controller's own view may be a plain one that passes touches
    // on to the GL view; see guestGLViewBesideTheController.
    if (UIView* found = guestGLViewBesideTheController(vc)) {
        g_asked_controller_rotation = true;
        logf("ios32: %s draws with a GL view of the window's own, %s, which UIKit "
             "never turned; its window is turned for it",
             g_session->app.identifier.UTF8String, object_getClassName(found));
        return;
    }
    SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);
    // A controller with no opinion is one UIKit never turned: an app that does
    // not implement it turns its own world.
    if (![vc respondsToSelector:asks]) {
        g_asked_controller_rotation = true;
        return;
    }
    // Asked about the orientation the guest is in, which is the one UIKit
    // asked about: the status bar's, which iOS had set from the plist before
    // the app ran and which the app may have restated since. Not the scene's.
    // The scene is the launcher's, and it is only on its way to that
    // orientation while the guest launches; requestGeometryUpdate lands when
    // it lands. A guest can name LandscapeRight in its plist and have a
    // controller that refuses portrait. Asked as its window was shown, while
    // the scene was still upright, it refused, and the menu stayed on its side
    // for the whole run. The scene turned a second later.
    // hostInterfaceOrientation answers the guest's statement, then the plist,
    // then the scene.
    const UIInterfaceOrientation now =
        (UIInterfaceOrientation)ios32::hostInterfaceOrientation();
    const BOOL turned_by_uikit = askGuestController(vc, asks, (long)now);
    // Unless that yes is to a landscape the guest put the bar in itself, by
    // a controller that would have stayed upright where the app started:
    // such an app turns its own picture and keeps its upright view. See
    // aYesLeavesTheGuestItsOwnTurn.
    if (turned_by_uikit && !g_rotation_unanswered &&
        aYesLeavesTheGuestItsOwnTurn(vc, asks, now)) {
        return;
    }
    // A no to the landscape the plist names is not yet a controller UIKit
    // left upright: see otherLandscapeARefusalIsHeldIn.
    long held_in = 0;
    if (!turned_by_uikit && !g_rotation_unanswered)
        held_in = otherLandscapeARefusalIsHeldIn(vc, asks, (long)now);
    // A yes is only half of it: UIKit's turn was a quarter-turn -setTransform:
    // sent to the controller's view, and a view that drops it was left
    // upright whatever its controller said. The arm above for an app whose
    // plist names landscape outright asks this of the view, and a guess has
    // to as well. A guest's controller can accept landscape so that its
    // keyboard and alerts come up the long side across, while its GL view --
    // made from UIScreen's upright bounds, with an empty -setTransform: and a
    // locked -setBounds: -- stays 320x480 and the engine rotates its 480x320
    // world into it. Taken at its controller's word it was given the
    // landscape screen, its view was framed 480x320 through -setFrame:, which
    // the lock does not cover, and the picture came up on its side in the
    // landscape window. Before iOS 8 only, as in that arm: a later app's
    // window followed the screen round. And only after a yes, so a
    // controller that refuses is left exactly as it was.
    //
    // With the guest turn held, as the question itself is: the trial turn is
    // a send to the guest's own -setTransform:, and one the guest was too
    // busy to take changes nothing either -- which would read as a view that
    // drops it.
    UIView* stays = nil;
    if ((turned_by_uikit || held_in) && !g_rotation_unanswered && g_session->bridge &&
        guestLinkedBefore(g_session->app.directory, 8.0)) {
        ObjCBridge* const b = g_session->bridge;
        GuestTurn turn(*b, 0.25);
        if (!turn.held()) {
            g_rotation_unanswered = true;
        } else {
            const uint64_t before = b->mainDeclinedCalls();
            stays = guestViewRefusingTheTurn(vc);
            if (b->mainDeclinedCalls() != before) {
                g_rotation_unanswered = true;
                stays = nil;
            }
        }
    }
    if (rotationWentUnanswered(vc)) return;
    g_asked_controller_rotation = true;
    logf("ios32: %s %s orientation %ld, so UIKit %s have turned its view",
         object_getClassName(vc), turned_by_uikit ? "accepts" : "refuses",
         (long)now, turned_by_uikit ? "would" : "would not");
    if (!turned_by_uikit && !held_in) return;
    if (stays) {
        // The state the landscape-screen arm leaves such an app in: the
        // upright screen it already has, its window turned by the launcher,
        // and the matter settled for the session.
        guestTurnsItselfAfterAll();
        logf("ios32: %s has a controller's view, %s, that stays upright, so it "
             "turns its own world; it keeps the upright screen and its window "
             "is turned",
             g_session->app.identifier.UTF8String, class_getName(object_getClass(stays)));
        return;
    }
    // The same pair the boot sets, in the same order and for the same reason:
    // setScreenOverride clears the flag below, so it goes first.
    Ios32AppEntry* app = g_session->app;
    const bool said = guestSaidLandscape();  // see the held-sideways arm above
    setScreenOverride(turnedScreenSpec(guestScreen(app.directory)));
    setScreenFollowsOrientation(true);
    setScreenBoundsUpright(guestLinkedBeforeIOS8(app.directory));
    keepGuestSaidLandscape(said);
    if (held_in) {
        turnTheHostToTheOtherLandscape(vc, (long)now, held_in);
        return;
    }
    logf("ios32: %s is an app UIKit turned; it gets the landscape screen and "
         "its window is left alone",
         app.identifier.UTF8String);
}

// ---- A running guest turned with the device ----
//
// The launcher lets the host follow the device among the orientations a
// guest's rule allows, and tells this side each turn of its scene; this side
// asks the guest what its UIKit asked, and tells it what its UIKit told it,
// in that order. The rule and the order are the core's:
// ios32::orientationsTheGuestTurnsTo and ios32::stepsOfATurn. See
// docs/uikit.md, "A device turned after the launch".

+ (BOOL)rotatesAfterLaunch {
    return ios32::rotatesAfterLaunch() ? YES : NO;
}

+ (void)setHeldOrientation:(NSInteger)orientation {
    g_held_orientation = orientation >= 1 && orientation <= 4 ? orientation : 0;
}

// The controller a turn is UIKit's to ask about, and the window it is in:
// the root of the first of the guest's windows that has one -- or the
// controller behind a view straight in it, for a window given none -- and
// from there what it presents, to the top. `root` is where that walk began,
// and `adopted` whether the window's root is not one the guest set: the
// launcher adopted it, or it is a view's controller. From iOS 6 UIKit turned
// a window's own root and what it presented, and nothing else.
static UIViewController* guestTopController(UIWindow** in, UIViewController** root,
                                            bool* adopted) {
    *in = nil;
    *root = nil;
    *adopted = false;
    for (UIWindow* w in [Ios32Runtime guestWindows]) {
        if (UIViewController* r = w.rootViewController) {
            *in = w;
            *adopted = ios32::isARootTheLauncherAdopted((__bridge const void*)w,
                                                        (__bridge const void*)r);
            // One the launcher adopted is the window's for as long as its view is there, in an
            // app from before iOS 6: after it UIKit went by the next one's.
            if (*adopted && !r.viewIfLoaded.window && ios32::guestLinkedSdkTold() < 6.0)
                if (void* const next = g_session->bridge->firstControllerIn((__bridge void*)w))
                    r = (__bridge UIViewController*)next;
            *root = r;
            break;
        }
        if (void* const first = g_session->bridge->firstControllerIn((__bridge void*)w)) {
            *root = (__bridge UIViewController*)first;
            *in = w;
            *adopted = true;
            break;
        }
    }
    UIViewController* top = *root;
    for (int depth = 0; top && depth < 16; ++depth) {
        UIViewController* p = top.presentedViewController;
        if (!p || p.isBeingDismissed) break;
        top = p;
    }
    return top;
}

// What UIKit before iOS 6 answered for `c` asked about `o`: the guest's own
// -shouldAutorotateToInterfaceOrientation: where it has one, the top or the
// selected child's answer for UIKit's navigation and tab bar controllers, both
// pages' for a split view, and
// portrait alone for UIViewController's own -- today's UIKit answers
// otherwise, and is not asked (see aControllerUIKitNeverTurned).
static bool eraAcceptsTheTurn(ObjCBridge* b, UIViewController* c, long o, int depth) {
    if (!c || depth > 8) return o == UIInterfaceOrientationPortrait;
    SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);
    if (b->guestImplements((__bridge void*)c, sel_getName(asks)))
        return askGuestController(c, asks, o) != NO;
    if ([c isKindOfClass:UINavigationController.class])
        return eraAcceptsTheTurn(b, ((UINavigationController*)c).topViewController, o, depth + 1);
    if ([c isKindOfClass:UITabBarController.class])
        return eraAcceptsTheTurn(b, ((UITabBarController*)c).selectedViewController, o,
                                 depth + 1);
    // The bridge's own, which asks both its pages.
    if ([c isKindOfClass:objc_getClass("Ios32SplitViewController")])
        return [c shouldAutorotateToInterfaceOrientation:static_cast<UIInterfaceOrientation>(o)];
    return o == UIInterfaceOrientationPortrait;
}

// The controller that answers the question of before iOS 6 for `c`: `c`
// where the guest has the method, and otherwise the top or the selected
// child of UIKit's navigation and tab bar controllers, as eraAcceptsTheTurn
// asks them. What its answers are kept with.
static UIViewController* eraAnswerer(ObjCBridge* b, UIViewController* c) {
    for (int depth = 0; c && depth < 8; ++depth) {
        if (b->guestImplements((__bridge void*)c, "shouldAutorotateToInterfaceOrientation:")) return c;
        if ([c isKindOfClass:UINavigationController.class]) {
            c = ((UINavigationController*)c).topViewController;
        } else if ([c isKindOfClass:UITabBarController.class]) {
            c = ((UITabBarController*)c).selectedViewController;
        } else {
            return c;
        }
    }
    return c;
}

// Whether the guest answers for `c`'s turn, itself or by the page it shows.
static bool theGuestAnswersForItsTurn(ObjCBridge* b, UIViewController* c) {
    return b->guestImplements((__bridge void*)eraAnswerer(b, c),
                              "shouldAutorotateToInterfaceOrientation:");
}

// A controller's answers to the question of before iOS 6, asked once: see
// turnRuleNow.
static char kFollowAccepts;

static void keepTheAnswer(ObjCBridge* b, UIViewController* c, long o, bool yes);

// What `c` answers to the question of before iOS 6 now, whatever it answered before: 1, 0, or -1
// where the guest was busy. For the rule's sake, as in turnRuleNow: what the guest says of the bar
// inside it turns nothing.
static int answersNow(ObjCBridge* b, UIViewController* c, long o) {
    GuestTurn turn(*b, 0.25);
    if (!turn.held()) return -1;
    const bool pending = g_rotation_unanswered, asking = g_asking_the_turn;
    g_rotation_unanswered = false;
    g_asking_the_turn = true;
    const bool yes = eraAcceptsTheTurn(b, c, o, 0);
    g_asking_the_turn = asking;
    const bool answered = !g_rotation_unanswered;
    g_rotation_unanswered = pending;
    if (!answered) return -1;
    keepTheAnswer(b, c, o, yes);
    return yes;
}

// A question of iOS 6 put to the guest with its turn held, as askGuestController
// puts the one before it: the answer, or false where the guest was busy and
// declined it, which is no answer.
static bool askTheGuestNow(ObjCBridge* b, void (^ask)(void)) {
    GuestTurn turn(*b, 0.25);
    if (!turn.held()) return false;
    const uint64_t before = b->mainDeclinedCalls();
    ask();
    return b->mainDeclinedCalls() == before;
}

// The rule's inputs for the running guest, told `told` now, asked of its
// controllers as UIKit asked them. False where a question went unanswered:
// the guest was busy, and nothing is decided from it.
static bool turnRuleNow(int told, ios32::TurnRule* out, UIViewController** asked) {
    ObjCBridge* const b = g_session->bridge;
    NSString* const dir = g_session->app.directory;
    ios32::TurnRule r;
    r.sdk = guestLinkedSdk(dir);
    r.plist = static_cast<unsigned>(guestSupportedOrientationMask(dir));
    r.told = told;
    r.turned_by_launcher = [Ios32Runtime guestTurnsItself];
    r.pad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    UIWindow* w = nil;
    UIViewController* root = nil;
    bool adopted = false;
    UIViewController* const top = guestTopController(&w, &root, &adopted);
    *asked = top;
    const bool before_6 = r.sdk < 6.0;
    if (r.turned_by_launcher) {
        r.listens = b->listensToTheDevice() || (r.plist & 0x18u) == 0x18u ||
                    (before_6 && top &&
                     b->guestImplements((__bridge void*)top,
                                        "shouldAutorotateToInterfaceOrientation:"));
        *out = r;
        return true;
    }
    // From iOS 6 only a root the guest set, and what it presents.
    r.has_controller = top && (before_6 || !adopted || top != root);
    if (!r.has_controller) {
        *out = r;
        return true;
    }
    // One hold of the guest's turn for every question, a quarter of a second
    // at most: a guest too busy to give it is asked again later, and the
    // questions do not wait for it one by one.
    GuestTurn turn(*b, 0.25);
    if (!turn.held()) {
        *out = r;
        return false;
    }
    const bool pending = g_rotation_unanswered;
    g_rotation_unanswered = false;
    bool answered = true;
    if (before_6) {
        // Once for the controller that answers, each orientation and the one
        // it is told last: UIKit of the day asked only as the device turned,
        // and a controller may do something as it is asked -- see
        // g_asking_the_turn. The question is put again at a turn, with the
        // orientation the device turned to, as UIKit put it.
        UIViewController* const answerer = eraAnswerer(b, top);
        NSNumber* const kept = answerer ? objc_getAssociatedObject(answerer, &kFollowAccepts) : nil;
        if (kept) {
            r.accepts = kept.unsignedIntValue;
        } else {
            g_asking_the_turn = true;
            for (long o = UIInterfaceOrientationPortrait; o <= UIInterfaceOrientationLandscapeLeft + 1;
                 ++o) {
                const long asked = o <= UIInterfaceOrientationLandscapeLeft ? o : told;
                if (asked == told && o <= UIInterfaceOrientationLandscapeLeft) continue;
                if (eraAcceptsTheTurn(b, top, asked, 0)) r.accepts |= 1u << asked;
            }
            g_asking_the_turn = false;
            answered = !g_rotation_unanswered;
            if (answered && answerer) {
                objc_setAssociatedObject(answerer, &kFollowAccepts, @(r.accepts),
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    } else {
        // The idiom's own answer where the guest has none: all but upside
        // down on a phone, all four on an iPad, as UIViewController's was.
        __block unsigned supported = [Ios32Runtime guestIsPad] ? 0x1eu : 0x1au;
        __block bool autorotates = true;
        __block unsigned for_window = 0;
        if (b->guestImplements((__bridge void*)top, "supportedInterfaceOrientations")) {
            answered &= askTheGuestNow(b, ^{
                supported = static_cast<unsigned>(((NSUInteger (*)(id, SEL))objc_msgSend)(
                                top, @selector(supportedInterfaceOrientations))) & 0x1eu;
            });
        }
        if (b->guestImplements((__bridge void*)top, "shouldAutorotate")) {
            answered &= askTheGuestNow(b, ^{
                autorotates = ((GuestBOOL (*)(id, SEL))objc_msgSend)(
                                  top, @selector(shouldAutorotate)) != 0;
            });
        }
        id del = (id)b->launchedDelegate();
        SEL const asks_window = @selector(application:supportedInterfaceOrientationsForWindow:);
        if (del && w && b->guestImplements((__bridge void*)del, sel_getName(asks_window))) {
            answered &= askTheGuestNow(b, ^{
                for_window = static_cast<unsigned>(((NSUInteger (*)(id, SEL, id, id))objc_msgSend)(
                                 del, asks_window, UIApplication.sharedApplication, w)) & 0x1eu;
            });
        }
        r.supported = supported;
        r.autorotates = autorotates;
        r.for_window = for_window;
    }
    g_rotation_unanswered = pending;
    *out = r;
    return answered;
}

// The rule's answer said in words, for the log.
static std::string whyTheGuestTurns(const ios32::TurnRule& r, UIViewController* top) {
    char line[320];
    const char* const name = top ? object_getClassName(top) : "no controller";
    if (!ios32::rotatesAfterLaunch()) {
        snprintf(line, sizeof line, "IOS32_ROTATE_AFTER_LAUNCH=0");
    } else if (r.turned_by_launcher) {
        snprintf(line, sizeof line,
                 r.listens ? "it turns its own world, so it is told nothing and the host turns its "
                             "picture between the landscapes; it listens to the device, and told, it "
                             "would turn its world as it decided, which nothing here could follow"
                           : "it turns its own world, so it is told nothing and the host turns its "
                             "picture between the landscapes; it does not listen to the device");
    } else if (!r.has_controller) {
        snprintf(line, sizeof line, "there is no controller its UIKit would have asked (%s)", name);
    } else if (r.sdk < 6.0) {
        snprintf(line, sizeof line,
                 "built against %.1f, before iOS 6: %s's -shouldAutorotateToInterfaceOrientation: "
                 "accepts 0x%x", r.sdk, name, r.accepts);
    } else {
        snprintf(line, sizeof line,
                 "built against %.1f, iOS 6 on: %s 0x%x, %s's -supportedInterfaceOrientations 0x%x, "
                 "-shouldAutorotate %s", r.sdk,
                 r.for_window ? "its delegate's window mask" : "its plist", r.for_window ? r.for_window
                                                                                         : r.plist,
                 name, r.supported, r.autorotates ? "yes" : "no");
    }
    return std::string(line) + (r.pad ? "" : "; this phone never turns upside down");
}

// The last answer, kept for the session: asked again when the top controller
// or the orientation the guest is told changes, and every three seconds,
// since a controller may change its mind -- a guest that turns in its menus
// and not in play. (A controller of before iOS 6 keeps its own answers; see
// turnRuleNow.)
struct FollowAnswer {
    uint64_t session = 0;
    const void* top = nullptr;
    int told = 0;
    uint64_t at_ms = 0;
    unsigned answer = 0;
    bool valid = false;
};
static FollowAnswer g_follow;

// What a controller of before iOS 6 has just answered, in the place of what it answered before. One
// not asked yet is asked everything by the rule.
static void keepTheAnswer(ObjCBridge* b, UIViewController* c, long o, bool yes) {
    UIViewController* const by = eraAnswerer(b, c);
    NSNumber* const kept = by ? objc_getAssociatedObject(by, &kFollowAccepts) : nil;
    if (!kept || (kept.unsignedIntValue >> o & 1u) == unsigned(yes)) return;
    objc_setAssociatedObject(by, &kFollowAccepts, @(kept.unsignedIntValue ^ 1u << o),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    g_follow.valid = false;
}

+ (UIInterfaceOrientationMask)orientationsToFollow {
    if (!g_session || !g_session->bridge || g_session->bridge->isShutDown() ||
        ![NSThread isMainThread])
        return 0;
    const int told = ios32::hostInterfaceOrientation();
    UIWindow* w = nil;
    UIViewController* root = nil;
    bool adopted = false;
    UIViewController* const top = guestTopController(&w, &root, &adopted);
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000;
    const bool same = g_follow.valid && g_follow.session == g_session_number;
    if (same && g_follow.top == (__bridge const void*)top && g_follow.told == told &&
        now - g_follow.at_ms < 3000)
        return g_follow.answer;
    ios32::TurnRule r;
    UIViewController* asked = nil;
    if (!turnRuleNow(told, &r, &asked)) {
        // Asked again in three seconds: a guest that keeps its turn is not
        // waited for at every tick. Until then what was answered stands, or
        // the orientation it is told where nothing has been.
        if (!same) {
            g_follow.session = g_session_number;
            g_follow.top = (__bridge const void*)top;
            g_follow.told = told;
            g_follow.answer = 1u << told;
            g_follow.valid = true;
        }
        g_follow.at_ms = now;
        return g_follow.answer;
    }
    const unsigned answer = ios32::orientationsTheGuestTurnsTo(r);
    if (!same || answer != g_follow.answer) {
        logf("ios32: %s, told orientation %d, is turned with the device among 0x%x: %s",
             g_session->app.identifier.UTF8String, told, answer,
             whyTheGuestTurns(r, asked).c_str());
    }
    g_follow.session = g_session_number;
    g_follow.top = (__bridge const void*)top;
    g_follow.told = told;
    g_follow.at_ms = now;
    g_follow.answer = answer;
    g_follow.valid = true;
    return answer;
}

// The controllers a turn is told to, in the order UIKit told them: the root,
// what it shows of its children -- a navigation controller's top, a tab bar
// controller's selected one, any other's that are on the screen -- and what
// it presents, each with its own. One that is covered by a presented page, its
// view in no window, hears nothing (`covered`); before iOS 5 it heard of the
// turn as the page went, and is told with the others here.
static void controllersToldOfATurn(UIViewController* c, NSMutableArray* into, int depth, bool covered) {
    if (!c || depth > 16 || [into containsObject:c]) return;
    if (covered || c.viewIfLoaded.window) [into addObject:c];
    if ([c isKindOfClass:UINavigationController.class]) {
        controllersToldOfATurn(((UINavigationController*)c).topViewController, into, depth + 1, covered);
    } else if ([c isKindOfClass:UITabBarController.class]) {
        controllersToldOfATurn(((UITabBarController*)c).selectedViewController, into, depth + 1, covered);
    } else {
        for (UIViewController* child in c.childViewControllers)
            if (child.viewIfLoaded.window) controllersToldOfATurn(child, into, depth + 1, covered);
    }
    UIViewController* p = c.presentedViewController;
    if (p && !p.isBeingDismissed) controllersToldOfATurn(p, into, depth + 1, covered);
}

// Half round takes twice as long as a quarter.
static double secondsOfATurn(long from, long to) {
    return ((from == 3 || from == 4) == (to == 3 || to == 4)) ? 0.6 : 0.3;
}

// The status bar's notifications and their key went with the status bar's
// orientation (iOS 13); the guest was built against the UIKit that had them.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
// Runs the steps of a turn from `from` to `to`, in their order: `controllers`
// are told in theirs, and only a method the guest has of its own is sent -- a
// container of UIKit's is not, since today's sends what it sends of its own.
// `question` asks the top controller and answers whether the turn goes on;
// `shape` gives the guest the new screen and lays it out. True where every
// step ran.
// `since8` tells the controllers of an app linked against iOS 8 or later, one for each
// window: see turn_coordinator.h. Nil before, and `controllers` hear the three messages.
static bool runTheTurn(const std::vector<ios32::TurnStep>& steps, ObjCBridge* b,
                       long from, long to, NSArray<UIViewController*>* controllers,
                       NSArray<Ios32TurnCoordinator*>* since8, id delegate,
                       bool (^question)(void), void (^shape)(void)) {
    UIApplication* const app = UIApplication.sharedApplication;
    const double duration = secondsOfATurn(from, to);
    auto has = [b](id o, SEL s) { return o && b->guestImplements((__bridge void*)o, sel_getName(s)); };
    auto each = [&](SEL s, void (^send)(UIViewController*)) {
        for (UIViewController* c in controllers)
            if (has(c, s)) send(c);
    };
    // The delegate hears of each first and the observers of its notification after.
    auto post = [&](NSNotificationName name, NSString* key, id value) {
        [[NSNotificationCenter defaultCenter] postNotificationName:name object:app userInfo:@{key: value}];
    };
    auto frame = [&](SEL s, NSNotificationName name, long orientation) {
        float at[4];
        if (!b->statusBarFrameIn((int)orientation, at)) return;
        const CGRect r = CGRectMake(at[0], at[1], at[2], at[3]);
        if (has(delegate, s)) ((void (*)(id, SEL, id, CGRect))objc_msgSend)(delegate, s, app, r);
        post(name, UIApplicationStatusBarFrameUserInfoKey, [NSValue valueWithCGRect:r]);
    };
    for (ios32::TurnStep step : steps) {
        switch (step) {
            case ios32::TurnStep::kDevice:
                ios32::noteTheDeviceWasTurnedTo((int)to);
                break;
            case ios32::TurnStep::kQuestion:
                if (!question()) return false;
                break;
            case ios32::TurnStep::kWillChangeBar: {
                SEL will = @selector(application:willChangeStatusBarOrientation:duration:);
                if (has(delegate, will))
                    ((void (*)(id, SEL, id, long, double))objc_msgSend)(delegate, will, app, to,
                                                                        duration);
                post(UIApplicationWillChangeStatusBarOrientationNotification,
                     UIApplicationStatusBarOrientationUserInfoKey, @(to));
                frame(@selector(application:willChangeStatusBarFrame:),
                      UIApplicationWillChangeStatusBarFrameNotification, to);
                break;
            }
            case ios32::TurnStep::kWillRotate: {
                if (since8) {
                    for (Ios32TurnCoordinator* one in since8) [one ios32Begins];
                    break;
                }
                SEL will = @selector(willRotateToInterfaceOrientation:duration:);
                each(will, ^(UIViewController* c) {
                    ((void (*)(id, SEL, long, double))objc_msgSend)(c, will, to, duration);
                });
                break;
            }
            case ios32::TurnStep::kBar:
                ios32::noteTheGuestWasTurnedTo((int)to);
                break;
            case ios32::TurnStep::kShape:
                shape();
                break;
            case ios32::TurnStep::kWillAnimate: {
                if (since8) {
                    for (Ios32TurnCoordinator* one in since8) [one ios32RunsBeside];
                    break;
                }
                SEL one = @selector(willAnimateRotationToInterfaceOrientation:duration:);
                SEL first = sel_registerName("willAnimateFirstHalfOfRotationToInterfaceOrientation:duration:");
                SEL between = sel_registerName("didAnimateFirstHalfOfRotationToInterfaceOrientation:");
                SEL second = sel_registerName("willAnimateSecondHalfOfRotationFromInterfaceOrientation:duration:");
                for (UIViewController* c in controllers) {
                    if (has(c, one)) {
                        ((void (*)(id, SEL, long, double))objc_msgSend)(c, one, to, duration);
                    } else if (has(c, first)) {
                        // The two halves of iOS 3, which UIKit sent until iOS 8
                        // to a controller without the one step.
                        ((void (*)(id, SEL, long, double))objc_msgSend)(c, first, to, duration / 2);
                        if (has(c, between)) ((void (*)(id, SEL, long))objc_msgSend)(c, between, to);
                        if (has(c, second))
                            ((void (*)(id, SEL, long, double))objc_msgSend)(c, second, from,
                                                                            duration / 2);
                    }
                }
                break;
            }
            case ios32::TurnStep::kDeviceNotification:
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:UIDeviceOrientationDidChangeNotification
                                  object:[UIDevice currentDevice]];
                break;
            case ios32::TurnStep::kDidRotate: {
                for (Ios32TurnCoordinator* one in since8) [one ios32Ends];
                SEL did = @selector(didRotateFromInterfaceOrientation:);
                for (UIViewController* c in controllers) {
                    const long was = b->noteControllerTurnedWithTheDevice((__bridge const void*)c,
                                                                          from, to);
                    if (!since8 && has(c, did)) ((void (*)(id, SEL, long))objc_msgSend)(c, did, was);
                }
                break;
            }
            case ios32::TurnStep::kDidChangeBar: {
                SEL did = @selector(application:didChangeStatusBarOrientation:);
                if (has(delegate, did))
                    ((void (*)(id, SEL, id, long))objc_msgSend)(delegate, did, app, from);
                post(UIApplicationDidChangeStatusBarOrientationNotification,
                     UIApplicationStatusBarOrientationUserInfoKey, @(from));
                frame(@selector(application:didChangeStatusBarFrame:),
                      UIApplicationDidChangeStatusBarFrameNotification, from);
                break;
            }
        }
    }
    return true;
}

#pragma clang diagnostic pop

static void turnWithTheDevice(int to, int before, uint64_t session, int tries);

// Puts the turn off a quarter of a second, for a guest that was busy: its
// turn could not be taken, or a question went unanswered.
static void turnWithTheDeviceLater(int to, int before, uint64_t session, int tries) {
    if (tries <= 0) {
        logf("ios32: the device turned to %d and the guest was busy every time it was asked; "
             "it is left told %d", to, before);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        turnWithTheDevice(to, before, session, tries - 1);
    });
}

static void turnWithTheDevice(int to, int before, uint64_t session, int tries) {
    if (!g_session || g_session_number != session || !ios32::rotatesAfterLaunch()) return;
    ObjCBridge* const b = g_session->bridge;
    if (!b || b->isShutDown()) return;
    // A turn put off is not made where the device has turned again since:
    // that turn is told of its own.
    if (ios32::sceneInterfaceOrientation() != to && g_turned_by_the_guest != to) return;
    const char* const name = g_session->app.identifier.UTF8String;
    ios32::TurnRule r;
    UIViewController* top = nil;
    if (!turnRuleNow(before, &r, &top)) {
        turnWithTheDeviceLater(to, before, session, tries);
        return;
    }
    const unsigned allows = ios32::orientationsTheGuestTurnsTo(r);
    // Before iOS 6 the answer to the question below is the whole of it: what the controller said
    // when it was asked for the rule may be another by now.
    const bool its_word = r.sdk < 6.0 && !r.turned_by_launcher && r.has_controller &&
                          (to != UIInterfaceOrientationPortraitUpsideDown || r.pad) &&
                          theGuestAnswersForItsTurn(b, top);
    const bool allowed = its_word || (allows & (1u << to)) != 0;
    std::vector<ios32::TurnStep> steps =
        ios32::stepsOfATurn(allowed, r.turned_by_launcher, before, to, r.sdk);
    // An app that asks to be turned to where its device is hears nothing of the device,
    // which was there already.
    if (g_turned_by_the_guest == to && ios32::deviceToldAsItIs() == to)
        steps.erase(std::remove(steps.begin(), steps.end(), ios32::TurnStep::kDeviceNotification), steps.end());
    // For a page the question has been asked, and the device is where it was.
    if (g_turned_for_a_page == to)
        steps.erase(std::remove_if(steps.begin(), steps.end(), [](ios32::TurnStep step) {
            return step == ios32::TurnStep::kDevice || step == ios32::TurnStep::kQuestion ||
                   step == ios32::TurnStep::kDeviceNotification;
        }), steps.end());
    const std::string why = whyTheGuestTurns(r, top);
    if (steps.empty()) {
        logf("ios32: the device turned to %d; %s is left told %d (it is turned among 0x%x): %s",
             to, name, before, allows, why.c_str());
        return;
    }
    GuestTurn turn(*b, 0.5);
    if (!turn.held()) {
        turnWithTheDeviceLater(to, before, session, tries);
        return;
    }
    NSMutableArray<UIViewController*>* told = [NSMutableArray array];
    UIWindow* w = nil;
    UIViewController* root = nil;
    bool adopted = false;
    guestTopController(&w, &root, &adopted);
    if (!r.turned_by_launcher) controllersToldOfATurn(root, told, 0, r.sdk < 5.0);
    // Since iOS 6 each window on the screen turned with the device; before it the app's
    // first alone did.
    if (!r.turned_by_launcher && r.sdk >= 6.0)
        for (void* p : b->guestWindows())
            if (UIWindow* other = (UIWindow*)p; !other.hidden)
                controllersToldOfATurn(other.rootViewController, told, 0, false);
    NSMutableArray<Ios32TurnCoordinator*>* since8 = nil;
    if (!r.turned_by_launcher && r.sdk >= 8.0) {
        since8 = [NSMutableArray array];
        unsigned sw = 320, sh = 480;
        if (const char* spec = ios32::screenOverride()) sscanf(spec, "%ux%u", &sw, &sh);
        const CGFloat small = std::min(sw, sh), large = std::max(sw, sh);
        const CGSize size = to == 3 || to == 4 ? CGSizeMake(large, small) : CGSizeMake(small, large);
        const double duration = secondsOfATurn(before, to);
        NSMutableArray<UIWindow*>* const turned = [NSMutableArray array];
        if (w) [turned addObject:w];
        for (void* p : b->guestWindows())
            if (UIWindow* other = (UIWindow*)p; !other.hidden && other != w) [turned addObject:other];
        for (UIWindow* one in turned)
            [since8 addObject:[[[Ios32TurnCoordinator alloc] initForWindow:one size:size from:before to:to
                                                                  duration:duration] autorelease]];
    }
    NSString* const dir = g_session->app.directory;
    const bool own_turn = r.turned_by_launcher;
    bool (^question)(void) = ^bool {
        if (!top) return true;
        bool yes = true;
        if (r.sdk < 6.0) {
            SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);
            if (b->guestImplements((__bridge void*)top, sel_getName(asks)))
                yes = askGuestController(top, asks, to) != NO;
            else if (!own_turn)
                yes = eraAcceptsTheTurn(b, top, to, 0);
        } else if (b->guestImplements((__bridge void*)top, "shouldAutorotate")) {
            yes = ((GuestBOOL (*)(id, SEL))objc_msgSend)(top, @selector(shouldAutorotate)) != 0;
        }
        if (own_turn) return true;
        if (r.sdk < 6.0) keepTheAnswer(b, top, to, yes);
        if (!yes) {
            logf("ios32: the device turned to %d and %s, asked as its UIKit asked it, says no "
                 "now; %s is left told %d", to, object_getClassName(top), name, before);
        }
        return yes;
    };
    void (^shape)(void) = ^{
        const bool swapped = ios32::giveTheGuestTheScreenOf(to, guestLinkedBeforeIOS8(dir));
        // The launch's question of which way up it runs is answered by this:
        // its controller has turned it.
        g_asked_controller_rotation = true;
        logf("ios32: %s's screen is %s now%s, for orientation %d", name,
             ios32::screenOverride() ? ios32::screenOverride() : "?",
             swapped ? "" : " (it was that shape already)", to);
        if (g_settle_handler) g_settle_handler();
        b->layOutGuestWindows();
    };
    // Held through the steps, which are sends into the guest; and its
    // delegate the bridge's own record of it.
    id delegate = (id)b->launchedDelegate();
    @autoreleasepool {
        ios32::TurnTeller::Telling telling(b->turnTeller());
        if (!runTheTurn(steps, b, before, to, told, since8, delegate, question, shape)) return;
    }
    logf("ios32: turned %s from %d to %d with the device (%zu controller(s) told): %s",
         name, before, to, (size_t)told.count, why.c_str());
    // Asked again for where it is now.
    g_follow.valid = false;
}

// The app sets its device's orientation, or asks (-1) for its controllers to be turned to
// where the device is. Its UIKit took the one for the device's own report: everyone who
// reads the device was answered it, the app was turned inside the call where its rule
// allowed that, and the device's notification was posted where the value was another -- to
// an app linked before iOS 6, each time.
namespace {
bool onGuestSetsItsDevice(int device) {
    ObjCBridge* const b = g_session ? g_session->bridge : nullptr;
    if (!b || b->isShutDown() || !ios32::rotatesAfterLaunch()) return false;
    const bool asks = device < 0;
    if (!g_following_the_device) {
        if (asks) return false;
        g_device_set_in_the_launch = device;
        return true;
    }
    const int was = ios32::deviceToldAsItIs(), told = ios32::hostInterfaceOrientation();
    // What its controllers answer may be another thing now.
    g_follow.valid = false;
    if (asks) device = was;
    const uint64_t turns = ios32::turnsOfTheGuestSoFar();
    if (device >= 1 && device <= 4 && device != told) {
        g_turned_by_the_guest = device;
        g_turned_for_a_page = 0;
        turnWithTheDevice(device, told, g_session_number, 8);
    }
    if (ios32::turnsOfTheGuestSoFar() != turns) {
        if (g_device_set_handler) g_device_set_handler(device);
        return true;
    }
    if (asks) return false;
    ios32::noteTheDeviceWasSetTo(device);
    if (device != was || guestLinkedBefore(g_session->app.directory, 6.0))
        [[NSNotificationCenter defaultCenter] postNotificationName:UIDeviceOrientationDidChangeNotification
                                                            object:[UIDevice currentDevice]];
    return true;
}
}

// The view of a controller is left alone in the window of an app from before iOS 6, as it was put
// in with no other there or as the other was taken out, and its controller refuses the way the
// app is shown: the app is turned to the way it accepts. UIKit turned the first controller's view
// in a window, and the next one's after that was gone. A game with its menus upright and its play
// in landscape does nothing of its own for the turn; the person held the phone so.
static void turnForTheControllerLeftInTheWindow() {
    ObjCBridge* const b = g_session ? g_session->bridge : nullptr;
    if (!b || b->isShutDown() || !g_following_the_device || !ios32::rotatesAfterLaunch()) return;
    if (getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;
    UIWindow* w = nil;
    UIViewController* root = nil;
    bool adopted = false;
    UIViewController* const vc = guestTopController(&w, &root, &adopted);
    // A root the app set is UIKit's own to turn, and a page over it another matter.
    if (!vc || vc != root || !adopted || w.hidden || vc.viewIfLoaded.window != w ||
        !theGuestAnswersForItsTurn(b, vc))
        return;
    const int told = ios32::hostInterfaceOrientation();
    const int shown = screenFollowsOrientation() ? told : UIInterfaceOrientationPortrait;
    ios32::TurnRule r;
    UIViewController* asked = nil;
    const bool turned_for_one = g_turned_for_a_later_one == g_session_number;
    // The question is put to it as to any top controller; what else the rule goes by is not read.
    const uint64_t was = g_turned_for_a_later_one;
    g_turned_for_a_later_one = g_session_number;
    const bool answered = turnRuleNow(told, &r, &asked);
    g_turned_for_a_later_one = was;
    if (!answered || asked != vc) return;
    const int to = ios32::turnForALaterController(r.sdk, shown, ios32::sceneInterfaceOrientation(),
                                                  r.accepts, turned_for_one);
    if (!to) return;
    const bool wide = to != UIInterfaceOrientationPortrait;
    if (wide && (guestGLViewBesideTheController(vc) || guestViewRefusingTheTurn(vc))) return;
    logf("ios32: %s's view is the one left in the window and it accepts 0x%x, shown %d: the app is "
         "turned to %d for it, as UIKit turned the next one's view once the first was gone",
         object_getClassName(vc), r.accepts, shown, to);
    g_turned_for_a_later_one = g_session_number;
    g_turned_by_the_guest = to;
    g_turned_for_a_page = 0;
    g_follow.valid = false;
    const uint64_t turns = ios32::turnsOfTheGuestSoFar();
    turnWithTheDevice(to, shown, g_session_number, 8);
    if (ios32::turnsOfTheGuestSoFar() == turns) return;
    if (!wide) g_turned_for_a_later_one = 0;
    if (g_device_set_handler) g_device_set_handler(to);
}

// The way an app of before iOS 6 is shown for `c`, a page about to go up or what is left as one
// goes: the first it takes of how the device is held, how the app is shown now, and portrait, the
// two landscapes and upside down, in the order an iPhone 5 asked in (fw.mind.* in tools/devprobe).
// 0 where it takes none the host presents, or the guest was busy.
static int wayUpFor(ObjCBridge* b, UIViewController* c, int held, int now) {
    const bool pad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    const int tried[] = {held, now, UIInterfaceOrientationPortrait, UIInterfaceOrientationLandscapeRight,
                         UIInterfaceOrientationLandscapeLeft, UIInterfaceOrientationPortraitUpsideDown};
    for (const int* o = std::begin(tried); o != std::end(tried); ++o) {
        if (*o < 1 || *o > 4 || std::find(std::begin(tried), o, *o) != o) continue;
        if (*o == UIInterfaceOrientationPortraitUpsideDown && !pad) continue;
        const int yes = answersNow(b, c, *o);
        if (yes) return yes > 0 ? *o : 0;
    }
    return 0;
}

// A page goes up in an app of before iOS 6, or has been taken away. UIKit asked the page, or the
// controller that was left, which way up it is shown, and turned the app there -- what lies under a
// page with it, where that takes the way too. It was how an app turned itself that had come to
// take another way than before: it put up a page and took it away on the next line. The device is
// held as it was meanwhile, and the app is back in that way once what is left takes it.
// IOS32_TURN_FOR_A_PAGE=0 turns for none. See docs/uikit.md, "A page decides which way up".
static void turnForAPage(void* page, void* presenter, bool up) {
    ObjCBridge* const b = g_session ? g_session->bridge : nullptr;
    if (!b || b->isShutDown() || !g_following_the_device || !ios32::rotatesAfterLaunch() ||
        ![NSThread isMainThread] || !(ios32::guestLinkedSdkTold() < 6.0) || [Ios32Runtime guestTurnsItself])
        return;
    static const bool off = [] {
        const char* const v = getenv("IOS32_TURN_FOR_A_PAGE");
        return v && *v == '0';
    }();
    if (off || getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;
    UIViewController* const shown = (__bridge UIViewController*)page;
    // A sheet of an iPad's leaves what is under it in sight, and decides nothing.
    if ([Ios32Runtime guestIsPad] && shown.modalPresentationStyle != UIModalPresentationFullScreen) return;
    UIWindow* w = nil;
    UIViewController* root = nil;
    bool adopted = false;
    UIViewController* const under = guestTopController(&w, &root, &adopted);
    if (!under || under == shown || w.hidden || !theGuestAnswersForItsTurn(b, under)) return;
    if (up) {
        UIViewController* by = (__bridge UIViewController*)presenter;
        while (by && by != under) by = by.parentViewController;
        // One of a framework's own takes what that made it to take, which nobody here can ask.
        if (!by || !(theGuestAnswersForItsTurn(b, shown) || [shown isMemberOfClass:UIViewController.class]))
            return;
    } else if (id<UIViewControllerTransitionCoordinator> going = under.transitionCoordinator) {
        // Once the page is out of the window: the turn lays everything in it out again.
        const uint64_t session = g_session_number;
        [shown retain];
        [going animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> how) {
            if (g_session && g_session_number == session && !how.isCancelled)
                turnForAPage((__bridge void*)shown, nullptr, false);
            [shown release];
        }];
        return;
    }
    const int now = ios32::hostInterfaceOrientation(), held = ios32::deviceToldAsItIs();
    UIViewController* const asked = up ? shown : under;
    const int to = wayUpFor(b, asked, held, now);
    if (!to || to == now || (up && answersNow(b, under, to) != 1)) return;
    logf("ios32: %s %s and %s takes orientation %d and not %d, with the device held in %d: the app is "
         "turned there, as its UIKit turned it", object_getClassName(shown), up ? "goes up" : "is gone",
         up ? "it" : object_getClassName(under), to, now, held);
    // An app that heard of no turn of the device's has been answered its own orientation until now.
    ios32::noteTheDeviceWasSetTo(held);
    g_turned_by_the_guest = g_turned_for_a_page = to;
    g_follow.valid = false;
    const uint64_t turns = ios32::turnsOfTheGuestSoFar(), session = g_session_number;
    turnWithTheDevice(to, now, session, 8);
    if (ios32::turnsOfTheGuestSoFar() == turns) return;
    // The host once UIKit has begun with the page, which its turn waits for (HostTurnWait).
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_session && g_session_number == session && ios32::hostInterfaceOrientation() == to && g_device_set_handler)
            g_device_set_handler(to);
    });
}

// On a turn of its own, as on the device: what the app does in the same breath is done by then.
static void lookWhoIsLeftInTheWindow() {
    static bool looks = false;
    if (looks || !g_session || !g_following_the_device || !(ios32::guestLinkedSdkTold() < 6.0)) return;
    looks = true;
    const uint64_t session = g_session_number;
    dispatch_async(dispatch_get_main_queue(), ^{
        looks = false;
        if (g_session && g_session_number == session) turnForTheControllerLeftInTheWindow();
    });
}

+ (void)turnWithTheDeviceAtTheLaunch {
    if (!g_session || ![NSThread isMainThread]) return;
    // The launcher tells the guest's controllers of turns from here on, and UIKit does not.
    if (g_session->bridge) g_session->bridge->turnTeller().follow();
    g_following_the_device = true;
    if (const int set = g_device_set_in_the_launch) {
        g_device_set_in_the_launch = 0;
        g_launch_turn = 0;
        onGuestSetsItsDevice(set);
        return;
    }
    if (!g_launch_turn) return;
    const int to = g_launch_turn;
    g_launch_turn = 0;
    // Where the device is now, which is the turn to make: held the way it was
    // as the app was tapped, or turned since.
    const int scene = ios32::sceneInterfaceOrientation();
    const int told = ios32::hostInterfaceOrientation();
    if (scene < 1 || scene > 4 || scene == told) return;
    logf("ios32: %s launched upright with the device held in %d (%d as it was tapped); it is "
         "turned now, as its UIKit turned it at once",
         g_session->app.identifier.UTF8String, scene, to);
    ios32::noteTheGuestWasTurnedTo(told);
    turnWithTheDevice(scene, told, g_session_number, 8);
}

+ (void)theDeviceTurnedTo:(NSInteger)to from:(NSInteger)from {
    if (!g_session || !ios32::rotatesAfterLaunch() || ![NSThread isMainThread]) return;
    if (to < 1 || to > 4) return;
    if (g_session->bridge) g_session->bridge->turnTeller().heard();
    const bool for_a_page = g_turned_for_a_page == to;
    g_turned_by_the_guest = g_turned_for_a_page = 0;
    // What the guest was told before the scene turned, and is still told
    // until a turn says otherwise: kept, so that nothing of the scene's new
    // orientation reaches a guest that answers from the scene.
    const int before = ios32::interfaceOrientationTold((int)from);
    if (before == to) {
        // Back where the guest is told it is: a guest told the device had
        // turned away that did not turn with it -- its controller said no
        // when it was asked at the turn -- is told it has turned back, as its
        // device would have told it.
        if (!for_a_page && ios32::deviceOrientationToldFor((int)from) != to) {
            ios32::noteTheDeviceWasTurnedTo((int)to);
            [[NSNotificationCenter defaultCenter]
                postNotificationName:UIDeviceOrientationDidChangeNotification
                              object:[UIDevice currentDevice]];
            logf("ios32: the device turned back to %d, which %s is told it is in",
                 (int)to, g_session->app.identifier.UTF8String);
        }
        return;
    }
    ios32::noteTheGuestWasTurnedTo(before);
    turnWithTheDevice((int)to, before, g_session_number, 8);
}

+ (BOOL)theDeviceIsHeldIn:(NSInteger)way {
    ObjCBridge* const b = g_session ? g_session->bridge : nullptr;
    if (!b || b->isShutDown() || !g_following_the_device || !ios32::rotatesAfterLaunch() ||
        ![NSThread isMainThread] || way < 1 || way > 4 || [Ios32Runtime guestTurnsItself])
        return NO;
    if (way == ios32::hostInterfaceOrientation()) {
        // Turned to where a page had the app turned already: the scene stays.
        if (ios32::deviceToldAsItIs() != way) {
            ios32::noteTheDeviceWasTurnedTo((int)way);
            [[NSNotificationCenter defaultCenter] postNotificationName:UIDeviceOrientationDidChangeNotification
                                                                object:[UIDevice currentDevice]];
        }
        return NO;
    }
    UIWindow* w = nil;
    UIViewController* root = nil;
    bool adopted = false;
    UIViewController* const top = guestTopController(&w, &root, &adopted);
    if (!top || !theGuestAnswersForItsTurn(b, top)) return NO;
    UIViewController* const by = eraAnswerer(b, top);
    NSNumber* const kept = objc_getAssociatedObject(by, &kFollowAccepts);
    // Where it takes the way the scene turns, and it is asked as that is told. Nothing is kept from
    // iOS 6 on, whose rule is asked every few seconds.
    if (!kept || (kept.unsignedIntValue >> way & 1u) || answersNow(b, top, way) != 1) return NO;
    logf("ios32: the device is held in %ld and %s, which refused that before, takes it now",
         (long)way, object_getClassName(by));
    return YES;
}

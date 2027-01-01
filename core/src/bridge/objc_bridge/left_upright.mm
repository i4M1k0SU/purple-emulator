// Part of core/src/bridge/objc_bridge.mm: what stood in the upright window of
// an app that is in landscape -- the view of a controller UIKit left upright,
// and a view the app turned itself.

// See objc_bridge.h.
bool aLaterControllersViewIsLeftUpright(double linked_sdk, bool one_was_turned, bool on_its_own,
                                        bool accepts_a_landscape) {
    static const bool off = [] {
        const char* v = getenv("IOS32_LATER_CONTROLLER_UPRIGHT");
        return v && *v == '0';
    }();
    return !off && linked_sdk < 6.0 && one_was_turned && on_its_own && !accepts_a_landscape;
}

// See objc_bridge.h.
int turnForALaterController(double linked_sdk, int shown, int held, unsigned accepts,
                            bool turned_for_one) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TURN_FOR_A_LATER_ONE");
        return v && *v == '0';
    }();
    constexpr unsigned kPortrait = 1u << 1, kRight = 1u << 3, kLeft = 1u << 4;
    accepts &= kPortrait | kRight | kLeft;
    if (off || !(linked_sdk < 6.0) || shown < 1 || shown > 4 || !accepts || (accepts & (1u << shown)))
        return 0;
    if (!(accepts & (kRight | kLeft))) return turned_for_one ? 1 : 0;
    if ((held == 3 || held == 4) && (accepts & (1u << held))) return held;
    return accepts & kRight ? 3 : 4;
}

UprightPlace placeInATurnedWindow(UprightPlace at, int quarter, double upright_w,
                                  double upright_h) {
    if (quarter < 0) return {at.y, upright_w - at.x - at.w, at.h, at.w};
    if (quarter > 0) return {upright_h - at.y - at.h, at.x, at.h, at.w};
    return at;
}

UprightPlace placeInTheUprightWindow(UprightPlace at, int quarter, double upright_w,
                                     double upright_h) {
    if (quarter < 0) return {upright_w - at.y - at.h, at.x, at.h, at.w};
    if (quarter > 0) return {at.y, upright_h - at.x - at.w, at.h, at.w};
    return at;
}

// See objc_bridge.h.
bool aViewIsTurnedForTheUprightWindow(double sdk, int orientation, double a, double b, double c,
                                      double d, double view_w, double view_h, double window_w,
                                      double window_h, bool there) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TURNED_FOR_UPRIGHT");
        return v && *v == '0';
    }();
    if (off || !(sdk < 8.0) || !(window_w > window_h + 0.5) || !(view_w > 0) || !(view_h > 0))
        return false;
    const double scale = fabs(b), little = scale * 1e-3;
    if (!(scale > 1e-6) || fabs(a) > little || fabs(d) > little || fabs(b + c) > little) return false;
    if (orientation != (b > 0 ? 3 : 4)) return false;
    auto about = [](double x, double y) { return fabs(x - y) < 0.5; };
    return (there || !(about(view_w, window_w) && about(view_h, window_h))) &&
           !(about(view_w, window_h) && about(view_h, window_w));
}

#if TARGET_OS_IPHONE
// On such a view's layer: the quarter turn it was given, -1 or 1. And on one
// that was made the upright screen's size and has gone nowhere yet.
static NSString* const kLeftUpright = @"ios32LeftUpright";
static NSString* const kMadeUpright = @"ios32MadeUpright";
// On one whose own turn unturnWindowOverlay has taken off.
static NSString* const kTurnUndone = @"ios32TurnUndone";
// Set for good with the first of them, so that a session without one asks
// nothing at a view's setters.
static std::atomic<bool> g_a_view_was_left_upright{false};

static int quarterOf(UIView* view) {
    return [[view.layer valueForKey:kLeftUpright] intValue];
}

// And the quarter turn this side gave a view that is none of those, which the
// launcher or the renderer sees to: see aViewHasATurnOfOurs.
static NSString* const kTurnOfOurs = @"ios32TurnOfOurs";

static int turnOfOurs(CALayer* layer) { return [[layer valueForKey:kTurnOfOurs] intValue]; }

// On one of those the guest gave the landscape screen's size for a frame, which was taken for its
// window's bounds: 1, and 2 once the guest has said its centre since. See placeAViewLeftUpright.
static NSString* const kTakenForTheWindow = @"ios32TakenForTheWindow";

// `rows` rows of a transform, `across` floats each, with a quarter turn made
// after it. Written out, so that a turn and the one back leave nothing.
static void turnTheRows(float* words, int rows, int across, int quarter) {
    for (int i = 0; i < rows; ++i) {
        float* const row = words + i * across;
        const float x = row[0], y = row[1];
        row[0] = -quarter * y + 0.0f;
        row[1] = quarter * x + 0.0f;
    }
}
static CGAffineTransform quarterTurn(int quarter) { return CGAffineTransformMake(0, quarter, -quarter, 0, 0, 0); }

// Whether GL is drawn in `view`, whose turn is the renderer's to give: see
// turnToTheWindow in GuestChrome.swift.
static bool drawsWithGL(UIView* view, int depth = 0) {
    if ([view.layer isKindOfClass:objc_getClass("CAMetalLayer")] ||
        [view.layer isKindOfClass:objc_getClass("CAEAGLLayer")])
        return true;
    if (depth < 4)
        for (UIView* sub in view.subviews)
            if (drawsWithGL(sub, depth + 1)) return true;
    return false;
}
#endif

// See objc_bridge.h.
void aViewHasATurnOfOurs(void* view, int quarter) {
#if TARGET_OS_IPHONE
    CALayer* const layer = ((UIView*)view).layer;
    [layer setValue:quarter ? @(quarter) : nil forKey:kTurnOfOurs];
    // Its -frame, and a touch in it, are answered as they were before the turn.
    [layer setValue:quarter ? @YES : nil forKey:@"ios32TurnedByLauncher"];
    if (quarter) g_a_view_was_left_upright = true;
#else
    (void)view;
    (void)quarter;
#endif
}
// See objc_bridge.h. A library took its page out of the window before it gave it a
// frame, a middle and a quarter turn of its own: they were given to the turned view,
// and the page lay 80 points to the side of the screen and 80 above it.
void aViewLeavesItsWindow(void* view, void* into) {
#if TARGET_OS_IPHONE
    if (!g_a_view_was_left_upright.load(std::memory_order_relaxed) || ![NSThread isMainThread]) return;
    UIView* const v = (UIView*)view;
    const int quarter = turnOfOurs(v.layer);
    UIView* const w = v.superview;
    if (!quarter || w == (UIView*)into || ![w isKindOfClass:UIWindow.class] || drawsWithGL(v)) return;
    const CGSize in = w.bounds.size;
    [UIView performWithoutAnimation:^{
        v.transform = CGAffineTransformConcat(v.transform, quarterTurn(-quarter));
        if (in.width > in.height) {
            const UprightPlace p =
                placeInTheUprightWindow({v.center.x, v.center.y, 0, 0}, quarter, in.height, in.width);
            v.center = CGPointMake(p.x, p.y);
        }
        aViewHasATurnOfOurs(v, 0);
    }];
#else
    (void)view;
    (void)into;
#endif
}
int theTurnOfOursOn(void* view) {
#if TARGET_OS_IPHONE
    return turnOfOurs(((UIView*)view).layer);
#else
    (void)view;
    return 0;
#endif
}

// A transform the guest gives the layer of a view with such a turn, or asks it
// for: 16 floats for -transform and six for -affineTransform. On a device the
// layer had what the guest gave it and nothing else, so this side's turn is made
// after that, and is not in the answer. A game sets its GL layer's transform to
// the identity each time the view is laid out, and had laid its picture on its
// side with it. Answers whether there was such a turn.
bool ObjCBridge::transformUnderATurnOfOurs(void* layer, float* words, int floats, bool given) {
#if TARGET_OS_IPHONE
    if (!g_a_view_was_left_upright.load(std::memory_order_relaxed) || ![NSThread isMainThread])
        return false;
    const int quarter = turnOfOurs((CALayer*)layer);
    if (!quarter) return false;
    const int across = floats == 16 ? 4 : 2;
    turnTheRows(words, floats / across, across, given ? quarter : -quarter);
    return true;
#else
    (void)layer;
    (void)words;
    (void)floats;
    (void)given;
    return false;
#endif
}

// Whether UIKit of the guest's day left `controller`'s view upright in the
// app's upright window while the app was in landscape: see
// aLaterControllersViewIsLeftUpright. Kept with the controller once asked,
// since asking runs the guest.
bool ObjCBridge::leavesItsViewUpright(void* controller) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !one_controller_turned_ || guestLinkedSdkTold() >= 6.0 ||
        !screenFollowsOrientation() || !screenBoundsUpright() || ![NSThread isMainThread])
        return false;
    UIViewController* const c = (UIViewController*)controller;
    if (rotation_accepted_.count(controller)) return false;
    // A container is asked through what it shows, and UIKit's own take the turn.
    if ([c isKindOfClass:UINavigationController.class] || [c isKindOfClass:UITabBarController.class] ||
        Ios32IsASplitView(c))
        return false;
    if (c.parentViewController || c.presentingViewController ||
        c.viewIfLoaded.window.rootViewController == c)
        return false;
    bool of_the_guest = false;
    for (Class k = object_getClass(c); k && !of_the_guest; k = class_getSuperclass(k))
        of_the_guest = strncmp(class_getName(k), classPrefix().c_str(), classPrefix().size()) == 0;
    if (!of_the_guest) return false;
    static char kAccepts;
    NSNumber* accepts = objc_getAssociatedObject(c, &kAccepts);
    if (!accepts) {
        SEL const sel = @selector(shouldAutorotateToInterfaceOrientation:);
        bool yes = false;
        if (guestImplements(controller, "shouldAutorotateToInterfaceOrientation:")) {
            // A guest's BOOL, read as its byte; see guestBoolAsThisSides.
            auto asks = (GuestBOOL (*)(id, SEL, long))objc_msgSend;
            yes = asks(c, sel, (long)UIInterfaceOrientationLandscapeLeft) ||
                  asks(c, sel, (long)UIInterfaceOrientationLandscapeRight);
        }
        accepts = @(yes);
        objc_setAssociatedObject(c, &kAccepts, accepts, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return aLaterControllersViewIsLeftUpright(guestLinkedSdkTold(), one_controller_turned_, true,
                                              accepts.boolValue);
#else
    (void)controller;
    return false;
#endif
}

#if TARGET_OS_IPHONE
// Gives `view`, straight in the landscape window `w`, the place it had in the
// upright one: the quarter turn, and its middle where the device had it.
static void standUprightInItsWindow(UIView* view, UIWindow* w, int quarter) {
    const CGSize in = w.bounds.size;
    const int was = quarterOf(view);
    const CGSize b = view.bounds.size;
    CGPoint c = view.center;
    CGAffineTransform t = view.transform;
    if (was) {
        const UprightPlace p = placeInTheUprightWindow({c.x, c.y, 0, 0}, was, in.height, in.width);
        c = CGPointMake(p.x, p.y);
        t = CGAffineTransformConcat(t, CGAffineTransformMakeRotation(-was * M_PI_2));
    }
    const UprightPlace p = placeInATurnedWindow({c.x, c.y, 0, 0}, quarter, in.height, in.width);
    view.transform = CGAffineTransformConcat(t, CGAffineTransformMakeRotation(quarter * M_PI_2));
    view.bounds = CGRectMake(0, 0, b.width, b.height);
    view.center = CGPointMake(p.x, p.y);
    [view.layer setValue:@(quarter) forKey:kLeftUpright];
    // Its -frame is the one it had there: see the arm in msgsend_body_6.mm.
    [view.layer setValue:@YES forKey:@"ios32TurnedByLauncher"];
    g_a_view_was_left_upright = true;
}
#endif

#if TARGET_OS_IPHONE
// Where a view of `size`, said to have its middle at `at`, has it in the upright
// window of its day. One of the landscape window's own size at that window's own
// middle was placed by the bounds it read off it, or levelled there by
// unturnWindowOverlay: it is in the middle of the upright one.
static CGPoint middleInTheUprightWindow(CGSize size, CGPoint at, CGSize in) {
    const bool whole = fabs(size.width - in.width) < 0.5 && fabs(size.height - in.height) < 0.5;
    return whole && fabs(at.x - in.width / 2) < 0.5 && fabs(at.y - in.height / 2) < 0.5
               ? CGPointMake(in.height / 2, in.width / 2) : at;
}

// The picture of an app that draws it upright into its landscape window, a
// quarter turn round: the GL view the renderer gave its old shape back (see
// watchTheTurn). The window it went into on a device was the upright one, and
// that window's points are this view's.
static UIView* theUprightPictureIn(UIView* holder, CGSize across, int depth = 0) {
    for (UIView* v in holder.subviews) {
        const CGSize has = v.bounds.size;
        if (fabs(has.width - across.height) < 0.5 && fabs(has.height - across.width) < 0.5 &&
            [[v.layer valueForKey:@"ios32TurnedByLauncher"] boolValue] && !quarterOf(v) && drawsWithGL(v))
            return v;
        if (depth < 2)
            if (UIView* const in = theUprightPictureIn(v, across, depth + 1)) return in;
    }
    return nil;
}

// The view `touch`, a UITouch or a recogniser, is to be asked its place in where
// the guest asks it of `in`, its window or none: that picture, where there is
// one, and nil where the place is as UIKit has it. A game that turned its touches
// itself, by the upright window's points, had each press land a quarter turn from
// the button.
static UIView* viewATouchIsAskedOf(id touch, id in) {
    if (!(guestLinkedSdkTold() < 8.0)) return nil;
    UIView* const w = [touch isKindOfClass:UITouch.class]               ? ((UITouch*)touch).window
                      : [touch isKindOfClass:UIGestureRecognizer.class] ? ((UIGestureRecognizer*)touch).view.window
                                                                        : nil;
    const CGSize has = w.bounds.size;
    if (!w || (in && in != w) || !(has.width > has.height + 0.5)) return nil;
    return theUprightPictureIn(w, has);
}
#endif

// A controller's view has gone into one of the guest's windows. On an iPhone 5
// (fw.second.* in tools/devprobe) a view put beside the one UIKit had turned
// was left as it was, upright in the upright window, and one whose controller
// accepts no landscape was left so wherever it went. The window is the long
// side across here, so such a view is given the quarter turn back, and what
// the guest draws on its side in it reads upright.
//
// But not one the app had turned itself, for that upright window. It was level
// on the glass there, and is here once that turn is taken off, which
// unturnWindowOverlay does as the view goes in: a game of iPhone OS 2 turns each
// of its pages so, 480x320 out of its nib, and every page after the first had
// come back on its side.
void ObjCBridge::leaveUprightInItsWindow(void* window, void* controller) {
#if TARGET_OS_IPHONE
    UIWindow* const w = (UIWindow*)window;
    UIView* const v = ((UIViewController*)controller).viewIfLoaded;
    if (v.superview != w || quarterOf(v) || [[v.layer valueForKey:kTurnUndone] boolValue] ||
        !leavesItsViewUpright(controller))
        return;
    const CGSize in = w.bounds.size;
    if (!(in.width > in.height + 0.5) || !CGAffineTransformIsIdentity(v.transform) || drawsWithGL(v))
        return;
    // One given the landscape shape before it was known to be left upright has
    // the whole upright screen; one made upright is where the guest put it; and
    // any other shape is no screen of either kind, and left alone.
    CGRect f = v.frame;
    if (fabs(f.size.width - in.width) < 0.5 && fabs(f.size.height - in.height) < 0.5)
        f = CGRectMake(0, 0, in.height, in.width);
    else if (f.size.width > in.height + 0.5 || f.size.height <= f.size.width)
        return;
    const long now = hostInterfaceOrientation();
    if (now != UIInterfaceOrientationLandscapeRight && now != UIInterfaceOrientationLandscapeLeft)
        return;
    [v.layer setValue:nil forKey:kMadeUpright];
    v.frame = f;
    standUprightInItsWindow(v, w, now == UIInterfaceOrientationLandscapeRight ? -1 : 1);
    NSLog(@"ios32: %s accepts no landscape and went into a window UIKit had turned another "
          @"controller in: its view stays upright, %gx%g and a quarter turn inside %gx%g",
          object_getClassName((id)controller), f.size.width, f.size.height, in.width, in.height);
#else
    (void)window;
    (void)controller;
#endif
}

// `receiver`, a view the guest is about to give the transform `turn`, or that
// goes into the window `into` or is in it with the one it has: where that is the
// quarter turn an app gave a view for the upright window of its day, the view
// is placed where it was in that window from here on, and is level on the
// screen with it. Without an animation, since on a device it lay so already.
void ObjCBridge::standUprightIfTurnedForIt(void* receiver, void* into, const float* turn) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !screenFollowsOrientation() || !screenBoundsUpright() ||
        ![NSThread isMainThread])
        return;
    UIView* const v = (UIView*)receiver;
    // Whatever the app gives it now takes the place of the turn it had.
    if (turn && g_overlay_turns_undone) [v.layer setValue:nil forKey:kTurnUndone];
    UIWindow* const w = (UIWindow*)(into ? (UIView*)into : v.superview);
    if (!w || std::find(guest_windows_.begin(), guest_windows_.end(), (void*)w) == guest_windows_.end())
        return;
    const CGAffineTransform t = turn ? CGAffineTransformMake(turn[0], turn[1], turn[2], turn[3], 0, 0)
                                     : v.transform;
    const CGSize has = v.bounds.size, in = w.bounds.size;
    const int told = (int)hostInterfaceOrientation();
    if (!aViewIsTurnedForTheUprightWindow(guestLinkedSdkTold(), told, t.a, t.b, t.c, t.d, has.width,
                                          has.height, in.width, in.height, turn != nullptr))
        return;
    // One this side has turned or placed already, or whose window is kept
    // upright whole; and a controller's view, or one GL is drawn in, which are
    // turned elsewhere. The controller by UIView's own method: no guest code
    // is run to ask.
    static IMP const next = class_getMethodImplementation([UIView class], @selector(nextResponder));
    if ([[v.layer valueForKey:@"ios32TurnedByLauncher"] boolValue] ||
        [[v.layer valueForKey:@"ios32EraTurned"] boolValue] ||
        [[w.layer valueForKey:@"ios32UprightWindow"] boolValue] ||
        [((id (*)(id, SEL))next)(v, @selector(nextResponder)) isKindOfClass:UIViewController.class] ||
        drawsWithGL(v))
        return;
    [UIView performWithoutAnimation:^{
        v.center = middleInTheUprightWindow(has, v.center, in);
        standUprightInItsWindow(v, w, told == 3 ? -1 : 1);
    }];
    static int said = 0;
    if (said++ < 4)
        NSLog(@"ios32: %s, %gx%g, is turned a quarter for orientation %d in a window of %gx%g, as in "
              @"the upright one of its day: it is placed as it was in that one",
              object_getClassName(v), has.width, has.height, told, in.width, in.height);
#else
    (void)receiver;
    (void)into;
    (void)turn;
#endif
}

// And a controller's view that fills its window, the long side across, which the
// guest gives the quarter turn of the landscape it is told: it turned the view to
// fill the upright window of its day, and level is what that made of it. On a
// device a turn it had already, by the guest's own word at the launch or by
// UIKit's, changed nothing when it was said again. So `words`, what -setTransform:
// is sent, become the identity, and the middle and the whole of the upright window,
// said of the view after that, become the landscape one's. The view straight in the
// window or its root controller's; not one GL is drawn in, which is turned
// elsewhere. True where the words were changed.
bool ObjCBridge::keepAControllersViewLevel(void* receiver, const char* sel, float* words) {
#if TARGET_OS_IPHONE
    static const bool off = [] {
        const char* v = getenv("IOS32_TURNED_FOR_UPRIGHT");
        return v && *v == '0';
    }();
    if (off || !embedded_ || !screenFollowsOrientation() || !screenBoundsUpright() ||
        ![NSThread isMainThread])
        return false;
    const bool turn = strcmp(sel, "setTransform:") == 0;
    UIView* const v = (UIView*)receiver;
    // Most sends end here: a transform that is no quarter turn, a view that is not one of these.
    if (turn ? fabsf(words[1]) < 0.5f : !g_overlay_turns_undone || ![[v.layer valueForKey:kTurnUndone] boolValue])
        return false;
    const auto its = std::find_if(guest_windows_.begin(), guest_windows_.end(),
                                  [v](void* one) { return [v isDescendantOfView:(UIView*)one]; });
    if (its == guest_windows_.end()) return false;
    UIWindow* const w = (UIWindow*)*its;
    const CGSize has = v.bounds.size, in = w.bounds.size;
    auto about = [](double x, double y) { return fabs(x - y) < 0.5; };
    if (!turn) {
        if (!(in.width > in.height)) return false;
        const bool frame = strcmp(sel, "setFrame:") == 0;
        if (!frame && about(has.width, in.width) && about(has.height, in.height) &&
            about(words[0], in.height / 2) && about(words[1], in.width / 2)) {
            std::swap(words[0], words[1]);
            return true;
        }
        if (frame && about(words[0], 0) && about(words[1], 0) && about(words[2], in.height) &&
            about(words[3], in.width)) {
            std::swap(words[2], words[3]);
            return true;
        }
        return false;
    }
    if (overlayTurnInItsWindow(words[0], words[1], words[2], words[3], has.width, has.height, in.width,
                               in.height, false, (int)hostInterfaceOrientation()) != kOverlayTurnFills)
        return false;
    static IMP const next = class_getMethodImplementation([UIView class], @selector(nextResponder));
    id const controller = ((id (*)(id, SEL))next)(v, @selector(nextResponder));
    if (![controller isKindOfClass:UIViewController.class] ||
        (v.superview != w && w.rootViewController != controller) ||
        [[v.layer valueForKey:@"ios32TurnedByLauncher"] boolValue] ||
        [[v.layer valueForKey:@"ios32EraTurned"] boolValue] ||
        [[w.layer valueForKey:@"ios32UprightWindow"] boolValue] || drawsWithGL(v))
        return false;
    const float level[6] = {1, 0, 0, 1, 0, 0};
    memcpy(words, level, sizeof level);
    if (about(v.center.x, in.height / 2) && about(v.center.y, in.width / 2))
        v.center = CGPointMake(in.width / 2, in.height / 2);
    [v.layer setValue:@YES forKey:kTurnUndone];
    ++g_overlay_turns_undone;
    static int said = 0;
    if (said++ < 4)
        NSLog(@"ios32: the view of %s is turned a quarter by the guest in a window of %gx%g that it "
              @"fills already: it stays level", object_getClassName(controller), in.width, in.height);
    return true;
#else
    (void)receiver;
    (void)sel;
    (void)words;
    return false;
#endif
}

// Where such a view says it is: `sel` is -frame, -center or -transform and
// `answer` what it answers, in the points of the upright window, as many floats
// as are returned. Nought for any other view.
int ObjCBridge::placeOfAViewLeftUpright(void* receiver, const char* sel, float* answer) {
#if TARGET_OS_IPHONE
    if (!g_a_view_was_left_upright.load(std::memory_order_relaxed) || ![NSThread isMainThread])
        return 0;
    UIView* const v = (UIView*)receiver;
    const int ours = turnOfOurs(v.layer), quarter = ours ? ours : quarterOf(v);
    UIView* const w = quarter ? v.superview : nil;
    if (ours && strcmp(sel, "transform") == 0) {
        const CGAffineTransform t = CGAffineTransformConcat(v.transform, quarterTurn(-ours));
        const float now[6] = {(float)t.a, (float)t.b, (float)t.c, (float)t.d, (float)t.tx, (float)t.ty};
        memcpy(answer, now, sizeof now);
        return 6;
    }
    if (![w isKindOfClass:UIWindow.class] || !(w.bounds.size.width > w.bounds.size.height)) return 0;
    if (strcmp(sel, "transform") == 0) {
        const CGAffineTransform t =
            CGAffineTransformConcat(v.transform, CGAffineTransformMakeRotation(-quarter * M_PI_2));
        const float now[6] = {(float)t.a, (float)t.b, (float)t.c, (float)t.d, (float)t.tx, (float)t.ty};
        memcpy(answer, now, sizeof now);
        return 6;
    }
    const bool frame = strcmp(sel, "frame") == 0;
    if (!frame && strcmp(sel, "center") != 0) return 0;
    const CGRect f = frame ? v.frame : CGRectMake(v.center.x, v.center.y, 0, 0);
    const UprightPlace p =
        placeInTheUprightWindow({f.origin.x, f.origin.y, f.size.width, f.size.height}, quarter,
                                w.bounds.size.height, w.bounds.size.width);
    const float now[4] = {(float)p.x, (float)p.y, (float)p.w, (float)p.h};
    memcpy(answer, now, frame ? 16 : 8);
    return frame ? 4 : 2;
#else
    (void)receiver;
    (void)sel;
    (void)answer;
    return 0;
#endif
}

// A view made the upright screen's size went into another view and not into
// a window. On a device the view around it, made upright as well, was turned
// afterwards and took this one with it by its mask; here that one had the
// landscape shape from the start, and this one is given it as it goes in.
void ObjCBridge::noteAnUprightViewInAnother(void* receiver, void* view) {
#if TARGET_OS_IPHONE
    UIView* const v = (UIView*)view;
    if (![[v.layer valueForKey:kMadeUpright] boolValue]) return;
    [v.layer setValue:nil forKey:kMadeUpright];
    const CGSize in = ((UIView*)receiver).bounds.size;
    const CGSize has = v.frame.size;
    if (in.width > in.height && fabs(has.width - in.height) < 0.5 && fabs(has.height - in.width) < 0.5)
        v.frame = ((UIView*)receiver).bounds;
#else
    (void)receiver;
    (void)view;
#endif
}

// The host has turned to the other landscape, or upright: each such view of
// `window` stays where it lies on the glass. And a view the guest turned while
// the window was still upright, as it launched, is placed as it was in it.
void ObjCBridge::settleViewsLeftUpright(void* window) {
#if TARGET_OS_IPHONE
    UIWindow* const w = (UIWindow*)window;
    if (!(w.bounds.size.width > w.bounds.size.height)) return;
    for (UIView* v in w.subviews) standUprightIfTurnedForIt(v, w, nullptr);
    if (!g_a_view_was_left_upright.load(std::memory_order_relaxed)) return;
    const long now = hostInterfaceOrientation();
    const int quarter = now == UIInterfaceOrientationLandscapeRight  ? -1
                        : now == UIInterfaceOrientationLandscapeLeft ? 1
                                                                     : 0;
    if (!quarter) return;
    for (UIView* v in w.subviews) {
        const int has = quarterOf(v);
        if (has && has != quarter) standUprightInItsWindow(v, w, quarter);
    }
#else
    (void)window;
#endif
}

// The guest is about to say where such a view goes -- `sel` is -setFrame:,
// -setCenter: or -setTransform:, and `words` its argument -- in the points of
// the upright window it knows. They are made the landscape window's, in place.
// Answers whether they were. A view taken out of its window since is an
// ordinary one again.
bool ObjCBridge::placeAViewLeftUpright(void* receiver, const char* sel, float* words) {
#if TARGET_OS_IPHONE
    if (!g_a_view_was_left_upright.load(std::memory_order_relaxed) || ![NSThread isMainThread])
        return false;
    UIView* const v = (UIView*)receiver;
    const int ours = turnOfOurs(v.layer), quarter = ours ? ours : quarterOf(v);
    if (!quarter) return false;
    UIView* const w = v.superview;
    if (ours) {
        const bool landscape = [w isKindOfClass:UIWindow.class] && w.bounds.size.width > w.bounds.size.height;
        const int taken = [[v.layer valueForKey:kTakenForTheWindow] intValue];
        if (strcmp(sel, "setTransform:") == 0) {
            // Not its window's bounds after all: a page made that wide, which the guest turns a
            // quarter to fill the upright window.
            if (taken && landscape && fabsf(words[0]) < 1e-3f && fabsf(words[1]) > 0.5f) {
                const CGSize in = w.bounds.size;
                v.bounds = CGRectMake(0, 0, in.width, in.height);
                if (taken == 1) {
                    const UprightPlace p =
                        placeInATurnedWindow({in.width / 2, in.height / 2, 0, 0}, ours, in.height, in.width);
                    v.center = CGPointMake(p.x, p.y);
                }
                [v.layer setValue:nil forKey:kTakenForTheWindow];
            }
            return transformUnderATurnOfOurs(v.layer, words, 6, true);
        }
        if (!landscape) return false;
        // The whole of the window, by the bounds the guest read off it.
        if (strcmp(sel, "setFrame:") == 0) {
            const bool whole = !words[0] && !words[1] && fabs(words[2] - w.bounds.size.width) < 0.5 &&
                               fabs(words[3] - w.bounds.size.height) < 0.5;
            if (whole) std::swap(words[2], words[3]);
            [v.layer setValue:whole ? @1 : nil forKey:kTakenForTheWindow];
        } else if (taken) {
            [v.layer setValue:@2 forKey:kTakenForTheWindow];
        }
    }
    if (![w isKindOfClass:UIWindow.class] || !(w.bounds.size.width > w.bounds.size.height)) {
        [v.layer setValue:nil forKey:kLeftUpright];
        [v.layer setValue:nil forKey:@"ios32TurnedByLauncher"];
        v.transform = CGAffineTransformConcat(v.transform, CGAffineTransformMakeRotation(-quarter * M_PI_2));
        return false;
    }
    const double upright_w = w.bounds.size.height, upright_h = w.bounds.size.width;
    if (strcmp(sel, "setTransform:") == 0) {
        const CGAffineTransform t = CGAffineTransformConcat(
            CGAffineTransformMake(words[0], words[1], words[2], words[3], words[4], words[5]),
            CGAffineTransformMakeRotation(quarter * M_PI_2));
        const float now[6] = {(float)t.a, (float)t.b, (float)t.c, (float)t.d, (float)t.tx, (float)t.ty};
        memcpy(words, now, sizeof now);
        return true;
    }
    const bool frame = strcmp(sel, "setFrame:") == 0;
    if (!frame && strcmp(sel, "setCenter:") != 0) return false;
    if (!frame) {
        const CGPoint at = middleInTheUprightWindow(v.bounds.size, CGPointMake(words[0], words[1]), w.bounds.size);
        words[0] = (float)at.x;
        words[1] = (float)at.y;
    }
    const UprightPlace p = placeInATurnedWindow(
        {words[0], words[1], frame ? words[2] : 0, frame ? words[3] : 0}, quarter, upright_w, upright_h);
    words[0] = (float)p.x;
    words[1] = (float)p.y;
    if (frame) {
        words[2] = (float)p.w;
        words[3] = (float)p.h;
    }
    return true;
#else
    (void)receiver;
    (void)sel;
    (void)words;
    return false;
#endif
}

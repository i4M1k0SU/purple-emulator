// Part of core/src/bridge/objc_bridge.mm: the view of a controller UIKit left
// upright in the window of an app that is in landscape.

// See objc_bridge.h.
bool aLaterControllersViewIsLeftUpright(double linked_sdk, bool one_was_turned, bool on_its_own,
                                        bool accepts_a_landscape) {
    static const bool off = [] {
        const char* v = getenv("IOS32_LATER_CONTROLLER_UPRIGHT");
        return v && *v == '0';
    }();
    return !off && linked_sdk < 6.0 && one_was_turned && on_its_own && !accepts_a_landscape;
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

#if TARGET_OS_IPHONE
// On such a view's layer: the quarter turn it was given, -1 or 1. And on one
// that was made the upright screen's size and has gone nowhere yet.
static NSString* const kLeftUpright = @"ios32LeftUpright";
static NSString* const kMadeUpright = @"ios32MadeUpright";
// Set for good with the first of them, so that a session without one asks
// nothing at a view's setters.
static std::atomic<bool> g_a_view_was_left_upright{false};

static int quarterOf(UIView* view) {
    return [[view.layer valueForKey:kLeftUpright] intValue];
}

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
        [c isKindOfClass:UISplitViewController.class])
        return false;
    if (c.parentViewController || c.presentingViewController ||
        c.viewIfLoaded.window.rootViewController == c)
        return false;
    bool of_the_guest = false;
    for (Class k = object_getClass(c); k && !of_the_guest; k = class_getSuperclass(k))
        of_the_guest = strncmp(class_getName(k), class_prefix_.c_str(), class_prefix_.size()) == 0;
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

// A controller's view has gone into one of the guest's windows. On an iPhone 5
// (fw.second.* in tools/devprobe) a view put beside the one UIKit had turned
// was left as it was, upright in the upright window, and one whose controller
// accepts no landscape was left so wherever it went. The window is the long
// side across here, so such a view is given the quarter turn back, and what
// the guest draws on its side in it reads upright.
void ObjCBridge::leaveUprightInItsWindow(void* window, void* controller) {
#if TARGET_OS_IPHONE
    UIWindow* const w = (UIWindow*)window;
    UIView* const v = ((UIViewController*)controller).viewIfLoaded;
    if (v.superview != w || quarterOf(v) || !leavesItsViewUpright(controller)) return;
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
// `window` stays where it lies on the glass.
void ObjCBridge::settleViewsLeftUpright(void* window) {
#if TARGET_OS_IPHONE
    if (!g_a_view_was_left_upright.load(std::memory_order_relaxed)) return;
    UIWindow* const w = (UIWindow*)window;
    if (!(w.bounds.size.width > w.bounds.size.height)) return;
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
    const int quarter = quarterOf(v);
    if (!quarter) return false;
    UIView* const w = v.superview;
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

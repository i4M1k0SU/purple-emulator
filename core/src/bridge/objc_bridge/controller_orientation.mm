// Part of core/src/bridge/objc_bridge.mm: what a view controller answers for
// -interfaceOrientation, which was its own and not the status bar's.

// See objc_bridge.h.
int orientationAControllerSettlesFor(int wanted, const std::function<bool(int)>& accepts) {
    if (!accepts || accepts(wanted)) return wanted;
    for (const int next : {1, 3, 4})
        if (next != wanted && accepts(next)) return next;
    return 1;
}

// See objc_bridge.h.
int interfaceOrientationAControllerIsTold(const AskedController& asked,
                                          const std::function<bool(int)>& accepts) {
    static const bool off = [] {
        const char* v = getenv("IOS32_CONTROLLER_TOLD");
        return v && *v == '0';
    }();
    static const bool the_bars = [] {
        const char* v = getenv("IOS32_CONTROLLER_KEEPS_ITS_TURN");
        return v && *v == '0';
    }();
    auto said = [](int o) { return o >= 1 && o <= 4; };
    if (off) return said(asked.ahead) ? asked.ahead : 0;
    if (!(asked.sdk < 6.0) || the_bars) {
        if (said(asked.ahead)) return asked.ahead;
        return !asked.screen_follows && said(asked.told) ? asked.told : 0;
    }
    if (asked.screen_follows) {
        if (said(asked.ahead)) return asked.ahead;
        return said(asked.turned) && (asked.spoken || asked.turned == asked.told) ? asked.turned : 0;
    }
    if (!said(asked.ahead) && said(asked.turned)) return asked.turned;
    const int wanted = said(asked.ahead)     ? asked.ahead
                       : said(asked.entered) ? asked.entered
                                             : asked.told;
    return said(wanted) ? orientationAControllerSettlesFor(wanted, accepts) : 0;
}

#if TARGET_OS_IPHONE
// Whose word decides which orientations `c` is shown in, or nil where nothing
// here says: a navigation controller's is its page's, and that of a tab bar or
// split view controller is not asked.
static UIViewController* whoseWordAControllerTakes(ObjCBridge* bridge, UIViewController* c) {
    for (int depth = 0; c && depth < 8; ++depth) {
        if (bridge->guestImplements((void*)c, "shouldAutorotateToInterfaceOrientation:")) return c;
        if ([c isKindOfClass:UINavigationController.class])
            c = ((UINavigationController*)c).topViewController;
        else
            return [c isKindOfClass:UITabBarController.class] || Ios32IsASplitView(c) ? nil : c;
    }
    return nil;
}
#endif

// The orientation a controller straight in `window` was turned to, or 0. By
// UIView's own method: no guest code is run to ask whose a view is.
int ObjCBridge::orientationAWindowTurnedTo(void* window) const {
#if TARGET_OS_IPHONE
    static IMP const next = class_getMethodImplementation([UIView class], @selector(nextResponder));
    auto turned = [this](id controller) {
        const auto it = controller ? rotation_accepted_.find((const void*)controller)
                                   : rotation_accepted_.end();
        return it == rotation_accepted_.end() ? 0 : (int)it->second;
    };
    UIWindow* const w = (UIWindow*)window;
    if (const int to = turned(w.rootViewController)) return to;
    for (UIView* v in w.subviews)
        if (const int to = turned(((id (*)(id, SEL))next)(v, @selector(nextResponder)))) return to;
#else
    (void)window;
#endif
    return 0;
}

// A controller's view has gone into `window`, one of the guest's: what that
// window was turned to, or else what the guest was told then, is what the
// controller answers from here on, whatever the app makes of the bar. See
// interfaceOrientationAControllerIsTold.
void ObjCBridge::noteWhatAControllerEnteredUnder(void* window, void* controller) {
#if TARGET_OS_IPHONE
    if (!(guestLinkedSdkTold() < 6.0)) return;
    const int turned = orientationAWindowTurnedTo(window);
    controller_entered_[controller] = {turned ? turned : (int)hostInterfaceOrientation(),
                                       turnsOfTheGuestSoFar()};
#else
    (void)window;
    (void)controller;
#endif
}

// See the declaration, and GuestChrome.asTheyCame, which puts all of them in
// that order. By UIView's own method, as above.
void* ObjCBridge::firstControllerIn(void* window) const {
#if TARGET_OS_IPHONE
    static IMP const next = class_getMethodImplementation([UIView class], @selector(nextResponder));
    void* first = nullptr;
    uint64_t came = 0;
    // The root before the rest: UIKit of the day may keep its view in views of its
    // own, so that none of the window's is that controller's. One the launcher made
    // the root is there because it was the first.
    UIViewController* const root = ((UIWindow*)window).rootViewController;
    if ([root.viewIfLoaded isDescendantOfView:(UIView*)window]) {
        first = (void*)root;
        came = whenAControllerCame((const void*)root);
    }
    for (UIView* v in ((UIWindow*)window).subviews) {
        id const c = ((id (*)(id, SEL))next)(v, @selector(nextResponder));
        if (![c isKindOfClass:[UIViewController class]]) continue;
        const uint64_t when = whenAControllerCame((const void*)c);
        if (first && !(when && when < came)) continue;
        first = (void*)c;
        came = when;
        if (!when) break;
    }
    return first;
#else
    (void)window;
    return nullptr;
#endif
}

// The guest takes `view` out of what it is in: if it is a controller's, that
// one is no longer among those that came to a window. By UIView's own method,
// as above.
void ObjCBridge::aViewIsTakenOut(void* view) {
#if TARGET_OS_IPHONE
    if (controller_came_.empty()) return;
    static IMP const next = class_getMethodImplementation([UIView class], @selector(nextResponder));
    controller_came_.erase((const void*)((id (*)(id, SEL))next)((id)view, @selector(nextResponder)));
#else
    (void)view;
#endif
}

// What `controller`, whose class has no method of its own for it, answers for
// -interfaceOrientation, or 0 to leave it to UIKit: `told` and `ahead` as in
// AskedController. On the main thread the guest's own
// -shouldAutorotateToInterfaceOrientation: is asked, as UIKit asked it, and not
// from inside that very method.
int ObjCBridge::orientationAControllerAnswers(void* controller, int told, int ahead) {
    AskedController asked;
    asked.sdk = guestLinkedSdkTold();
    asked.screen_follows = screenFollowsOrientation();
    asked.told = told;
    asked.ahead = ahead;
    std::function<bool(int)> accepts;
#if TARGET_OS_IPHONE
    static bool asking = false;
    struct Asking {
        Asking() { asking = true; }
        ~Asking() { asking = false; }
    };
    if (asked.sdk < 6.0 && [NSThread isMainThread]) {
        asked.spoken = theGuestsWordStands();
        // A page's window turned what holds it.
        for (UIViewController* c = (UIViewController*)controller; c && !asked.turned && !asked.entered;
             c = c.parentViewController) {
            const auto turned = rotation_accepted_.find((const void*)c);
            if (turned != rotation_accepted_.end()) asked.turned = (int)turned->second;
            const auto entered = controller_entered_.find((const void*)c);
            if (entered != controller_entered_.end() && entered->second.second == turnsOfTheGuestSoFar())
                asked.entered = entered->second.first;
        }
        // One whose view is further down in a window that was turned.
        if (!asked.turned && !asked.entered)
            if (void* const w = (void*)((UIViewController*)controller).viewIfLoaded.window)
                asked.entered = orientationAWindowTurnedTo(w);
        UIViewController* const whose =
            asking ? nil : whoseWordAControllerTakes(this, (UIViewController*)controller);
        if (whose)
            accepts = [this, whose](int orientation) {
                // UIViewController's own answer of the day.
                if (!guestImplements((void*)whose, "shouldAutorotateToInterfaceOrientation:"))
                    return orientation == UIInterfaceOrientationPortrait;
                const Asking now;
                return ((GuestBOOL (*)(id, SEL, long))objc_msgSend)(
                           whose, @selector(shouldAutorotateToInterfaceOrientation:), orientation) != 0;
            };
    }
#else
    (void)controller;
#endif
    return interfaceOrientationAControllerIsTold(asked, accepts);
}

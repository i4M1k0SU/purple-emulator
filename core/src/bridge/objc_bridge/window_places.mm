// Part of core/src/bridge/objc_bridge.mm, which includes it; not compiled by
// itself.
//
// Where one of the guest's windows is on the guest's own screen: the turn the
// guest gave it, its frame and its middle.
//
// On a device a window lay in the upright screen with nothing between the two.
// -transform answered the identity until the app set another, and what it set
// stayed; -frame was the box of the bounds under that turn. An app that drew a
// landscape could turn its window a quarter and give it the bounds with the
// sides exchanged, or read the window's turn, add a quarter to it and give
// that to its view.
//
// Here the launcher fits the window to the display with a scale and, for a
// guest that turns its own world, a quarter turn, and a view has one transform:
// the guest that read it was given the fit, and the guest's own turn was put in
// the fit's place and gone at the next placement. So the two are kept apart.
// The guest's turn is on the window's layer under "ios32GuestTurn", the window
// carries that turn and then the fit (GuestTransition.resting puts it there at
// every placement), and what the guest reads and writes is worked out through
// the fit. The frame's corner on the guest's screen is on the layer under
// "ios32GuestOrigin"; a window without one is at the corner of the screen. A
// window the launcher has not placed carries the guest's turn alone, and UIKit
// answers for it. See docs/uikit.md, "A window the app turns".
//
// IOS32_WINDOW_TURN=0 keeps no turn but a film window's, as before.
static NSString* const kIos32GuestTurn = @"ios32GuestTurn";
static NSString* const kIos32GuestOrigin = @"ios32GuestOrigin";
static NSString* const kIos32SmallWindow = @"ios32SmallWindow";

static bool Ios32WindowTurnKept() {
    static const bool on = [] {
        const char* v = getenv("IOS32_WINDOW_TURN");
        return !(v && *v == '0');
    }();
    return on;
}

// The turn the guest gave `window`, the identity where it gave none.
static CGAffineTransform Ios32GuestsTurnOf(UIWindow* window) {
    NSValue* had = [window.layer valueForKey:kIos32GuestTurn];
    return had ? had.CGAffineTransformValue : CGAffineTransformIdentity;
}

// A quarter turn and nothing else, either way round.
static bool Ios32IsAQuarterTurn(CGAffineTransform t) {
    return fabs(t.a) < 1e-3 && fabs(t.d) < 1e-3 && fabs(fabs(t.b) - 1) < 1e-3 && fabs(t.b + t.c) < 1e-3;
}

// A turn with no inverse: a scale of nothing, which an app begins a notice at.
// Nothing of the fit is left in a window that carries one.
static bool Ios32IsNoTurnBack(CGAffineTransform t) { return fabs(t.a * t.d - t.b * t.c) < 1e-9; }

// The fit `window` had as the guest gave it such a turn.
static CGAffineTransform Ios32FitUnder(UIWindow* window) {
    NSValue* had = [window.layer valueForKey:@"ios32FitUnder"];
    return had ? had.CGAffineTransformValue : CGAffineTransformIdentity;
}

// Whether the launcher has placed `window`: it carries more than the guest's
// own turn.
static bool Ios32WindowIsFitted(UIWindow* window) {
    const CGAffineTransform has = window.transform, own = Ios32GuestsTurnOf(window);
    if (Ios32IsNoTurnBack(own)) return !CGAffineTransformIsIdentity(Ios32FitUnder(window));
    return !(fabs(has.a - own.a) < 1e-6 && fabs(has.b - own.b) < 1e-6 && fabs(has.c - own.c) < 1e-6 &&
             fabs(has.d - own.d) < 1e-6 && fabs(has.tx - own.tx) < 1e-3 && fabs(has.ty - own.ty) < 1e-3);
}

// The launcher's fit of `window`: what it carries with the guest's turn taken
// off.
static CGAffineTransform Ios32FitOf(UIWindow* window) {
    const CGAffineTransform own = Ios32GuestsTurnOf(window);
    if (Ios32IsNoTurnBack(own)) return Ios32FitUnder(window);
    return CGAffineTransformConcat(CGAffineTransformInvert(own), window.transform);
}

// The box of bounds of `size` under `turn`, about their middle.
static CGRect Ios32BoxUnder(CGSize size, CGAffineTransform turn) {
    return CGRectApplyAffineTransform(
        CGRectMake(-size.width / 2, -size.height / 2, size.width, size.height), turn);
}

// Smaller than any screen of the era. The launcher places such a window where
// the guest put it on its screen, at the size the guest gave it.
static bool Ios32IsASmallWindow(UIWindow* window) {
    const CGSize s = window.bounds.size;
    return MIN(s.width, s.height) < 320 - 0.01 || MAX(s.width, s.height) < 480 - 0.01;
}

// The frame of `window` on the guest's screen.
static CGRect Ios32GuestsFrameOf(UIWindow* window) {
    if (!Ios32WindowIsFitted(window)) return window.frame;
    const CGRect box = Ios32BoxUnder(window.bounds.size, Ios32GuestsTurnOf(window));
    NSValue* corner = [window.layer valueForKey:kIos32GuestOrigin];
    return (CGRect){corner ? corner.CGPointValue : CGPointZero, box.size};
}

// Its middle there: what -center is, which the turn goes round.
static CGPoint Ios32GuestsMiddleOf(UIWindow* window) {
    if (!Ios32WindowIsFitted(window)) return window.center;
    const CGRect box = Ios32BoxUnder(window.bounds.size, Ios32GuestsTurnOf(window));
    const CGPoint corner = Ios32GuestsFrameOf(window).origin;
    return CGPointMake(corner.x - box.origin.x, corner.y - box.origin.y);
}

static void Ios32KeepGuestsOrigin(UIWindow* window, CGPoint corner) {
    [window.layer setValue:[NSValue valueWithCGPoint:corner] forKey:kIos32GuestOrigin];
}

// Whether -center of `window` is its middle on the guest's screen. For any
// other it is the middle of its own bounds; see the arm in msgSendBody.
static bool Ios32MiddleIsTheScreens(UIWindow* window) {
    return Ios32WindowTurnKept() && (Ios32IsASmallWindow(window) ||
                                     !CGAffineTransformIsIdentity(Ios32GuestsTurnOf(window)));
}

// Moves a fitted window by the guest's points.
static void Ios32MoveFitted(UIWindow* window, CGAffineTransform fit, CGFloat dx, CGFloat dy) {
    const CGPoint at = window.center;
    window.center = CGPointMake(at.x + fit.a * dx + fit.c * dy, at.y + fit.b * dx + fit.d * dy);
}

// -setFrame: of a fitted window, `frame` in the guest's screen: UIKit's own
// arithmetic, with the guest's turn in the place of the one the window carries.
static void Ios32GuestFramesItsWindow(UIWindow* window, CGRect frame) {
    const CGAffineTransform own = Ios32GuestsTurnOf(window), fit = Ios32FitOf(window);
    const CGPoint had = Ios32GuestsMiddleOf(window);
    CGRect bounds = window.bounds;
    bounds.size = frame.size;
    if (!Ios32IsNoTurnBack(own))
        bounds.size = Ios32BoxUnder(frame.size, CGAffineTransformInvert(own)).size;
    const CGRect box = Ios32BoxUnder(bounds.size, own);
    // Where the launcher had its bounds begin, for a frame that reached beyond the screen, was
    // that frame's: GuestTransition.screensCorner asks again for this one.
    if ([window.layer valueForKey:@"ios32BeyondTheScreen"]) {
        bounds.origin = CGPointZero;
        [window.layer setValue:nil forKey:@"ios32BeyondTheScreen"];
    }
    window.bounds = bounds;
    Ios32MoveFitted(window, fit, frame.origin.x - box.origin.x - had.x,
                    frame.origin.y - box.origin.y - had.y);
    Ios32KeepGuestsOrigin(window, frame.origin);
}

// -setCenter: of a fitted window, `to` in the guest's screen.
static void Ios32GuestMovesItsWindow(UIWindow* window, CGPoint to) {
    const CGPoint had = Ios32GuestsMiddleOf(window), corner = Ios32GuestsFrameOf(window).origin;
    Ios32MoveFitted(window, Ios32FitOf(window), to.x - had.x, to.y - had.y);
    Ios32KeepGuestsOrigin(window, CGPointMake(corner.x + to.x - had.x, corner.y + to.y - had.y));
}

// The guest is about to give a fitted window bounds of `size`, which go round
// its middle: the corner of its frame moves. Not for a level window at the
// screen's corner, which stays there however the launcher shapes it.
static void Ios32GuestBoundsItsWindow(UIWindow* window, CGSize size) {
    if (!Ios32WindowIsFitted(window)) return;
    if (!Ios32MiddleIsTheScreens(window) &&
        CGPointEqualToPoint(Ios32GuestsFrameOf(window).origin, CGPointZero))
        return;
    const CGPoint middle = Ios32GuestsMiddleOf(window);
    const CGRect box = Ios32BoxUnder(size, Ios32GuestsTurnOf(window));
    Ios32KeepGuestsOrigin(window, CGPointMake(middle.x + box.origin.x, middle.y + box.origin.y));
}

// The window the guest is sending -setTransform: to, from msgSend's word to
// the send's arrival; compared and never messaged. Main thread only.
static void* g_ios32_guest_turns_window = nullptr;

static bool Ios32FilmWindowTurnKept() {
    static const bool on = [] {
        const char* v = getenv("IOS32_FILM_WINDOW_TURN");
        return !(v && *v == '0');
    }();
    return on;
}

// The guest is about to send `receiver`, a UIWindow, -setTransform:. Called
// from msgSend; `its_own` where it is a window of the guest's making. A film's
// window has a switch of its own; see Ios32MarkFilmWindow.
static void Ios32GuestTurnsAWindow(id receiver, bool its_own) {
    if (!receiver || ![NSThread isMainThread]) return;
    const bool film = [((UIWindow*)receiver).layer valueForKey:@"ios32FilmWindow"] != nil;
    if (!(film ? Ios32FilmWindowTurnKept() : its_own && Ios32WindowTurnKept())) return;
    g_ios32_guest_turns_window = (void*)receiver;
    // The send arrives before msgSend returns; this is for one that never
    // does, so that a later placement by the launcher is not taken for it.
    void* said = (void*)receiver;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_ios32_guest_turns_window == said) g_ios32_guest_turns_window = nullptr;
    });
}

// What -setTransform: sets on `window`, asked to set `t`: `t` itself, but for a
// window the guest is turning, which is given the guest's turn and then the fit
// it has.
static CGAffineTransform Ios32WindowTurn(UIWindow* window, CGAffineTransform t) {
    if (!g_ios32_guest_turns_window || g_ios32_guest_turns_window != (void*)window) return t;
    g_ios32_guest_turns_window = nullptr;
    CALayer* layer = window.layer;
    const bool fitted = Ios32WindowIsFitted(window);
    const CGAffineTransform fit = Ios32FitOf(window);
    const CGPoint middle = Ios32GuestsMiddleOf(window);
    const bool level = CGAffineTransformIsIdentity(t);
    [layer setValue:(level ? nil : [NSValue valueWithCGAffineTransform:t]) forKey:kIos32GuestTurn];
    [layer setValue:(level ? nil : [NSValue valueWithCGAffineTransform:fit]) forKey:@"ios32FitUnder"];
    if (fitted) {
        const CGSize size = window.bounds.size;
        const CGRect box = Ios32BoxUnder(size, t);
        CGPoint corner = CGPointMake(middle.x + box.origin.x, middle.y + box.origin.y);
        // A guest handed the landscape screen has its window that shape from
        // the start, where a device's was upright until the guest exchanged
        // its sides: under the quarter turn it covers the upright screen, as
        // the device's did once it had, and without one the landscape.
        if (ios32::screenFollowsOrientation() && !Ios32IsASmallWindow(window) && size.width > size.height)
            corner = CGPointZero;
        Ios32KeepGuestsOrigin(window, corner);
    }
    static std::atomic<int> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 6) {
        NSLog(@"ios32: the guest turned %s window (%.3f %.3f %.3f %.3f); kept, over the fit it has "
              @"(%.3f %.3f %.3f %.3f)",
              [layer valueForKey:@"ios32FilmWindow"] ? "the film's" : "its", t.a, t.b, t.c, t.d, fit.a,
              fit.b, fit.c, fit.d);
    }
    return CGAffineTransformConcat(t, fit);
}

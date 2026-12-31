// Part of core/src/bridge/objc_bridge.mm, which includes it; not compiled by
// itself.
//
// Where the keyboard is on the guest's screen, and what a notification about it says to
// the guest. keyboard_notes.mm asks. See docs/uikit.md, "What an app hears of the
// keyboard".

// Where the keyboard is on the guest's screen as it begins and as it ends: `*_level` as
// the guest's window is, `*_told` as its iOS told it, which before iOS 8 was the upright
// screen's whichever way the app was up. `own` is the keyboard's own size.
struct Ios32KeyboardPlaces {
    CGRect begin_level, end_level, begin_told, end_told;
    CGSize own;
};

// `r`, in a window of `size` that is level, as the upright window under it has it.
static CGRect Ios32InTheUprightWindow(CGRect r, int quarter, CGSize size) {
    const ios32::UprightPlace p = ios32::placeInTheUprightWindow(
        {r.origin.x, r.origin.y, r.size.width, r.size.height}, quarter, size.height, size.width);
    return CGRectMake(p.x, p.y, p.w, p.h);
}

// A frame UIKit gives of the keyboard, on a display of `size`. For a window whose controller
// takes a portrait alone, on a display that is on its side, it is the frame the keyboard
// would have on one that is not: its place at the edge below is what holds.
static CGRect Ios32OnThisDisplay(CGRect r, CGSize size) {
    if (fabs(r.size.width - size.height) > 0.5) return r;
    const bool there = r.origin.y < size.width - 0.5;
    return CGRectMake(0, there ? size.height - r.size.height : size.height, size.width, r.size.height);
}

// `begin` and `end` are UIKit's, on the display. The guest's window has its middle at
// `centre` there and at `middle` on the guest's screen, `screen`, and is carried from the
// one to the other by `fit`. `quarter` is the turn the upright screen has under the
// guest's, as in placeInTheUprightWindow.
//
// What the keyboard covers of the guest's screen is told, since the display goes on past
// it: a device's keyboard ended where the screen did. Off the screen it has the size it
// has on it, just past the edge it comes in by.
static Ios32KeyboardPlaces Ios32PlaceTheKeyboard(CGAffineTransform fit, CGPoint centre, CGPoint middle,
                                                 CGRect screen, int quarter, CGRect begin, CGRect end) {
    const CGAffineTransform back = CGAffineTransformInvert(fit);
    const CGAffineTransform to = CGAffineTransformConcat(
        CGAffineTransformConcat(CGAffineTransformMakeTranslation(-centre.x, -centre.y),
                                CGAffineTransformMake(back.a, back.b, back.c, back.d, 0, 0)),
        CGAffineTransformMakeTranslation(middle.x, middle.y));
    // Whole points, and none of them over: the edge a guest puts its field at.
    const auto covered = [&](CGRect r) {
        const CGRect on = CGRectIntersection(CGRectApplyAffineTransform(r, to), screen);
        if (CGRectIsNull(on) || on.size.width < 1 || on.size.height < 1) return CGRectNull;
        return CGRectIntersection(CGRectIntegral(CGRectInset(on, 0.01, 0.01)), screen);
    };
    // The way down the display, on the guest's screen.
    const bool across = fabs(back.c) > fabs(back.d);
    const CGFloat down = (across ? back.c : back.d) < 0 ? -1 : 1;
    const auto past = [&](CGRect on) {
        return across ? CGRectOffset(on, down * on.size.width, 0) : CGRectOffset(on, 0, down * on.size.height);
    };
    CGRect from = covered(begin), at = covered(end);
    const bool was = !CGRectIsNull(from), is = !CGRectIsNull(at);
    if (!was && !is) {
        // It covers nothing of the guest's: the edge, with no depth.
        from = at = across ? CGRectMake(down < 0 ? CGRectGetMinX(screen) : CGRectGetMaxX(screen), screen.origin.y,
                                        0, screen.size.height)
                           : CGRectMake(screen.origin.x, down < 0 ? CGRectGetMinY(screen) : CGRectGetMaxY(screen),
                                        screen.size.width, 0);
    } else if (!was) {
        from = past(at);
    } else if (!is) {
        at = past(from);
    }
    const CGRect larger = is ? at : from;
    return {from, at, Ios32InTheUprightWindow(from, quarter, screen.size), Ios32InTheUprightWindow(at, quarter, screen.size),
            across ? CGSizeMake(larger.size.height, larger.size.width) : larger.size};
}

// `info` with the frames of `at` in the place of UIKit's.
static NSDictionary* Ios32KeyboardInfo(NSDictionary* info, const Ios32KeyboardPlaces& at) {
    NSMutableDictionary* const told = [NSMutableDictionary dictionaryWithDictionary:info];
    const auto middle = [](CGRect r) {
        return [NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r))];
    };
    told[UIKeyboardFrameBeginUserInfoKey] = [NSValue valueWithCGRect:at.begin_told];
    told[UIKeyboardFrameEndUserInfoKey] = [NSValue valueWithCGRect:at.end_told];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    // iPhone OS 2's three, all an app had before 3.2: the middles are the window's, and
    // the bounds are the keyboard's own, whichever way up it is.
    told[UIKeyboardBoundsUserInfoKey] = [NSValue valueWithCGRect:(CGRect){CGPointZero, at.own}];
    told[UIKeyboardCenterBeginUserInfoKey] = middle(at.begin_told);
    told[UIKeyboardCenterEndUserInfoKey] = middle(at.end_told);
#pragma clang diagnostic pop
    return told;
}

// The first responder, which UIKit gives to nobody but the target of an action sent to no
// one in particular.
static UIResponder* g_ios32_first_responder = nil;
@interface UIResponder (Ios32FirstResponder)
- (void)ios32IsTheFirstResponder:(id)sender;
@end
@implementation UIResponder (Ios32FirstResponder)
- (void)ios32IsTheFirstResponder:(id)sender {
    (void)sender;
    g_ios32_first_responder = self;
}
@end
static UIResponder* Ios32FirstResponder() {
    g_ios32_first_responder = nil;
    [UIApplication.sharedApplication sendAction:@selector(ios32IsTheFirstResponder:) to:nil from:nil forEvent:nil];
    UIResponder* const first = g_ios32_first_responder;
    g_ios32_first_responder = nil;
    return first;
}

static bool Ios32IsInAWebPage(UIResponder* one) {
    static Class const page = objc_getClass("WKWebView");
    if (!page || ![one isKindOfClass:[UIView class]]) return false;
    for (UIView* v = (UIView*)one; v; v = v.superview)
        if ([v isKindOfClass:page]) return true;
    return false;
}

struct Ios32KeyboardNote {
    NSNotificationName name;
    ios32::KeyboardTold::Note note;
};
static const std::array<Ios32KeyboardNote, 6>& Ios32KeyboardNotes() {
    using Note = ios32::KeyboardTold::Note;
    static const std::array<Ios32KeyboardNote, 6> all = {{
        {UIKeyboardWillChangeFrameNotification, Note::WillChange},
        {UIKeyboardWillShowNotification, Note::WillShow},
        {UIKeyboardWillHideNotification, Note::WillHide},
        {UIKeyboardDidChangeFrameNotification, Note::DidChange},
        {UIKeyboardDidShowNotification, Note::DidShow},
        {UIKeyboardDidHideNotification, Note::DidHide},
    }};
    return all;
}

static bool Ios32KeyboardNotesKept() {
    static const bool on = [] {
        const char* v = getenv("IOS32_KEYBOARD_NOTES");
        return !(v && *v == '0');
    }();
    return on;
}

// Part of core/src/bridge/objc_bridge.mm: the window for the storyboard an app's Info.plist names.

#if TARGET_OS_IPHONE
// The delegate's `window`, or nil where it has none to give.
static UIWindow* theDelegatesWindow(id delegate) {
    SEL const get = sel_registerName("window");
    if (![delegate respondsToSelector:get]) return nil;
    id const w = ((id (*)(id, SEL))objc_msgSend)(delegate, get);
    return objectOfKind(w, [UIWindow class]) ? (UIWindow*)w : nil;
}

// Puts the storyboard's first controller in a window before the delegate hears of the
// launch: the one its `window` answers, which can be of a class of the app's, or a plain
// one it is given where that is nil. A delegate that takes none gets none, and its
// storyboard is not shown. See the probe's fw_main_storyboard.
static void seatTheMainStoryboard(UIViewController* first, id delegate, CGRect screen,
                                  void (^adopt)(UIWindow*)) {
    UIWindow* w = theDelegatesWindow(delegate);
    if (w) {
        adopt(w);
    } else {
        SEL const set = sel_registerName("setWindow:");
        if (![delegate respondsToSelector:set]) return;
        // Kept, as UIKit keeps it: the delegate's property may hold nothing.
        w = [[UIWindow alloc] initWithFrame:screen];
        adopt(w);
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, set, w);
    }
    w.rootViewController = first;
}

// ...and after it has heard: the window its `window` answers by now, if that is still
// hidden. One the app put in the first one's place has replaced it.
static void showTheMainStoryboard(id delegate, void (^adopt)(UIWindow*)) {
    UIWindow* const w = theDelegatesWindow(delegate);
    if (!w || !w.hidden) return;
    adopt(w);
    [w makeKeyAndVisible];
}
#endif

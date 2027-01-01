// Part of core/src/bridge/objc_bridge.mm: the toolbar of a navigation controller, which stands at
// the foot of its page. See docs/uikit.md, "The toolbar at the foot of a page".

#if TARGET_OS_IPHONE
namespace {

// On a navigation controller, and on its toolbar, its Ios32FootOfAPage. On a page, its items, which
// UIKit is not told of.
static char kIos32FootOfAPage, kIos32ItemsOfAPage;

// UIKit's own, as they were before installTheBarsAtTheFoot.
static NSArray* (*g_items_of_a_page)(id, SEL) = nullptr;
static void (*g_give_a_page_items)(id, SEL, NSArray*, BOOL) = nullptr;

// What an iPhone 5's toolbar says it fits, whatever it is asked with: the screen across, and lower
// where a phone lies on its side.
static CGSize whatAnEraToolbarFits(void) {
    unsigned w = 0, h = 0;
    const char* const told = screenOverride();
    CGSize screen = UIScreen.mainScreen.bounds.size;
    if (told && sscanf(told, "%ux%u", &w, &h) == 2) screen = CGSizeMake(w, h);
    const bool on_its_side = hostInterfaceOrientation() > 2;
    return CGSizeMake(on_its_side ? MAX(screen.width, screen.height) : MIN(screen.width, screen.height),
                      on_its_side && !guestIsPad() ? 32 : 44);
}

// The items a page has for the bar at its foot. UIKit makes a bar of its own for those it knows of,
// so they are taken from it: a nib's are read into the page without a send.
static NSArray* itemsForTheFootOf(UIViewController* page) {
    if (!page) return nil;  // a controller with none yet, and below is no send
    NSArray* const uikits = g_items_of_a_page(page, @selector(toolbarItems));
    if (uikits.count) {
        objc_setAssociatedObject(page, &kIos32ItemsOfAPage, uikits, OBJC_ASSOCIATION_COPY_NONATOMIC);
        g_give_a_page_items(page, @selector(setToolbarItems:animated:), nil, NO);
    }
    return objc_getAssociatedObject(page, &kIos32ItemsOfAPage);
}

// At the foot of the controller's view, or above the tabs where they are down there. Above, and not
// touching them: for a bar that reaches the safe area below it UIKit takes that area off the page once
// more, and the tabs are 83 points of it.
static CGRect placeOfAFootBar(UINavigationController* nav, UIView* around) {
    const CGRect all = around.bounds;
    const CGFloat high = [nav.toolbar sizeThatFits:CGSizeZero].height, apart = 1.0 / (1 << 20);
    CGFloat foot = CGRectGetMaxY(all);
    UITabBarController* const tabs = nav.tabBarController;
    if (UITabBar* const bar = tabs.viewIfLoaded ? tabs.tabBar : nil; bar && !bar.hidden) {
        const CGRect at = [bar convertRect:bar.bounds toView:around];
        if (CGRectIntersectsRect(at, all) && CGRectGetMidY(at) > CGRectGetMidY(all)) foot = CGRectGetMinY(at) - apart;
    }
    return CGRectMake(CGRectGetMinX(all), foot - high, CGRectGetWidth(all), high);
}

static void giveAPageTheFootsInset(UIViewController* page, CGFloat inset) {
    const CGFloat had = insetOfTheFoot(page);
    if (!page || had == inset) return;
    objc_setAssociatedObject(page, &kIos32FootsInset, @(inset), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIEdgeInsets more = page.additionalSafeAreaInsets;
    more.bottom += inset - had;
    page.additionalSafeAreaInsets = more;
}

// Stands the toolbar of a guest's navigation controller where the controller's -isToolbarHidden and
// its page's -toolbarItems have it. `by_the_app`: the app has just shown or hidden it, and it comes up
// from below; otherwise it came or went with a page, and goes along with that.
static void settleTheFoot(UINavigationController* nav, bool by_the_app, bool animated) {
    UIView* const around = nav.viewIfLoaded;
    UIToolbar* const bar = nav.toolbar;
    if (!around || !bar) return;
    Ios32FootOfAPage* foot = objc_getAssociatedObject(nav, &kIos32FootOfAPage);
    const bool first = !foot;
    if (first) {
        // A system that puts it there itself, or an app that has put it somewhere.
        if (bar.superview) return;
        foot = [[Ios32FootOfAPage new] autorelease];
        objc_setAssociatedObject(nav, &kIos32FootOfAPage, foot, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(bar, &kIos32FootOfAPage, foot, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        bar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
        animated = false;
    }
    UIViewController* const page = nav.topViewController;
    NSArray* const items = itemsForTheFootOf(page);
    const bool shown = !nav.toolbarHidden, changes = first || shown != foot->was_shown;
    const CGRect here = placeOfAFootBar(nav, around);
    // Seen through, the page goes on under the bar and has to know of it; otherwise UIKit ends the page
    // above, and looks at the bar for it at the next layout.
    const bool through = bar.translucent, stands = shown && bar.superview == around;
    if (through != foot->through || changes || (stands && bar.bounds.size.height != here.size.height))
        [around setNeedsLayout];
    foot->was_shown = shown;
    foot->through = through;
    giveAPageTheFootsInset(page, shown && through ? here.size.height : 0);
    if (shown && (foot->page != page || foot->items != items)) {
        foot->page = page;
        [foot->items release];
        foot->items = [items retain];
        [bar setItems:itemsFromTheLeft(items) animated:animated && !changes];
    }

    CGRect away = here;
    if (by_the_app || first) away.origin.y = CGRectGetMaxY(around.bounds);
    else away.origin.x -= CGRectGetWidth(here);
    if (!changes) {
        // One the app has taken out, or to another view, is its own affair.
        if (stands && !CGRectEqualToRect(bar.frame, here)) bar.frame = here;
        return;
    }
    if (first && !shown) {
        bar.frame = away;
        bar.hidden = YES;
        [around addSubview:bar];
        return;
    }
    void (^const gone)(void) = ^{
        if (foot->was_shown) return;
        bar.hidden = YES;
        [bar removeFromSuperview];
    };
    if (shown) {
        bar.hidden = NO;
        if (bar.superview != around) [around addSubview:bar];
        if (animated) [UIView performWithoutAnimation:^{ bar.frame = away; }];
    }
    void (^const moves)(void) = ^{ bar.frame = shown ? here : away; };
    id<UIViewControllerTransitionCoordinator> const along = by_the_app ? nil : nav.transitionCoordinator;
    if (animated && along.animated) {
        [along animateAlongsideTransition:^(id) { moves(); } completion:^(id) { gone(); }];
    } else if (animated && by_the_app) {
        [UIView animateWithDuration:UINavigationControllerHideShowBarDuration
                         animations:^{
                             moves();
                             [around layoutIfNeeded];
                         }
                         completion:^(BOOL) { gone(); }];
    } else {
        moves();
        gone();
    }
}

// Whether a toolbar is the app's, or that of a navigation controller of the app's: UIKit gives that one
// its page's items by itself, and the app may never have asked for it.
static bool isAToolbarOfTheApps(UIToolbar* bar, NSArray* items) {
    if (!ofTheClassOrTheGuests(bar, [UIToolbar class])) return false;
    if (t_guest_makes > 0 || theGuestHolds(bar) || objc_getAssociatedObject(bar, &kIos32FootOfAPage)) return true;
    for (UIBarButtonItem* item in items)
        if (theGuestHolds(item)) return true;
    UINavigationController* const nav = (UINavigationController*)bar.superview.nextResponder;
    return [nav isKindOfClass:[UINavigationController class]] && nav.toolbar == bar &&
           (theGuestHolds(nav) || theGuestHolds(nav.topViewController));
}

// Every toolbar of an app's has its items from the left, and says it fits what an iPhone 5's did. Up to
// iOS 18 UIKit lays a controller's out by what it fits, so there only one in no view says that.
static void installWhatAToolbarHolds(void) {
    Class const tools = [UIToolbar class];
    SEL const has = @selector(items), takes = @selector(setItems:animated:), fits = @selector(sizeThatFits:);
    IMP const items = uikitsOwn(tools, has), given = uikitsOwn(tools, takes), fitting = uikitsOwn(tools, fits);
    if (!items || !given || !fitting) return;
    putInPlace(tools, has, imp_implementationWithBlock(^NSArray*(UIToolbar* self) {
        return itemsTheAppGave(((NSArray * (*)(id, SEL))items)(self, has));
    }));
    putInPlace(tools, takes, imp_implementationWithBlock(^(UIToolbar* self, NSArray* now, BOOL animated) {
        NSArray* const all = isAToolbarOfTheApps(self, now) ? itemsFromTheLeft(now) : now;
        ((void (*)(id, SEL, NSArray*, BOOL))given)(self, takes, all, animated);
    }));
    putInPlace(tools, fits, imp_implementationWithBlock(^CGSize(UIToolbar* self, CGSize size) {
        if ((g_bars_top > 0 || !self.superview) && isAToolbarOfTheApps(self, nil)) return whatAnEraToolbarFits();
        return ((CGSize (*)(id, SEL, CGSize))fitting)(self, fits, size);
    }));
}

// UIKit of iOS 26 has a navigation controller's toolbar in no view: its items float over the page, in
// the middle and 28 points up, on no ground. Where it does (g_bars_top, see learnWhereABarStands) a
// guest's stands where an iPhone 5 has it.
static void installTheBarsAtTheFoot(void) {
    if (g_bars_top <= 0) return;
    Class const stack = [UINavigationController class], page = [UIViewController class];
    SEL const reads = @selector(toolbarItems), gives = @selector(setToolbarItems:animated:);
    SEL const hides = @selector(setToolbarHidden:animated:), laid = @selector(viewDidLayoutSubviews);
    g_items_of_a_page = (NSArray * (*)(id, SEL)) uikitsOwn(page, reads);
    g_give_a_page_items = (void (*)(id, SEL, NSArray*, BOOL))uikitsOwn(page, gives);
    IMP const hidden = uikitsOwn(stack, hides), layout = uikitsOwn(stack, laid);
    if (!g_items_of_a_page || !g_give_a_page_items || !hidden || !layout) return;

    putInPlace(page, reads, imp_implementationWithBlock(^NSArray*(UIViewController* self) {
        NSArray* const taken = objc_getAssociatedObject(self, &kIos32ItemsOfAPage);
        return taken ? taken : g_items_of_a_page(self, reads);
    }));
    putInPlace(page, gives, imp_implementationWithBlock(^(UIViewController* self, NSArray* now, BOOL animated) {
        objc_setAssociatedObject(self, &kIos32ItemsOfAPage, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
        g_give_a_page_items(self, gives, now, animated);
        UINavigationController* const nav = self.navigationController;
        if (hasItsBarsInsetNoted(nav) && nav.topViewController == self) settleTheFoot(nav, false, animated);
    }));
    putInPlace(stack, hides, imp_implementationWithBlock(^(UINavigationController* self, BOOL now, BOOL animated) {
        ((void (*)(id, SEL, BOOL, BOOL))hidden)(self, hides, now, animated);
        if (hasItsBarsInsetNoted(self)) settleTheFoot(self, true, animated);
    }));
    // A page that comes or goes, and the bar with it, is laid out once more before it is seen.
    putInPlace(stack, laid, imp_implementationWithBlock(^(UINavigationController* self) {
        ((void (*)(id, SEL))layout)(self, laid);
        if (hasItsBarsInsetNoted(self)) settleTheFoot(self, false, self.transitionCoordinator != nil);
    }));
}

}  // namespace
#endif

// See objc_bridge.h.
void settleTheFootOfAPage(const void* controller) {
#if TARGET_OS_IPHONE
    if (controller && hasItsBarsInsetNoted((UIViewController*)controller))
        settleTheFoot((UINavigationController*)controller, false, false);
#else
    (void)controller;
#endif
}

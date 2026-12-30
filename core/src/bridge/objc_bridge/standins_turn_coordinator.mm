// Part of core/src/bridge/objc_bridge.mm, which includes it; not compiled by
// itself.
//
// The transition coordinator of a turn the launcher tells of. See
// core/include/ios32/turn_coordinator.h.
//
// Today's UIKit makes such a turn itself as the scene turns, with one of its own: its size
// is the window's on the host's screen, and it comes before the status bar has the new
// orientation. It is kept from the guest (ObjCBridge::isKeptFromAController), and this one
// told in its place, with the size of the screen the guest is given.

static bool Ios32GuestHas(UIViewController* controller, SEL selector) {
    ios32::ObjCBridge* const b = ios32::ObjCBridge::live();
    return b && controller && b->guestImplements((void*)controller, sel_getName(selector));
}

// What `c` presents itself: -presentedViewController answers for what presents above it too.
static UIViewController* Ios32PresentedBy(UIViewController* c) {
    UIViewController* const p = c.presentedViewController;
    return p && p.presentingViewController == c && !p.isBeingDismissed ? p : nil;
}

// Whether a coordinator of UIKit's is of a window's change of size -- turned with its scene,
// or placed by the launcher -- and not of a presentation or of a container's own.
static bool Ios32IsAWindowsChange(id<UIViewControllerTransitionCoordinator> with) {
    return with && [[with containerView] isKindOfClass:[UIWindow class]];
}

@implementation Ios32TurnCoordinator {
    UIWindow* window_;
    CGSize size_;
    long from_, to_;
    double duration_;
    // In the order they were told or asked: a controller told by the three messages, or
    // the two blocks of a request, NSNull for what there is none of.
    NSMutableArray<NSArray*>* entries_;
    bool ran_, over_;
}

- (instancetype)initForWindow:(UIWindow*)window size:(CGSize)size from:(long)from to:(long)to duration:(double)duration {
    if ((self = [super init])) {
        window_ = [window retain];
        size_ = size;
        from_ = from;
        to_ = to;
        duration_ = duration;
        entries_ = [NSMutableArray new];
    }
    return self;
}

- (void)dealloc {
    [window_ release];
    [entries_ release];
    [super dealloc];
}

- (void)ios32Tells:(UIViewController*)c size:(CGSize)size {
    SEL const says = @selector(viewWillTransitionToSize:withTransitionCoordinator:);
    if (Ios32GuestHas(c, says))
        ((void (*)(id, SEL, CGSize, id))objc_msgSend)(c, says, size, self);
    else
        [self ios32TellsAsUIKit:c size:size];
}

- (void)ios32Tells:(UIViewController*)c traits:(UITraitCollection*)traits {
    SEL const says = @selector(willTransitionToTraitCollection:withTransitionCoordinator:);
    if (Ios32GuestHas(c, says))
        ((void (*)(id, SEL, id, id))objc_msgSend)(c, says, traits, self);
    else
        [self ios32TellsAsUIKit:c traits:traits];
    // What it presents hears of the traits whether or not it calls super.
    if (UIViewController* const p = Ios32PresentedBy(c)) [self ios32Tells:p traits:traits];
}

- (void)ios32TellsAsUIKit:(UIViewController*)c size:(CGSize)size {
    // One that has the newer method never hears the three.
    if (c.viewIfLoaded.window && !Ios32GuestHas(c, @selector(viewWillTransitionToSize:withTransitionCoordinator:))) {
        [entries_ addObject:@[c, [NSNull null], [NSNull null]]];
        SEL const will = @selector(willRotateToInterfaceOrientation:duration:);
        if (Ios32GuestHas(c, will)) ((void (*)(id, SEL, long, double))objc_msgSend)(c, will, to_, duration_);
    }
    for (UIViewController* child in [[c.childViewControllers copy] autorelease]) [self ios32Tells:child size:size];
    if (UIViewController* const p = Ios32PresentedBy(c)) [self ios32Tells:p size:size];
}

- (void)ios32TellsAsUIKit:(UIViewController*)c traits:(UITraitCollection*)traits {
    for (UIViewController* child in [[c.childViewControllers copy] autorelease])
        [self ios32Tells:child traits:traits];
}

- (void)ios32Begins {
    UIViewController* const root = window_.rootViewController;
    if (!root) return;
    const bool wide = to_ == 3 || to_ == 4, was_wide = from_ == 3 || from_ == 4;
    // A phone's height is compact while it lies across; an iPad's never is.
    if (wide != was_wide && !ios32::guestIsPad()) {
        UITraitCollection* const now = [UITraitCollection traitCollectionWithTraitsFromCollections:@[
            window_.traitCollection,
            [UITraitCollection traitCollectionWithHorizontalSizeClass:UIUserInterfaceSizeClassCompact],
            [UITraitCollection traitCollectionWithVerticalSizeClass:wide ? UIUserInterfaceSizeClassCompact
                                                                         : UIUserInterfaceSizeClassRegular]
        ]];
        [self ios32Tells:root traits:now];
    }
    [self ios32Tells:root size:size_];
}

- (void)ios32RunsBeside {
    ran_ = true;
    SEL const animates = @selector(willAnimateRotationToInterfaceOrientation:duration:);
    for (NSArray* one in [[entries_ copy] autorelease]) {
        if (one[0] != [NSNull null]) {
            if (Ios32GuestHas(one[0], animates))
                ((void (*)(id, SEL, long, double))objc_msgSend)(one[0], animates, to_, duration_);
        } else if (one[1] != [NSNull null]) {
            ((void (^)(id))one[1])(self);
        }
    }
}

- (void)ios32Ends {
    over_ = true;
    SEL const did = @selector(didRotateFromInterfaceOrientation:);
    ios32::ObjCBridge* const b = ios32::ObjCBridge::live();
    for (NSArray* one in [[entries_ copy] autorelease]) {
        if (one[0] != [NSNull null]) {
            const long was = b ? b->noteControllerTurnedWithTheDevice((const void*)one[0], from_, to_) : from_;
            if (Ios32GuestHas(one[0], did)) ((void (*)(id, SEL, long))objc_msgSend)(one[0], did, was);
        } else if (one[2] != [NSNull null]) {
            ((void (^)(id))one[2])(self);
        }
    }
    [entries_ removeAllObjects];
}

- (BOOL)animateAlongsideTransition:(void (^)(id<UIViewControllerTransitionCoordinatorContext>))beside
                        completion:(void (^)(id<UIViewControllerTransitionCoordinatorContext>))after {
    if (ran_ || over_) return NO;
    id const none = [NSNull null];
    [entries_ addObject:@[none, beside ? [[beside copy] autorelease] : none, after ? [[after copy] autorelease] : none]];
    return YES;
}

- (BOOL)animateAlongsideTransitionInView:(UIView*)view
                               animation:(void (^)(id<UIViewControllerTransitionCoordinatorContext>))beside
                              completion:(void (^)(id<UIViewControllerTransitionCoordinatorContext>))after {
    return [self animateAlongsideTransition:beside completion:after];
}

// Never interactive: the device is turned or it is not.
- (void)notifyWhenInteractionEndsUsingBlock:(void (^)(id<UIViewControllerTransitionCoordinatorContext>))handler {}
- (void)notifyWhenInteractionChangesUsingBlock:(void (^)(id<UIViewControllerTransitionCoordinatorContext>))handler {}
- (BOOL)isAnimated { return YES; }
- (BOOL)initiallyInteractive { return NO; }
- (BOOL)isInterruptible { return NO; }
- (BOOL)isInteractive { return NO; }
- (BOOL)isCancelled { return NO; }
- (UIModalPresentationStyle)presentationStyle { return UIModalPresentationNone; }
- (NSTimeInterval)transitionDuration { return duration_; }
- (CGFloat)percentComplete { return 0; }
- (CGFloat)completionVelocity { return 1; }
- (UIViewAnimationCurve)completionCurve { return UIViewAnimationCurveEaseInOut; }
- (UIView*)containerView { return window_; }
- (UIViewController*)viewControllerForKey:(UITransitionContextViewControllerKey)key { return window_.rootViewController; }
- (UIView*)viewForKey:(UITransitionContextViewKey)key { return window_.rootViewController.viewIfLoaded; }

// The turn the window's contents make, as UIKit's own says it: from upright to LandscapeRight
// a quarter turn clockwise.
- (CGAffineTransform)targetTransform {
    static const int quarters[] = {0, 0, 2, 1, 3};
    const int by = from_ >= 1 && from_ <= 4 && to_ >= 1 && to_ <= 4 ? (quarters[to_] - quarters[from_] + 4) % 4 : 0;
    static const CGFloat a[] = {1, 0, -1, 0}, b[] = {0, 1, 0, -1};
    return CGAffineTransformMake(a[by], b[by], -b[by], a[by], 0, 0);
}
@end

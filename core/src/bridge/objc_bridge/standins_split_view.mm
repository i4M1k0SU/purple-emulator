// Part of core/src/bridge/objc_bridge.mm, which includes it: not compiled on its own.
//
// An iPad's split view, as UIKit had it before iOS 8.
//
// Upright, the first page is out and the second has the whole of the view; the
// delegate is handed a button for a bar of its own, and a popover that shows the
// first page. On its side both are in, 320 points of the first and the rest, past
// a line of one point, for the second. Today's UIKit keeps the first in either
// way, laid over the second's left 320 points where a page of the time drew, and
// says none of it to the delegate: its messages of before iOS 8 are declared and
// never sent.
//
// Measured on an iPhone 5 of iOS 9 in an app that says it is on an iPad
// (tools/devprobe, fw_split_view), linked against 4.3, 5.1 and 7.0. The popover is
// a popover for an app linked before 5.1; after that the first page slides in from
// the left over the second, with the popover's object for its handle, and a swipe
// brings it as well as the button. Two things are done that iOS 9 does not do
// and the headers of the time promise: the delegate hears
// -splitViewController:willShowViewController:invalidatingBarButtonItem: as the
// app is turned on its side, without which a button that does nothing is left in
// the app's bar, and -splitViewController:popoverController:willPresentViewController:
// for a popover too.
//
// An app linked against 8.0 or later has UIKit's own, which it was written for:
// see Ios32SplitViewsAreTheEras.

static bool Ios32SplitViewsAreTheEras(void) {
    static const bool uikits = [] {
        const char* v = getenv("IOS32_ERA_SPLIT_VIEW");
        return v && strcmp(v, "0") == 0;
    }();
    return !uikits && ios32::guestLinkedSdkTold() < 8.0;
}

static const CGFloat kIos32SplitFirstWidth = 320, kIos32SplitLine = 1;

// A page's split view, for as long as it is one of its pages, whatever shows it:
// the popover's content has no parent. Not retained; the split view takes it off.
static char kIos32SplitOfThePage;

@class Ios32SplitViewController;

@interface Ios32SplitPopover : Ios32PopoverController {
    // Not retained: the split view retains this one, and takes itself out.
    Ios32SplitViewController* _split;
}
@end

@interface Ios32SplitViewController : UIViewController {
    NSArray* _pages;
    id _delegate;
    BOOL _delegateKept;
    // What the delegate was handed when the first page went out.
    UIBarButtonItem* _button;
    Ios32SplitPopover* _popover;
    // Whether the view has been about to appear, whether the pages have been laid
    // out since, and whether the first of them is out.
    BOOL _shown, _settled, _out;
    // The orientation the view was loaded in.
    int _loadedIn;
    // The first page is over the second, on what takes the touches beside it.
    UIControl* _under;
    // The orientations the delegate wants the first page kept in, a bit each.
    unsigned _kept;
    BOOL _presentsWithGesture;
}
@property(nonatomic, copy) NSArray* viewControllers;
@property(nonatomic, assign) id delegate;
@property(nonatomic, assign) BOOL presentsWithGesture;
@end

@interface Ios32SplitViewController ()
- (void)ios32TellOfThePopover;
- (void)ios32LendTheFirst;
- (void)ios32SlideTheFirstIn:(BOOL)animated;
- (void)ios32SlideTheFirstOut:(BOOL)animated;
- (BOOL)ios32FirstIsOver;
@end

static bool Ios32SplitSlides(void) { return ios32::guestLinkedSdkTold() >= 5.1; }

@implementation Ios32SplitPopover

- (id)initWithPage:(UIViewController*)page of:(Ios32SplitViewController*)split {
    if ((self = [super initWithContentViewController:page])) _split = split;
    return self;
}
- (void)ios32LeaveTheSplitView { _split = nil; }

- (BOOL)isPopoverVisible {
    return _split && Ios32SplitSlides() ? [_split ios32FirstIsOver] : [super isPopoverVisible];
}
- (CGSize)popoverContentSize {
    const CGSize size = [super popoverContentSize];
    // The height of a page that named none.
    if (_split && ios32::guestLinkedSdkTold() >= 7.0 && size.height == kIos32PopoverOpenHeight)
        return CGSizeMake(size.width, 480);
    return size;
}

- (void)ios32PresentFrom:(UIView*)view
                    rect:(CGRect)rect
                    item:(UIBarButtonItem*)item
                  arrows:(NSUInteger)arrows
                animated:(BOOL)animated {
    if (_split && [self isPopoverVisible]) return;
    if (_split && Ios32SplitSlides()) {
        [_split ios32SlideTheFirstIn:animated];
        [_split ios32TellOfThePopover];
        return;
    }
    [_split ios32TellOfThePopover];
    [_split ios32LendTheFirst];
    [super ios32PresentFrom:view rect:rect item:item arrows:arrows animated:animated];
}

- (void)dismissPopoverAnimated:(BOOL)animated {
    if (_split && Ios32SplitSlides())
        [_split ios32SlideTheFirstOut:animated];
    else
        [super dismissPopoverAnimated:animated];
}

@end

// Whether UIKit of before iOS 6 would turn a page to `to`: by the first in the
// chain of its containers that has the app's own word for it, and by
// UIViewController's, which was portrait alone.
static bool Ios32PageTurnsTo(UIViewController* page, NSInteger to) {
    ios32::ObjCBridge* const bridge = ios32::ObjCBridge::live();
    SEL const asks = @selector(shouldAutorotateToInterfaceOrientation:);
    for (int depth = 0; bridge && page && depth < 8; ++depth) {
        if (bridge->guestImplements((void*)page, sel_getName(asks)))
            return ((ios32::GuestBOOL (*)(id, SEL, NSInteger))objc_msgSend)(page, asks, to) != 0;
        if ([page isKindOfClass:UINavigationController.class])
            page = ((UINavigationController*)page).topViewController;
        else if ([page isKindOfClass:UITabBarController.class])
            page = ((UITabBarController*)page).selectedViewController;
        else
            break;
    }
    return to == UIInterfaceOrientationPortrait;
}

@implementation Ios32SplitViewController

- (void)ios32MadeForAnIPad {
    _presentsWithGesture = YES;
    // Forgets its delegate where it outlives the session: see Ios32DismissAlerts.
    Ios32NoteLiveAlert(self);
}

// An iPhone has the class and refuses the app that makes one, as it does for the
// popover's; its text.
- (id)initWithNibName:(NSString*)name bundle:(NSBundle*)bundle {
    if (!ios32::guestIsPad()) {
        [NSException raise:NSInvalidArgumentException
                    format:@"UISplitViewController is only supported when running under "
                           @"UIUserInterfaceIdiomPad"];
    }
    if ((self = [super initWithNibName:name bundle:bundle])) [self ios32MadeForAnIPad];
    return self;
}

// Out of a nib: the pages under the name the nibs of the time have, and otherwise
// the children, which UIViewController's own has made of them.
- (id)initWithCoder:(NSCoder*)coder {
    if (!(self = [super initWithCoder:coder])) return nil;
    [self ios32MadeForAnIPad];
    NSArray* pages = [coder decodeObjectForKey:@"UIViewControllers"];
    if (![pages isKindOfClass:NSArray.class] || !pages.count) pages = self.childViewControllers;
    [self ios32TakePages:pages];
    return self;
}

- (void)dealloc {
    Ios32DropDelegate(&_delegate, &_delegateKept);
    for (UIViewController* page in _pages) [self ios32Forget:page];
    [_popover ios32LeaveTheSplitView];
    [_popover release];
    _button.target = nil;
    [_button release];
    [_under release];
    [_pages release];
    [super dealloc];
}

- (void)ios32Forget:(UIViewController*)page {
    if (objc_getAssociatedObject(page, &kIos32SplitOfThePage) == self)
        objc_setAssociatedObject(page, &kIos32SplitOfThePage, nil, OBJC_ASSOCIATION_ASSIGN);
}

- (UIViewController*)ios32Page:(NSUInteger)n { return _pages.count > n ? _pages[n] : nil; }

- (NSArray*)viewControllers { return [[_pages retain] autorelease]; }

- (void)ios32TakePages:(NSArray*)pages {
    NSArray* const were = [_pages autorelease];
    _pages = [pages copy];
    for (UIViewController* page in were) {
        if ([_pages containsObject:page]) continue;
        [self ios32Forget:page];
        if (page.parentViewController == self) {
            [page willMoveToParentViewController:nil];
            if (page.viewIfLoaded.superview == self.viewIfLoaded) [page.viewIfLoaded removeFromSuperview];
            [page removeFromParentViewController];
        }
    }
    for (UIViewController* page in _pages) {
        objc_setAssociatedObject(page, &kIos32SplitOfThePage, self, OBJC_ASSOCIATION_ASSIGN);
        [self ios32Adopt:page];
    }
}

// UIKit raises for a child that is presented: one in a popover stays its content.
- (BOOL)ios32Adopt:(UIViewController*)page {
    if (page.parentViewController == self) return YES;
    if (page.presentingViewController) return NO;
    [self addChildViewController:page];
    [page didMoveToParentViewController:self];
    return YES;
}

- (void)setViewControllers:(NSArray*)pages {
    if (pages == _pages || [pages isEqualToArray:_pages]) return;
    UIViewController* const first = [self ios32Page:0];
    if (_under && pages.firstObject != first) [self ios32SlideTheFirstOut:NO];
    [self ios32TakePages:pages];
    if (_popover && [self ios32Page:0] != first) _popover.contentViewController = [self ios32Page:0];
    // Loaded as it is given, which the second is not.
    (void)[self ios32Page:0].view;
    if (_settled) [self ios32LayThePages];
}

- (id)delegate { return Ios32DelegateNow(&_delegate); }
- (void)setDelegate:(id)delegate {
    Ios32NameDelegate(&_delegate, &_delegateKept, delegate, false);
    [self ios32AskWhichAreKept];
    if (_settled) [self.view setNeedsLayout];
}
- (void)ios32ForgetDelegate {
    Ios32ForgetDelegate(&_delegate, &_delegateKept);
    [_popover ios32LeaveTheSplitView];
}

- (BOOL)presentsWithGesture { return _presentsWithGesture; }
- (void)setPresentsWithGesture:(BOOL)on { _presentsWithGesture = on; }

// iOS 5's question, put for the four orientations as the delegate is named, and
// again as a turn begins.
- (void)ios32AskWhichAreKept {
    id const d = Ios32DelegateRetained(&_delegate);
    SEL const asks = @selector(splitViewController:shouldHideViewController:inOrientation:);
    _kept = 0;
    if ([d respondsToSelector:asks] && [self ios32Page:0]) {
        for (const NSInteger o : {1, 2, 4, 3}) {
            if (!((ios32::GuestBOOL (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
                    d, asks, self, [self ios32Page:0], o))
                _kept |= 1u << o;
        }
        _kept |= 1;
    }
    [d release];
}

- (BOOL)ios32FirstBelongsOut {
    const int told = ios32::hostInterfaceOrientation();
    // Asked: the delegate's word is for either way. Otherwise out when upright.
    if (_kept & 1) return !(_kept & (1u << told));
    return told != UIInterfaceOrientationLandscapeLeft && told != UIInterfaceOrientationLandscapeRight;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = ios32::guestLinkedSdkTold() >= 7.0 ? [UIColor colorWithWhite:0.7 alpha:1]
                                                                  : UIColor.blackColor;
    // Both are in from here on, for a class of the app's that places them in a
    // -viewWillAppear: of its own and keeps it from this one: they stay as it
    // placed them, and nothing is said of them, until the app is turned.
    _loadedIn = ios32::hostInterfaceOrientation();
    for (UIViewController* page in _pages.reverseObjectEnumerator) {
        if ([self ios32Adopt:page]) [self.view addSubview:page.view];
    }
    if (!Ios32SplitSlides()) return;
    for (const UISwipeGestureRecognizerDirection way :
         {UISwipeGestureRecognizerDirectionRight, UISwipeGestureRecognizerDirectionLeft}) {
        UISwipeGestureRecognizer* const swipe =
            [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(ios32Swiped:)];
        swipe.direction = way;
        swipe.delegate = (id<UIGestureRecognizerDelegate>)self;
        [self.view addGestureRecognizer:swipe];
        [swipe release];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _shown = YES;
    [self ios32LayThePages];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (!_shown && ios32::hostInterfaceOrientation() == _loadedIn) return;
    [self ios32LayThePages];
    // A turn's layout may come before the guest is told of it.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (ios32::ObjCBridge::live() && [self ios32FirstBelongsOut] != _out) [self ios32LayThePages];
    });
}

- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)to duration:(NSTimeInterval)duration {
    [super willRotateToInterfaceOrientation:to duration:duration];
    [self ios32AskWhichAreKept];
    [self.viewIfLoaded setNeedsLayout];
}

// Turned where both pages turn. The second is asked first.
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)to {
    for (UIViewController* page in _pages.reverseObjectEnumerator)
        if (!Ios32PageTurnsTo(page, to)) return NO;
    return _pages.count || to == UIInterfaceOrientationPortrait;
}

- (void)ios32LayThePages {
    if (!ios32::ObjCBridge::live()) return;
    UIViewController *const first = [self ios32Page:0], *const second = [self ios32Page:1];
    const BOOL out = [self ios32FirstBelongsOut];
    if (first && (!_settled || out != _out)) {
        _settled = YES;
        _out = out;
        if (out)
            [self ios32TheFirstGoesOut];
        else
            [self ios32TheFirstComesIn];
    }
    const CGRect all = self.view.bounds;
    const CGFloat rest = kIos32SplitFirstWidth + kIos32SplitLine;
    CGRect left = all, right = all;
    left.size.width = kIos32SplitFirstWidth;
    if (!_out && first) {
        right.origin.x += rest;
        right.size.width = fmax(all.size.width - rest, 0);
    }
    if (second && [self ios32Adopt:second]) {
        if (second.view.superview != self.view) [self.view insertSubview:second.view atIndex:0];
        if (!CGRectEqualToRect(second.view.frame, right)) second.view.frame = right;
    }
    if (_out && !_under) {
        if (first.parentViewController == self) [first.viewIfLoaded removeFromSuperview];
    } else if (first) {
        if (![self ios32Adopt:first]) {
            // Still the content of the popover that is on its way out.
            dispatch_async(dispatch_get_main_queue(), ^{ [self.viewIfLoaded setNeedsLayout]; });
            return;
        }
        _under.frame = all;
        if (first.view.superview != self.view) [self.view addSubview:first.view];
        if (!CGRectEqualToRect(first.view.frame, left)) first.view.frame = left;
    }
}

- (void)ios32TheFirstGoesOut {
    UIViewController* const first = [self ios32Page:0];
    UIViewController* top = Ios32PageOnTop(first);
    NSString* const title = first.title ?: top.title ?: top.navigationItem.title;
    _button.target = nil;
    [_button release];
    _button = [[UIBarButtonItem alloc] initWithTitle:title
                                               style:UIBarButtonItemStylePlain
                                              target:self
                                              action:@selector(ios32ShowOrHideTheFirst:)];
    [_popover ios32LeaveTheSplitView];
    [_popover release];
    _popover = [[Ios32SplitPopover alloc] initWithPage:first of:self];
    id const d = Ios32DelegateRetained(&_delegate);
    SEL const tells =
        @selector(splitViewController:willHideViewController:withBarButtonItem:forPopoverController:);
    if ([d respondsToSelector:tells])
        ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(d, tells, self, first, _button, _popover);
    [d release];
}

- (void)ios32TheFirstComesIn {
    if (!_button) return;
    [_popover dismissPopoverAnimated:NO];
    UIBarButtonItem* const button = [_button autorelease];
    _button = nil;
    id const d = Ios32DelegateRetained(&_delegate);
    SEL const tells = @selector(splitViewController:willShowViewController:invalidatingBarButtonItem:);
    if ([d respondsToSelector:tells])
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(d, tells, self, [self ios32Page:0], button);
    [d release];
    button.target = nil;
}

- (void)ios32ShowOrHideTheFirst:(id)sender {
    if ([_popover isPopoverVisible])
        [_popover dismissPopoverAnimated:YES];
    else
        [_popover presentPopoverFromBarButtonItem:_button
                         permittedArrowDirections:UIPopoverArrowDirectionAny
                                         animated:YES];
}

- (void)ios32TellOfThePopover {
    id const d = Ios32DelegateRetained(&_delegate);
    SEL const tells = @selector(splitViewController:popoverController:willPresentViewController:);
    if ([d respondsToSelector:tells])
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(d, tells, self, _popover, [self ios32Page:0]);
    [d release];
}

// A popover's content is presented, and a child cannot be.
- (void)ios32LendTheFirst {
    UIViewController* const first = [self ios32Page:0];
    if (first.parentViewController != self) return;
    [first willMoveToParentViewController:nil];
    [first.viewIfLoaded removeFromSuperview];
    [first removeFromParentViewController];
}

- (BOOL)ios32FirstIsOver { return _under != nil; }

- (void)ios32SlideTheFirstIn:(BOOL)animated {
    UIViewController* const first = [self ios32Page:0];
    if (_under || !_out || !_shown || !first) return;
    _under = [[UIControl alloc] initWithFrame:self.view.bounds];
    [_under addTarget:self action:@selector(ios32TouchedBeside:) forControlEvents:UIControlEventTouchDown];
    [self.view addSubview:_under];
    [self ios32LayThePages];
    if (!animated || !self.view.window) return;
    const CGPoint there = first.view.center;
    first.view.center = CGPointMake(there.x - kIos32SplitFirstWidth, there.y);
    [UIView animateWithDuration:0.25 animations:^{ first.view.center = there; }];
}

- (void)ios32SlideTheFirstOut:(BOOL)animated {
    UIViewController* const first = [self ios32Page:0];
    if (!_under) return;
    [_under removeFromSuperview];
    [_under release];
    _under = nil;
    if (!animated || !first.viewIfLoaded.window) {
        [self ios32LayThePages];
        return;
    }
    const CGPoint there = first.view.center;
    [UIView animateWithDuration:0.25
        animations:^{ first.view.center = CGPointMake(there.x - kIos32SplitFirstWidth, there.y); }
        completion:^(BOOL) { [self ios32LayThePages]; }];
}

// The popover's delegate has its say over a touch beside it.
- (void)ios32TouchedBeside:(id)sender {
    if (![_popover presentationControllerShouldDismiss:nil]) return;
    [self ios32SlideTheFirstOut:YES];
    [_popover presentationControllerDidDismiss:nil];
}

- (void)ios32Swiped:(UISwipeGestureRecognizer*)swipe {
    if (swipe.direction == UISwipeGestureRecognizerDirectionLeft)
        [self ios32TouchedBeside:swipe];
    else
        [_popover presentPopoverFromBarButtonItem:_button
                         permittedArrowDirections:UIPopoverArrowDirectionAny
                                         animated:YES];
}

// The swipe is there for an app that knows of the button, while the first page is
// out; the one back, while it is over the second.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer*)swipe {
    if (![swipe isKindOfClass:UISwipeGestureRecognizer.class] || !_presentsWithGesture || !_out) return NO;
    if (((UISwipeGestureRecognizer*)swipe).direction == UISwipeGestureRecognizerDirectionLeft)
        return _under != nil;
    return !_under && _button &&
           [self.delegate respondsToSelector:@selector(splitViewController:
                                                      willHideViewController:withBarButtonItem:
                                                      forPopoverController:)];
}

@end

// The split view whose page `page` is, or is in, however it is shown; or nil.
static id Ios32SplitViewOf(UIViewController* page) {
    for (int depth = 0; page && depth < 16; ++depth, page = page.parentViewController)
        if (id const split = objc_getAssociatedObject(page, &kIos32SplitOfThePage)) return split;
    return nil;
}

static bool Ios32IsASplitView(UIViewController* vc) {
    return [vc isKindOfClass:UISplitViewController.class] || [vc isKindOfClass:Ios32SplitViewController.class];
}

// Which view UIKit turns where a controller's view lies in another controller's, in an
// app of before iOS 6 that is in landscape (device). An app of the time held a
// navigation controller's view in a page of its own by -addSubview:, inset a little, and
// presented that page.
//   fw.pagewithin.<page>        in an app whose first controller takes the landscape
//   fw.pagewithin.drawn.<page>  in one that says it is in landscape and draws its own
//                               picture so, with no controller under it
// <page>, each presented without an animation and read a second later:
//   holding   holds such a navigation controller's view
//   refusing  ...and accepts no landscape itself, while what it holds does
//   plainly   holds a plain controller's view instead, which fills it
//   stack     a navigation controller that shows no bar
//   barred    ...that shows its bar
//   tabs      a tab bar controller
//   again     the page of `holding`, presented a second time
//   silent    one that has no -shouldAutorotateToInterfaceOrientation:
// `page` is the view of the page, `held` the one in it and `shown` the one that shows:
// bounds, centre and transform. `level` says whether the last one's x axis runs along
// the window's as the page's does, `along` which way that is.

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *withinWindowOfPage;

@interface DPWithinDrawn : UIView
@end
@implementation DPWithinDrawn
+ (Class)layerClass { return [CAEAGLLayer class]; }
@end

@interface DPWithinHeld : UINavigationController
@end
@implementation DPWithinHeld
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == UIInterfaceOrientationLandscapeRight;
}
@end

@interface DPWithinPage : UIViewController
@property (nonatomic, strong) UIViewController *holds;
@property (nonatomic) CGFloat inset;
@property (nonatomic) BOOL refuses;
@end
@implementation DPWithinPage
- (void)loadView {
    UIView *const plain = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    plain.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.view = plain;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    if (!self.holds) return;
    // The held one's view is asked for first: which of the two is asked first is what an
    // emulator that tells each by itself may stumble over.
    UIView *const held = self.holds.view;
    held.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    held.frame = CGRectMake(self.inset, self.inset, 320 - 2 * self.inset, 480 - 2 * self.inset);
    [self.view addSubview:held];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.holds viewWillAppear:animated];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.holds viewDidAppear:animated];
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return !self.refuses && o == UIInterfaceOrientationLandscapeRight;
}
@end

@interface DPWithinSilent : UIViewController
@end
@implementation DPWithinSilent
- (void)loadView {
    UIView *const plain = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    plain.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.view = plain;
}
@end

static NSString *withinPlace(UIView *v) {
    const CGRect b = v.bounds;
    const CGPoint p = v.center;
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%gx%g at %g,%g [%.0f %.0f %.0f %.0f]", b.size.width, b.size.height, p.x, p.y,
                                      t.a, t.b, t.c, t.d];
}

static CGPoint withinAlong(UIView *v) {
    const CGPoint o = [v convertPoint:CGPointZero toView:nil], x = [v convertPoint:CGPointMake(1, 0) toView:nil];
    return CGPointMake(round(x.x - o.x), round(x.y - o.y));
}

static UIViewController *withinMade(NSString *which, UIViewController *__strong *held,
                                    UIViewController *__strong *shown) {
    if ([which isEqualToString:@"silent"]) return *held = *shown = [DPWithinSilent new];
    DPWithinPage *const inner = [DPWithinPage new];
    *shown = inner;
    if ([which isEqualToString:@"stack"] || [which isEqualToString:@"barred"]) {
        UINavigationController *const stack = [[UINavigationController alloc] initWithRootViewController:inner];
        stack.navigationBarHidden = [which isEqualToString:@"stack"];
        return *held = stack;
    }
    if ([which isEqualToString:@"tabs"]) {
        UITabBarController *const tabs = [UITabBarController new];
        tabs.viewControllers = @[ inner ];
        return *held = tabs;
    }
    DPWithinPage *const page = [DPWithinPage new];
    if ([which isEqualToString:@"plainly"]) {
        page.holds = inner;
    } else {
        DPWithinHeld *const stack = [[DPWithinHeld alloc] initWithRootViewController:inner];
        stack.navigationBarHidden = YES;
        page.holds = stack;
        page.inset = 6;
        page.refuses = [which isEqualToString:@"refusing"];
    }
    *held = page.holds;
    return page;
}

static void withinPages(DPCase *c, BOOL drawn) {
    static UIViewController *first, *page, *held, *shown;
    static NSMutableDictionary *made;
    made = [NSMutableDictionary new];
    withinWindowOfPage = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    if (drawn) {
        [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationLandscapeRight animated:NO];
        [withinWindowOfPage addSubview:[[DPWithinDrawn alloc] initWithFrame:withinWindowOfPage.bounds]];
    }
    first = [DPWithinPage new];
    if (!drawn) [withinWindowOfPage addSubview:first.view];
    [withinWindowOfPage makeKeyAndVisible];
    double at = 1.5;
    for (NSString *which in @[ @"holding", @"refusing", @"plainly", @"stack", @"barred", @"tabs", @"again", @"silent" ]) {
        DPAfter(c, at, ^{
            if (!first.view.superview) [withinWindowOfPage addSubview:first.view];
            NSArray *const was = [which isEqualToString:@"again"] ? made[@"holding"] : nil;
            if (was) {
                page = was[0];
                held = was[1];
                shown = was[2];
            } else {
                page = withinMade(which, &held, &shown);
                made[which] = @[ page, held, shown ];
            }
            [first presentModalViewController:page animated:NO];
        });
        DPAfter(c, at + 1, ^{
            [withinWindowOfPage layoutIfNeeded];
            const CGPoint a = withinAlong(page.view), b = withinAlong(shown.view);
            DPReport(c, [NSString stringWithFormat:@"fw.pagewithin.%@%@", drawn ? @"drawn." : @"", which].UTF8String, YES,
                     nil,
                     DPJObject(@"page", DPJStr(withinPlace(page.view)), @"held", DPJStr(withinPlace(held.view)),
                               @"shown", DPJStr(withinPlace(shown.view)), @"level",
                               DPJBool(CGPointEqualToPoint(a, b)), @"along", DPJStr(NSStringFromCGPoint(a)), nil));
            [first dismissModalViewControllerAnimated:NO];
        });
        at += 2;
    }
}

DP_CASE(fw_page_within, device) { withinPages(c, NO); }

DP_CASE(fw_page_over_drawing, device) { withinPages(c, YES); }

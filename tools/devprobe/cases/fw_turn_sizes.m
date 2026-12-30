// What the controllers of a window are told of a turn since iOS 8: the new size, by
// -viewWillTransitionToSize:withTransitionCoordinator:, or the three messages before it.
//
//   fw.turn.sizes.<how the controllers stand>.toLandscape / .toPortrait
//
// The application is the case's own (src/main.m), so it runs in a launch of its own. The
// device is turned by its own property, which UIKit follows as it follows the real one;
// where that turns nothing it waits a quarter of a minute for each turn to be made by hand.
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import "fw_common.h"
#import "runner.h"

static NSMutableArray *told;
static DPCase *c0;
static UIWindow *window;

static NSString *sized(CGSize s) { return [NSString stringWithFormat:@"%gx%g", s.width, s.height]; }

// A controller that hears the three messages: `name` is who says it.
@interface FWTurnOld : UIViewController
@property(nonatomic, copy) NSString *name;
@end
@implementation FWTurnOld
- (void)say:(NSString *)what {
    [told addObject:[NSString stringWithFormat:@"%@ %@ (bar %d, view %@)", self.name, what,
                     (int)[UIApplication sharedApplication].statusBarOrientation,
                     sized(self.viewIfLoaded.bounds.size)]];
}
- (BOOL)shouldAutorotate { return YES; }
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)to { return to != UIInterfaceOrientationPortraitUpsideDown; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAllButUpsideDown; }
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)to duration:(NSTimeInterval)t {
    [self say:[NSString stringWithFormat:@"willRotate %d", (int)to]];
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)to duration:(NSTimeInterval)t {
    [self say:[NSString stringWithFormat:@"willAnimate %d", (int)to]];
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)from {
    [self say:[NSString stringWithFormat:@"didRotate %d", (int)from]];
}
@end

// ...one that has the newer one as well, and hands it to UIKit first where it is `passing`.
@interface FWTurnNew : FWTurnOld
@property(nonatomic) BOOL passing;
@end
@implementation FWTurnNew
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)with {
    if (self.passing) {
        struct objc_super up = {self, [UIViewController class]};
        ((void (*)(struct objc_super *, SEL, CGSize, id))objc_msgSendSuper)(&up, _cmd, size, with);
    }
    CGAffineTransform const t = [with targetTransform];
    [self say:[NSString stringWithFormat:@"willTransition %@, %@ of %g s turned %g %g, in a %@, style %d, from %@", sized(size),
               [with isAnimated] ? @"animated" : @"at once", [with transitionDuration], t.a, t.b,
               [with containerView] ? ([[with containerView] isKindOfClass:[UIWindow class]] ? @"window" : @"view") : @"nothing",
               (int)[with presentationStyle], [with viewControllerForKey:UITransitionContextFromViewControllerKey] ? @"one" : @"none"]];
    BOOL const taken = [with animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> now) {
        [self say:[NSString stringWithFormat:@"alongside%@", [UIView areAnimationsEnabled] ? @"" : @", not animated"]];
    } completion:^(id<UIViewControllerTransitionCoordinatorContext> now) {
        [self say:[now isCancelled] ? @"completion, cancelled" : @"completion"];
    }];
    if (!taken) [self say:@"not taken"];
}
- (void)willTransitionToTraitCollection:(UITraitCollection *)to withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)with {
    struct objc_super up = {self, [UIViewController class]};
    ((void (*)(struct objc_super *, SEL, id, id))objc_msgSendSuper)(&up, _cmd, to, with);
    [self say:[NSString stringWithFormat:@"willTraits %d %d", (int)to.horizontalSizeClass, (int)to.verticalSizeClass]];
    (void)(BOOL)[with animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> now) {
        [self say:@"traits alongside"];
    } completion:nil];
}
@end

static FWTurnOld *old(NSString *name) {
    FWTurnOld *const c = [FWTurnOld new];
    c.name = name;
    return c;
}
static FWTurnNew *since8(NSString *name, BOOL passing) {
    FWTurnNew *const c = [FWTurnNew new];
    c.name = name;
    c.passing = passing;
    return c;
}
static void put(UIViewController *child, UIViewController *into, CGRect at, UIViewAutoresizing mask) {
    child.view.frame = at;
    child.view.autoresizingMask = mask;
    [into addChildViewController:child];
    [into.view addSubview:child.view];
    [child didMoveToParentViewController:into];
}
static UIViewAutoresizing const kWhole = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

// Two children in each: one that keeps its size and one as large as its parent.
static UIViewController *withChildren(UIViewController *root) {
    root.view.frame = [UIScreen mainScreen].bounds;
    put(old(@"small"), root, CGRectMake(10, 10, 100, 100), 0);
    put(since8(@"small new", NO), root, CGRectMake(10, 120, 100, 100), 0);
    put(old(@"whole"), root, root.view.bounds, kWhole);
    put(since8(@"whole new", NO), root, root.view.bounds, kWhole);
    return root;
}

@interface DPApplication_fw_turn_sizes : UIApplication
@end
@implementation DPApplication_fw_turn_sizes
@end
@interface DPDelegate_fw_turn_sizes : NSObject
@end
@implementation DPDelegate_fw_turn_sizes
- (void)applicationDidFinishLaunching:(UIApplication *)app {
    window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    window.rootViewController = old(@"first");
    [window makeKeyAndVisible];
}
@end

@interface DPApplication_fw_turn_sizes_presented : UIApplication
@end
@implementation DPApplication_fw_turn_sizes_presented
@end
@interface DPDelegate_fw_turn_sizes_presented : DPDelegate_fw_turn_sizes
@end
@implementation DPDelegate_fw_turn_sizes_presented
@end

// Has `next` run a second after the first has heard the end of a turn.
static void afterTheTurn(DPCase *c, int looks, void (^next)(void)) {
    for (NSString *one in told)
        if ([one rangeOfString:@"didRotate"].length || [one rangeOfString:@"completion"].length) looks = 0;
    DPAfter(c, looks ? 0.25 : 1, looks ? ^{ afterTheTurn(c, looks - 1, next); } : next);
}

// Answers nil to keep the window as it is.
typedef UIViewController *(^Made)(void);
static void turnEach(DPCase *c, NSArray *stands, NSUInteger i) {
    static UIWindow *probes;
    if (!i) {
        // Without the probe's own, so that one window turns.
        probes = [UIApplication sharedApplication].keyWindow;
        probes.hidden = YES;
        [window makeKeyWindow];
    }
    if (i >= stands.count) {
        probes.hidden = NO;
        [probes makeKeyWindow];
        window.hidden = YES;
        window.rootViewController = nil;
        return;
    }
    UIViewController *const root = ((Made)stands[i][1])();
    if (root) window.rootViewController = root;
    DPAfter(c, 1.5, ^{
        void (^turn)(int, NSString *, void (^)(void)) = ^(int to, NSString *name, void (^next)(void)) {
            told = [NSMutableArray new];
            [[UIDevice currentDevice] setValue:@(to) forKey:@"orientation"];
            afterTheTurn(c, 60, ^{
                DPReport(c, [NSString stringWithFormat:@"fw.turn.sizes.%@.%@", stands[i][0], name].UTF8String, YES, nil,
                         DPJStr([told componentsJoinedByString:@"; "]));
                next();
            });
        };
        turn(3, @"toLandscape", ^{
            turn(4, @"toTheOther", ^{ turn(1, @"toPortrait", ^{ turnEach(c, stands, i + 1); }); });
        });
    });
}

static UIViewController *presenting(UIViewController *root, UIViewController *presented, UIModalPresentationStyle style) {
    presented.modalPresentationStyle = style;
    DPAfter(c0, 0.2, ^{ [root presentViewController:presented animated:NO completion:nil]; });
    return root;
}
static UIViewController *navigation(UIViewController *below, UIViewController *top) {
    UINavigationController *const n = [[UINavigationController alloc] initWithRootViewController:below];
    [n pushViewController:top animated:NO];
    return n;
}
static UIViewController *tabs(UIViewController *selected, UIViewController *other) {
    UITabBarController *const t = [UITabBarController new];
    t.viewControllers = @[selected, other];
    return t;
}

// Whether it runs: asked for by name, in a launch of its own.
static BOOL alone(DPCase *c, NSString *name) {
    c0 = c;
    if ([DPAskedFor() isEqual:name]) return YES;
    DPSkip(c, "fw.turn.sizes", "asked for by name in a launch of its own");
    return NO;
}

DP_CASE(fw_turn_sizes, device) {
    if (!alone(c, @"fw_turn_sizes")) return;
    turnEach(c, @[
        @[@"old", ^UIViewController *{ return withChildren(old(@"root")); }],
        @[@"new", ^UIViewController *{ return withChildren(since8(@"root new", NO)); }],
        @[@"passing", ^UIViewController *{ return withChildren(since8(@"root new", YES)); }],
        @[@"navigation", ^UIViewController *{ return navigation(old(@"below"), old(@"top")); }],
        @[@"navigation new", ^UIViewController *{ return navigation(since8(@"below new", NO), since8(@"top new", NO)); }],
        @[@"tabs", ^UIViewController *{ return tabs(old(@"selected"), old(@"other")); }],
        @[@"tabs new", ^UIViewController *{ return tabs(since8(@"selected new", NO), since8(@"other new", NO)); }],
    ], 0);
}

DP_CASE(fw_turn_sizes_presented, device) {
    if (!alone(c, @"fw_turn_sizes_presented")) return;
    turnEach(c, @[
        @[@"presented", ^UIViewController *{ return presenting(withChildren(old(@"root")), withChildren(old(@"presented")), UIModalPresentationFullScreen); }],
        @[@"presented new", ^UIViewController *{ return presenting(old(@"root"), since8(@"presented new", NO), UIModalPresentationFullScreen); }],
        @[@"presented by new", ^UIViewController *{ return presenting(since8(@"root new", NO), old(@"presented"), UIModalPresentationFullScreen); }],
        @[@"presented by passing", ^UIViewController *{ return presenting(since8(@"root new", YES), old(@"presented"), UIModalPresentationFullScreen); }],
        @[@"presented over", ^UIViewController *{ return presenting(withChildren(old(@"root")), old(@"presented"), UIModalPresentationOverFullScreen); }],
        @[@"presented over new", ^UIViewController *{ return presenting(since8(@"root new", NO), since8(@"presented new", NO), UIModalPresentationOverFullScreen); }],
        @[@"presented over passing", ^UIViewController *{ return presenting(since8(@"root new", YES), since8(@"presented new", NO), UIModalPresentationOverFullScreen); }],
    ], 0);
}

@interface DPApplication_fw_turn_sizes_first : UIApplication
@end
@implementation DPApplication_fw_turn_sizes_first
@end
@interface DPDelegate_fw_turn_sizes_first : NSObject
@end
@implementation DPDelegate_fw_turn_sizes_first
- (void)applicationDidFinishLaunching:(UIApplication *)app {
    window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    window.rootViewController = withChildren(old(@"root"));
    [window makeKeyAndVisible];
}
@end

// With the controller the window has had since the launch, which is the only one an app from
// before iOS 6 has turned.
DP_CASE(fw_turn_sizes_first, device) {
    if (!alone(c, @"fw_turn_sizes_first")) return;
    turnEach(c, @[
        @[@"first", ^UIViewController *{ return nil; }],
        @[@"first presented", ^UIViewController *{
            UIViewController *const root = presenting(window.rootViewController, withChildren(old(@"presented")), UIModalPresentationFullScreen);
            return root ? nil : root;
        }],
    ], 0);
}

@interface DPApplication_fw_turn_sizes_back : UIApplication
@end
@implementation DPApplication_fw_turn_sizes_back
@end
@interface DPDelegate_fw_turn_sizes_back : NSObject
@end
@implementation DPDelegate_fw_turn_sizes_back
- (void)applicationDidFinishLaunching:(UIApplication *)app {
    window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    window.rootViewController = navigation(old(@"first page"), old(@"page"));
    [window makeKeyAndVisible];
}
@end

// What one hears that was not on the screen as the device was turned, once it is back:
// the page under a presented one, and the page under the top of a navigation controller.
DP_CASE(fw_turn_sizes_back, device) {
    if (!alone(c, @"fw_turn_sizes_back")) return;
    UINavigationController *const pages = (UINavigationController *)window.rootViewController;
    void (^turned)(int, void (^)(void)) = ^(int to, void (^next)(void)) {
        told = [NSMutableArray new];
        [[UIDevice currentDevice] setValue:@(to) forKey:@"orientation"];
        afterTheTurn(c, 60, next);
    };
    void (^back)(NSString *, void (^)(void), void (^)(void)) = ^(NSString *name, void (^goes)(void), void (^next)(void)) {
        told = [NSMutableArray new];
        goes();
        DPAfter(c, 1.5, ^{
            DPReport(c, [@"fw.turn.sizes.back." stringByAppendingString:name].UTF8String, YES, nil,
                     DPJStr([told componentsJoinedByString:@"; "]));
            next();
        });
    };
    static UIWindow *probes;
    probes = [UIApplication sharedApplication].keyWindow;
    probes.hidden = YES;
    [window makeKeyWindow];
    [pages presentViewController:old(@"presented") animated:NO completion:nil];
    DPAfter(c, 1.5, ^{
        turned(3, ^{
            back(@"dismissed", ^{ [pages dismissViewControllerAnimated:NO completion:nil]; }, ^{
                back(@"popped", ^{ [pages setViewControllers:@[pages.viewControllers[0]] animated:NO]; }, ^{
                    probes.hidden = NO;
                    [probes makeKeyWindow];
                    window.hidden = YES;
                    window.rootViewController = nil;
                });
            });
        });
    });
}

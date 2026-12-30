// The order a turn of the device is told in: the delegate, observers of the
// notifications and the window's controller, each with the bar's orientation, the bar's
// frame and the size of the controller's view as it is told.
//
//   fw.turn.order.toLandscape / .toTheOther / .toPortrait
//
// The delegate is the case's own (src/main.m), so it runs in a launch of its own. The
// device is turned by its own property, which UIKit follows as it follows the real one;
// where that turns nothing it waits a quarter of a minute for each turn to be made by hand.
#import <UIKit/UIKit.h>
#import "fw_common.h"
#import "runner.h"

static NSMutableArray *told;
static UIWindow *window;

static void note(NSString *what) {
    UIApplication *const app = [UIApplication sharedApplication];
    CGRect const bar = app.statusBarFrame;
    CGSize const view = window.rootViewController.viewIfLoaded.bounds.size;
    [told addObject:[NSString stringWithFormat:@"%@ (bar %d %gx%g, view %gx%g)", what, (int)app.statusBarOrientation,
                                               bar.size.width, bar.size.height, view.width, view.height]];
}
static NSString *sized(CGRect r) { return [NSString stringWithFormat:@"%g,%g %gx%g", r.origin.x, r.origin.y, r.size.width, r.size.height]; }

@interface FWTurnOrderController : UIViewController
@end
@implementation FWTurnOrderController
- (BOOL)shouldAutorotate { return YES; }
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)to {
    note([NSString stringWithFormat:@"controller asked %d", (int)to]);
    return to != UIInterfaceOrientationPortraitUpsideDown;
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAllButUpsideDown; }
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)to duration:(NSTimeInterval)t {
    note([NSString stringWithFormat:@"controller willRotate %d", (int)to]);
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)to duration:(NSTimeInterval)t {
    note([NSString stringWithFormat:@"controller willAnimate %d", (int)to]);
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)from {
    note([NSString stringWithFormat:@"controller didRotate %d", (int)from]);
}
@end

@interface DPApplication_fw_turn_order : UIApplication
@end
@implementation DPApplication_fw_turn_order
@end
@interface DPDelegate_fw_turn_order : NSObject
@end
@implementation DPDelegate_fw_turn_order
// The app's first window, which is the only one UIKit turns for an app from before iOS 6.
- (void)applicationDidFinishLaunching:(UIApplication *)app {
    window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    window.rootViewController = [FWTurnOrderController new];
    [window makeKeyAndVisible];
}
- (void)application:(UIApplication *)app willChangeStatusBarOrientation:(UIInterfaceOrientation)to duration:(NSTimeInterval)t {
    note([NSString stringWithFormat:@"delegate willOrientation %d", (int)to]);
}
- (void)application:(UIApplication *)app didChangeStatusBarOrientation:(UIInterfaceOrientation)from {
    note([NSString stringWithFormat:@"delegate didOrientation %d", (int)from]);
}
- (void)application:(UIApplication *)app willChangeStatusBarFrame:(CGRect)to {
    note([NSString stringWithFormat:@"delegate willFrame %@", sized(to)]);
}
- (void)application:(UIApplication *)app didChangeStatusBarFrame:(CGRect)from {
    note([NSString stringWithFormat:@"delegate didFrame %@", sized(from)]);
}
@end

static void observe(NSMutableArray *held, NSString *name, NSString *as, NSString *key) {
    [held addObject:[[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
        id const value = key ? n.userInfo[key] : nil;
        NSString *const with = [value isKindOfClass:[NSNumber class]] ? [value description]
                             : value ? sized([value CGRectValue]) : @"";
        note([NSString stringWithFormat:@"notification %@ %@", as, with]);
    }]];
}

// Has `next` run a second after the controller has heard the end of a turn.
static void afterTheTurn(DPCase *c, int looks, void (^next)(void)) {
    for (NSString *one in told)
        if ([one hasPrefix:@"controller didRotate"]) looks = 0;
    DPAfter(c, looks ? 0.25 : 1, looks ? ^{ afterTheTurn(c, looks - 1, next); } : next);
}

DP_CASE(fw_turn_order, device) {
    if (![DPAskedFor() isEqual:@"fw_turn_order"]) {
        DPSkip(c, "fw.turn.order", "asked for by name in a launch of its own");
        return;
    }
    static NSMutableArray *held;
    held = [NSMutableArray new];
    told = [NSMutableArray new];
    observe(held, UIApplicationWillChangeStatusBarOrientationNotification, @"willOrientation", UIApplicationStatusBarOrientationUserInfoKey);
    observe(held, UIApplicationDidChangeStatusBarOrientationNotification, @"didOrientation", UIApplicationStatusBarOrientationUserInfoKey);
    observe(held, UIApplicationWillChangeStatusBarFrameNotification, @"willFrame", UIApplicationStatusBarFrameUserInfoKey);
    observe(held, UIApplicationDidChangeStatusBarFrameNotification, @"didFrame", UIApplicationStatusBarFrameUserInfoKey);
    observe(held, UIDeviceOrientationDidChangeNotification, @"device", nil);
    [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
    // Without the probe's own, so that one window turns.
    static UIWindow *probes;
    probes = [UIApplication sharedApplication].keyWindow;
    probes.hidden = YES;
    [window makeKeyWindow];
    void (^turn)(int, const char *, void (^)(void)) = ^(int to, const char *name, void (^next)(void)) {
        [told removeAllObjects];
        [[UIDevice currentDevice] setValue:@(to) forKey:@"orientation"];
        afterTheTurn(c, 60, ^{
            DPReport(c, name, YES, nil, DPJStr([told componentsJoinedByString:@"; "]));
            next();
        });
    };
    void (^const end)(void) = ^{
        for (id one in held) [[NSNotificationCenter defaultCenter] removeObserver:one];
        [[UIDevice currentDevice] endGeneratingDeviceOrientationNotifications];
        probes.hidden = NO;
        [probes makeKeyWindow];
        window.hidden = YES;
        window.rootViewController = nil;
    };
    DPAfter(c, 1, ^{
        turn(3, "fw.turn.order.toLandscape", ^{
            turn(4, "fw.turn.order.toTheOther", ^{ turn(1, "fw.turn.order.toPortrait", end); });
        });
    });
}

// A picture an app puts into a bar for its ground, and what of the bar is drawn over it
// (device).
//   fw.ground.<bar>.<how>   <bar> is "nav", a navigation bar with a title and two buttons, "own",
//                           the bar of a navigation controller, "tool" and "tab"; <how> is "at0",
//                           "at1" and "at2", put in at that index, "add", added, "back", added and
//                           sent to the back, or "gone", put in at 0 and taken out:
//                           [the index it says it is at, how many views the bar says it has,
//                            whether a button of the bar's is touched through it, whether its
//                            colour is seen between the buttons]
//   fw.ground.<bar>.<how>.later   the same after the bar was given a title or an item more

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface GroundView : UIView
@end
@implementation GroundView
@end

static UIWindow *groundWindow;

static BOOL isBlue(UIView *bar, CGPoint at) {
    unsigned char p[4] = {0, 0, 0, 0};
    UIGraphicsBeginImageContextWithOptions(bar.bounds.size, NO, 1);
    [bar drawViewHierarchyInRect:bar.bounds afterScreenUpdates:YES];
    UIImage *const made = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    CGColorSpaceRef const space = CGColorSpaceCreateDeviceRGB();
    CGContextRef const one = CGBitmapContextCreate(p, 1, 1, 8, 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(one, CGRectMake(-at.x, at.y + 1 - made.size.height, made.size.width, made.size.height), made.CGImage);
    CGContextRelease(one);
    CGColorSpaceRelease(space);
    return p[2] > 150 && p[0] < 90 && p[1] < 90;
}

static UIBarButtonItem *groundItem(NSString *title) {
    return [[UIBarButtonItem alloc] initWithTitle:title style:UIBarButtonItemStyleBordered target:nil action:nil];
}

static NSArray *groundMade(NSString *what) {
    if ([what isEqualToString:@"own"]) {
        UIViewController *const page = [UIViewController new];
        page.navigationItem.title = @"Title";
        page.navigationItem.leftBarButtonItem = groundItem(@"Left");
        page.navigationItem.rightBarButtonItem = groundItem(@"Right");
        UINavigationController *const nav = [[UINavigationController alloc] initWithRootViewController:page];
        groundWindow.rootViewController = nav;
        [nav.view layoutIfNeeded];
        return @[ nav.navigationBar, nav ];
    }
    const CGRect f = CGRectMake(0, 60, 320, [what isEqualToString:@"tab"] ? 49 : 44);
    if ([what isEqualToString:@"nav"]) {
        UINavigationBar *const bar = [[UINavigationBar alloc] initWithFrame:f];
        UINavigationItem *const item = [[UINavigationItem alloc] initWithTitle:@"Title"];
        item.leftBarButtonItem = groundItem(@"Left");
        item.rightBarButtonItem = groundItem(@"Right");
        [bar pushNavigationItem:item animated:NO];
        return @[ bar, item ];
    }
    if ([what isEqualToString:@"tool"]) {
        UIToolbar *const bar = [[UIToolbar alloc] initWithFrame:f];
        bar.items = @[ groundItem(@"Left"), [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
                       groundItem(@"Right") ];
        return @[ bar, bar ];
    }
    UITabBar *const bar = [[UITabBar alloc] initWithFrame:f];
    bar.items = @[ [[UITabBarItem alloc] initWithTitle:@"One" image:nil tag:1], [[UITabBarItem alloc] initWithTitle:@"Two" image:nil tag:2] ];
    bar.selectedItem = bar.items[0];
    return @[ bar, bar ];
}

static NSString *groundSaid(UIView *bar, UIView *mine, NSString *what) {
    UIView *const hit = [bar hitTest:CGPointMake([what isEqualToString:@"tab"] ? 100 : 25, 22) withEvent:nil];
    const NSUInteger at = [bar.subviews indexOfObjectIdenticalTo:mine];
    return [NSString stringWithFormat:@"[%ld, %lu, %d, %d]", at == NSNotFound ? -1L : (long)at, (unsigned long)bar.subviews.count,
                                      hit != nil && hit != mine && hit != bar, isBlue(bar, CGPointMake([what isEqualToString:@"tab"] ? 160 : 100, 30))];
}

static void groundAsk(DPCase *c, NSString *what, NSString *how, double at) {
    __block NSArray *made;
    __block GroundView *mine;
    DPAfter(c, at, ^{
        made = groundMade(what);
        UIView *const bar = made[0];
        if (!bar.superview) [groundWindow addSubview:bar];
        [bar layoutIfNeeded];
        mine = [[GroundView alloc] initWithFrame:bar.bounds];
        mine.backgroundColor = [UIColor blueColor];
        if ([how hasPrefix:@"at"]) [bar insertSubview:mine atIndex:[how substringFromIndex:2].intValue];
        if ([how isEqualToString:@"add"] || [how isEqualToString:@"back"]) [bar addSubview:mine];
        if ([how isEqualToString:@"back"]) [bar sendSubviewToBack:mine];
        if ([how isEqualToString:@"gone"]) {
            [bar insertSubview:mine atIndex:0];
            [mine removeFromSuperview];
        }
    });
    DPAfter(c, at + 0.4, ^{
        UIView *const bar = made[0];
        DPReport(c, [NSString stringWithFormat:@"fw.ground.%@.%@", what, how].UTF8String, YES, nil, groundSaid(bar, mine, what));
        if ([what isEqualToString:@"own"]) {
            UIViewController *const next = [UIViewController new];
            next.navigationItem.title = @"Next";
            next.navigationItem.leftBarButtonItem = groundItem(@"Left");
            [(UINavigationController *)made[1] pushViewController:next animated:NO];
        }
        if ([what isEqualToString:@"nav"]) ((UINavigationItem *)made[1]).title = @"Longer";
        if ([what isEqualToString:@"tool"]) ((UIToolbar *)bar).items = @[ groundItem(@"Left"), groundItem(@"Other") ];
        if ([what isEqualToString:@"tab"]) ((UITabBar *)bar).selectedItem = ((UITabBar *)bar).items[1];
    });
    DPAfter(c, at + 0.8, ^{
        UIView *const bar = made[0];
        DPReport(c, [NSString stringWithFormat:@"fw.ground.%@.%@.later", what, how].UTF8String, YES, nil, groundSaid(bar, mine, what));
        if ([what isEqualToString:@"own"]) groundWindow.rootViewController = [UIViewController new];
        else [bar removeFromSuperview];
        made = nil;
    });
}

static void groundRun(DPCase *c, NSArray *bars) {
    groundWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    groundWindow.backgroundColor = [UIColor whiteColor];
    groundWindow.rootViewController = [UIViewController new];
    [groundWindow makeKeyAndVisible];
    double at = 0.2;
    for (NSString *what in bars)
        for (NSString *how in @[ @"at0", @"at1", @"at2", @"add", @"back", @"gone" ]) {
            groundAsk(c, what, how, at);
            at += 1.0;
        }
}

DP_CASE(fw_bar_ground, device) { groundRun(c, @[ @"nav", @"own" ]); }
DP_CASE(fw_bar_ground_low, device) { groundRun(c, @[ @"tool", @"tab" ]); }

// What an app's window says of its own turn, shown and not, and what it says of a
// turn the app gives it (device). An app of iPhone OS 2 that draws its landscape in
// the upright window reads the window's transform, turns that a quarter and gives it
// to its view.
//   fw.windowturn.<how>.<step>
// <how>: `plain`, a window as it is made; `bar`, the status bar said to be landscape
// first; `root`, with a root controller that takes every orientation.
// <step>: `made` before it is shown, `shown` right after, `later` half a second on;
// `turned` given a quarter turn, `wide` given the bounds with the sides exchanged
// then, `wide.later` half a second on; `level` given the identity again and its
// bounds; `scaled` given a scale of a half, `scaled.later`; `moved` that window's
// centre set, `framed` its frame, `framed.later`.
// <how> `small` is a window of 160x100 beside the first: `made`, `shown`, `later`,
// `moved`, `framed`, `turned` a quarter, `wide` with the sides exchanged, and
// `wide.later`; its `view` is the window's own corners in the first window.
// `turn` is the transform, and `view` where a view the app turned as above has the
// first corner and the last of its bounds, in the window.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *windowTurnWindow, *windowTurnSmall;
static UIView *windowTurnView;

@interface WindowTurnController : UIViewController
@end
@implementation WindowTurnController
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)to {
    return YES;
}
@end

static NSString *windowTurnRect(CGRect r) {
    return [NSString stringWithFormat:@"%ld,%ld %ldx%ld", lround(r.origin.x), lround(r.origin.y), lround(r.size.width), lround(r.size.height)];
}

static void windowTurnSaid(DPCase *c, UIWindow *w, NSString *how, NSString *step) {
    const CGAffineTransform t = w.transform;
    // Rounded, so that a turn's cosine of nearly nothing has no sign.
    long hundredths[6] = {lround(t.a * 100), lround(t.b * 100), lround(t.c * 100), lround(t.d * 100), lround(t.tx * 100), lround(t.ty * 100)};
    NSMutableArray *turn = [NSMutableArray new];
    for (int i = 0; i < 6; ++i) [turn addObject:[NSString stringWithFormat:@"%ld", hundredths[i]]];
    const BOOL small = w == windowTurnSmall;
    UIView *of = small ? w : windowTurnView;
    UIWindow *in = small ? windowTurnWindow : w;
    const CGSize s = of.bounds.size;
    const CGPoint first = [of convertPoint:CGPointZero toView:in];
    const CGPoint last = [of convertPoint:CGPointMake(s.width, s.height) toView:in];
    DPReport(c, [NSString stringWithFormat:@"fw.windowturn.%@.%@", how, step].UTF8String, YES, nil,
             DPJObject(@"turn", DPJStr([turn componentsJoinedByString:@" "]), @"frame", DPJStr(windowTurnRect(w.frame)),
                       @"bounds", DPJStr(windowTurnRect(w.bounds)),
                       @"center", DPJStr(([NSString stringWithFormat:@"%ld,%ld", lround(w.center.x), lround(w.center.y)])),
                       @"view", DPJStr(([NSString stringWithFormat:@"%ld,%ld %ld,%ld", lround(first.x), lround(first.y), lround(last.x), lround(last.y)])),
                       nil));
}

static void windowTurnShow(DPCase *c, NSString *how) {
    windowTurnWindow.hidden = YES;
    [UIApplication sharedApplication].statusBarOrientation =
        [how isEqualToString:@"bar"] ? UIInterfaceOrientationLandscapeRight : UIInterfaceOrientationPortrait;
    const CGRect screen = [UIScreen mainScreen].bounds;
    UIWindow *w = windowTurnWindow = [[UIWindow alloc] initWithFrame:screen];
    windowTurnWindow.backgroundColor = [UIColor grayColor];
    windowTurnView = [[UIView alloc] initWithFrame:screen];
    windowTurnView.backgroundColor = [UIColor redColor];
    if ([how isEqualToString:@"root"]) windowTurnWindow.rootViewController = [WindowTurnController new];
    [windowTurnWindow addSubview:windowTurnView];
    windowTurnSaid(c, w, how, @"made");
    [windowTurnWindow makeKeyAndVisible];
    windowTurnSaid(c, w, how, @"shown");
}

static void windowTurnStep(DPCase *c, NSString *how, int step) {
    UIWindow *w = windowTurnWindow;
    const CGRect was = w.bounds, wide = CGRectMake(0, 0, was.size.height, was.size.width);
    switch (step) {
        case 0:
            // As the apps wrote it.
            windowTurnView.center = CGPointMake(CGRectGetMidX(was), CGRectGetMidY(was));
            windowTurnView.transform = CGAffineTransformRotate(w.transform, M_PI_2);
            windowTurnView.bounds = wide;
            windowTurnSaid(c, w, how, @"later");
            break;
        case 1:
            w.transform = CGAffineTransformMakeRotation(M_PI_2);
            windowTurnSaid(c, w, how, @"turned");
            w.bounds = wide;
            windowTurnSaid(c, w, how, @"wide");
            break;
        case 2:
            windowTurnSaid(c, w, how, @"wide.later");
            w.transform = CGAffineTransformIdentity;
            w.bounds = wide;
            windowTurnSaid(c, w, how, @"level");
            w.transform = CGAffineTransformMakeScale(0.5, 0.5);
            windowTurnSaid(c, w, how, @"scaled");
            break;
        case 3:
            windowTurnSaid(c, w, how, @"scaled.later");
            w.center = CGPointMake(100, 200);
            windowTurnSaid(c, w, how, @"moved");
            w.frame = CGRectMake(40, 60, 160, 240);
            windowTurnSaid(c, w, how, @"framed");
            break;
        case 4:
            windowTurnSaid(c, w, how, @"framed.later");
            w.transform = CGAffineTransformIdentity;
            break;
    }
}

static void windowTurnSmallStep(DPCase *c, int step) {
    NSString *how = @"small";
    if (step == 0) {
        windowTurnSmall = [[UIWindow alloc] initWithFrame:CGRectMake(80, 200, 160, 100)];
        windowTurnSmall.backgroundColor = [UIColor greenColor];
        windowTurnSmall.windowLevel = UIWindowLevelAlert;
    }
    UIWindow *w = windowTurnSmall;
    switch (step) {
        case 0:
            windowTurnSaid(c, w, how, @"made");
            w.hidden = NO;
            windowTurnSaid(c, w, how, @"shown");
            break;
        case 1:
            windowTurnSaid(c, w, how, @"later");
            w.center = CGPointMake(200, 300);
            windowTurnSaid(c, w, how, @"moved");
            w.frame = CGRectMake(20, 30, 160, 100);
            windowTurnSaid(c, w, how, @"framed");
            break;
        case 2:
            w.transform = CGAffineTransformMakeRotation(M_PI_2);
            windowTurnSaid(c, w, how, @"turned");
            w.bounds = CGRectMake(0, 0, 100, 160);
            windowTurnSaid(c, w, how, @"wide");
            break;
        case 3:
            windowTurnSaid(c, w, how, @"wide.later");
            w.hidden = YES;
            break;
    }
}

DP_CASE(fw_window_turn, device) {
    double at = 0.3;
    for (NSString *how in @[ @"plain", @"bar", @"root" ]) {
        DPAfter(c, at, ^{ windowTurnShow(c, how); });
        for (int step = 0; step < 5; ++step) DPAfter(c, at + 0.6 * (step + 1), ^{ windowTurnStep(c, how, step); });
        at += 3.8;
    }
    DPAfter(c, at, ^{ windowTurnShow(c, @"under"); });
    for (int step = 0; step < 4; ++step) DPAfter(c, at + 0.6 * (step + 1), ^{ windowTurnSmallStep(c, step); });
    DPAfter(c, at + 3.0, ^{
        windowTurnWindow.hidden = YES;
        [UIApplication sharedApplication].statusBarOrientation = UIInterfaceOrientationPortrait;
    });
}

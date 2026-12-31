// Where a landscape app's page is in its window's points: the window's bounds and
// frame, and a point and a rectangle of the page taken to the window and to nil and
// back (device). -[UITouch locationInView:] answers in the same points where it is
// asked of the window or of nil; a program cannot make a touch.
//   fw.window.points   the first window of an app that starts in landscape, its root
//                      controller's view 568x320 or 480x320
// UIKit turns an app's first window alone. To be asked of a build for an SDK before
// iOS 6, of one for 7 and of one for 8.0, with an Info.plist that names a landscape.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPPointsController : UIViewController
@end
@implementation DPPointsController
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == UIInterfaceOrientationLandscapeRight;
}
@end

static UIWindow *s_window;

static NSString *point(CGPoint p) {
    return DPJStr([NSString stringWithFormat:@"%.0f,%.0f", p.x, p.y]);
}
static NSString *rect(CGRect r) {
    return DPJStr([NSString stringWithFormat:@"%.0f %.0f %.0f %.0f", r.origin.x, r.origin.y, r.size.width, r.size.height]);
}

DP_LAUNCH_CASE(fw_window_points_made, device) {
    s_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    DPPointsController *vc = [DPPointsController new];
    s_window.rootViewController = vc;
    [s_window makeKeyAndVisible];
}

DP_CASE(fw_window_points, device) {
    if (!s_window) {
        DPSkip(c, "fw.window.points", "no window of this launch's");
        return;
    }
    DPAfter(c, 1.0, ^{
        UIWindow *w = s_window;
        UIView *v = w.rootViewController.view;
        UIView *button = [[UIView alloc] initWithFrame:CGRectMake(10, 20, 100, 40)];
        [v addSubview:button];
        const CGPoint at = CGPointMake(10, 20);
        NSString *said = DPJObject(
            @"screen", rect([UIScreen mainScreen].bounds), @"window's bounds", rect(w.bounds), @"window's frame",
            rect(w.frame), @"page's bounds", rect(v.bounds), @"page's frame", rect(v.frame),
            @"10,20 of the page to the window", point([v convertPoint:at toView:w]),
            @"...to nil", point([v convertPoint:at toView:nil]),
            @"10,20 of the window to the page", point([v convertPoint:at fromView:w]),
            @"...of nil", point([v convertPoint:at fromView:nil]),
            @"the window to the page", point([w convertPoint:at toView:v]),
            @"the window from the page", point([w convertPoint:at fromView:v]),
            @"a button to the window", rect([v convertRect:button.frame toView:w]),
            @"...to nil", rect([button convertRect:button.bounds toView:nil]),
            @"the window to nil", point([w convertPoint:at toWindow:nil]), nil);
        [button removeFromSuperview];
        DPReport(c, "fw.window.points", YES, nil, said);
        w.hidden = YES;
        s_window = nil;
    });
}

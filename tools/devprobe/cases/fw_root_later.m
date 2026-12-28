// What becomes of the views an app put straight into its window, once it gives
// the window a root controller later (device), as an app of 2010 did that was
// taught iOS 4's -setRootViewController: afterwards. The window has the screen's
// upright size and is shown, the status bar is put in LandscapeRight, and a
// second later the window is given a root that accepts both landscapes.
//   fw.root.later.scaled   a view of three quarters of the window, drawn 4/3
//                          as large, which fills it
//   fw.root.later.turned   the long side across, a quarter turn on it: fills it
//   fw.root.later.plain    the window's size, no transform
//   fw.root.later.window   the window itself
//   fw.root.soon.*         the same, the root given as the app has become
//                          active, the interface still on its way round
// Every view's mask has a flexible width and height. "before" is on the line
// before the send, "after" on the line after it, "later" a second on.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPLaterRoot : UIViewController
@end
@implementation DPLaterRoot
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return UIInterfaceOrientationIsLandscape(o);
}
@end

static UIWindow *laterWindow;
static UIView *laterViews[3];

static NSString *laterShape(UIView *v) {
    const CGRect b = v.bounds;
    const CGPoint p = v.center;
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%.0fx%.0f at %.0f,%.0f [%.2f %.2f %.2f %.2f]", b.size.width, b.size.height, p.x,
                                      p.y, t.a, t.b, t.c, t.d];
}

static BOOL laterSoon;
static NSMutableArray *laterRows;
static id laterWatch;

static UIView *laterView(int i) {
    return i < 3 ? laterViews[i] : laterWindow;
}

static void giveTheRoot(void) {
    laterRows = [NSMutableArray array];
    for (int i = 0; i < 4; ++i) [laterRows addObject:[NSMutableArray arrayWithObject:laterShape(laterView(i))]];
    laterWindow.rootViewController = [DPLaterRoot new];
    for (int i = 0; i < 4; ++i) [laterRows[i] addObject:laterShape(laterView(i))];
}

static void makeLater(BOOL soon) {
    if (laterWindow) return;
    laterSoon = soon;
    const CGRect screen = [UIScreen mainScreen].bounds;
    const CGFloat w = screen.size.width, h = screen.size.height;
    laterWindow = [[UIWindow alloc] initWithFrame:screen];
    const CGRect sizes[3] = {{{0, 0}, {w * 0.75, h * 0.75}}, {{0, 0}, {h, w}}, screen};
    const CGAffineTransform turns[3] = {CGAffineTransformMakeScale(4.0 / 3, 4.0 / 3),
                                        CGAffineTransformMakeRotation(M_PI_2), CGAffineTransformIdentity};
    for (int i = 0; i < 3; ++i) {
        UIView *v = laterViews[i] = [[UIView alloc] initWithFrame:sizes[i]];
        v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        v.transform = turns[i];
        v.center = CGPointMake(w / 2, h / 2);
        [laterWindow addSubview:v];
    }
    [laterWindow makeKeyAndVisible];
    [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationLandscapeRight animated:NO];
    if (soon)
        laterWatch = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                                       object:nil
                                                                        queue:nil
                                                                   usingBlock:^(NSNotification *n) {
                                                                       dispatch_async(dispatch_get_main_queue(), ^{
                                                                           if (!laterRows) giveTheRoot();
                                                                       });
                                                                   }];
}

DP_LAUNCH_CASE(fw_root_later_made, device) { makeLater(NO); }
DP_LAUNCH_CASE(fw_root_soon_made, device) { makeLater(YES); }

static void reportLater(DPCase *c, BOOL soon) {
    static const char *const names[2][4] = {
        {"fw.root.later.scaled", "fw.root.later.turned", "fw.root.later.plain", "fw.root.later.window"},
        {"fw.root.soon.scaled", "fw.root.soon.turned", "fw.root.soon.plain", "fw.root.soon.window"}};
    if (!laterWindow || laterSoon != soon) {
        for (int i = 0; i < 4; ++i) DPSkip(c, names[soon][i], @"asked for by name in a launch of its own");
        return;
    }
    DPAfter(c, 1, ^{
        if (!laterRows) giveTheRoot();
        DPAfter(c, 1, ^{
            for (int i = 0; i < 4; ++i)
                DPReport(c, names[soon][i], YES, nil,
                         DPJObject(@"before", DPJStr(laterRows[i][0]), @"after", DPJStr(laterRows[i][1]), @"later",
                                   DPJStr(laterShape(laterView(i))), @"statusBar",
                                   @([UIApplication sharedApplication].statusBarOrientation), nil));
        });
    });
}
DP_CASE(fw_root_later, device) { reportLater(c, NO); }
DP_CASE(fw_root_soon, device) { reportLater(c, YES); }

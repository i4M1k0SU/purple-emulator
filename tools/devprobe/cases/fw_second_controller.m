// What UIKit makes of a second controller's view in the window of an app that
// is in landscape already (device): the size -loadView gives it, and whether
// it is turned as it goes in beside the first controller's, which was.
//   fw.second.first       the first controller's view, which accepts landscape
//   fw.second.unasked     a second one with no opinion of its own
//   fw.second.refuses     ...that refuses every orientation
//   fw.second.accepts     ...that accepts the landscape the app is in
//   fw.second.view        a view of no controller's, of the screen's bounds
//   fw.second.pushed      a controller with no opinion, pushed by a navigation
//                         controller that was made the window's second
//   fw.second.then.alone  one that accepts, the first one's view taken out on
//                         the line after
//   fw.second.alone       ...and one put in with the first one's view gone
//   fw.second.alone.unasked  ...with no opinion of its own
//   fw.second.first.again the first controller's view, put back
// "loaded" is the view as -loadView made it, "added" the same on the line
// after -addSubview:, and "later" a second on. They say something of the era
// only in a bundle linked before iOS 6 whose Info.plist starts it in landscape.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPSecondUnasked : UIViewController
@property (nonatomic, copy) NSString *loaded;
@end
@interface DPSecondController : DPSecondUnasked
@property (nonatomic) unsigned accepts;
@end

static NSString *placeOf(UIView *v) {
    const CGRect b = v.bounds;
    const CGPoint p = v.center;
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%gx%g at %g,%g [%.0f %.0f %.0f %.0f]", b.size.width, b.size.height, p.x, p.y,
                                      t.a, t.b, t.c, t.d];
}

@implementation DPSecondUnasked
- (void)loadView {
    [super loadView];
    self.loaded = placeOf(self.view);
}
@end
@implementation DPSecondController
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return (self.accepts & (1u << o)) != 0;
}
@end

static UIWindow *secondWindow;
static DPSecondController *secondFirst;

DP_LAUNCH_CASE(fw_second_controller_made, device) {
    secondWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    secondFirst = [DPSecondController new];
    secondFirst.accepts = 1u << UIInterfaceOrientationLandscapeRight | 1u << UIInterfaceOrientationLandscapeLeft;
    [secondWindow addSubview:secondFirst.view];
    [secondWindow makeKeyAndVisible];
}

static void put(DPCase *c, const char *name, UIView *view, DPSecondUnasked *vc) {
    [secondWindow addSubview:view];
    NSString *added = placeOf(view);
    DPAfter(c, 1, ^{
        DPReport(c, name, YES, nil,
                 DPJObject(@"loaded", DPJStr(vc.loaded ?: @""), @"added", DPJStr(added), @"later", DPJStr(placeOf(view)),
                           @"own", DPJStr(vc && vc.view != view ? placeOf(vc.view) : @""), @"statusBar",
                           @([UIApplication sharedApplication].statusBarOrientation), nil));
        [view removeFromSuperview];
    });
}

DP_CASE(fw_second_controller, device) {
    if (!secondWindow) {
        DPSkip(c, "fw.second.first", "asked for alone, at the launch");
        return;
    }
    UIWindow *w = secondWindow;
    DPReport(c, "fw.second.first", YES, nil,
             DPJObject(@"loaded", DPJStr(secondFirst.loaded), @"later", DPJStr(placeOf(secondFirst.view)), @"window",
                       DPJStr(placeOf(w)), @"screen", DPJStr(NSStringFromCGSize([UIScreen mainScreen].bounds.size)),
                       @"applicationFrame", DPJStr(NSStringFromCGRect([UIScreen mainScreen].applicationFrame)), nil));
    DPSecondUnasked *unasked = [DPSecondUnasked new];
    put(c, "fw.second.unasked", unasked.view, unasked);
    DPAfter(c, 1.5, ^{
        DPSecondController *refuses = [DPSecondController new];
        put(c, "fw.second.refuses", refuses.view, refuses);
    });
    DPAfter(c, 3, ^{
        DPSecondController *accepts = [DPSecondController new];
        accepts.accepts = secondFirst.accepts;
        put(c, "fw.second.accepts", accepts.view, accepts);
    });
    DPAfter(c, 4.5, ^{
        put(c, "fw.second.view", [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds], nil);
    });
    DPAfter(c, 6, ^{
        DPSecondUnasked *pushed = [DPSecondUnasked new];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:pushed];
        put(c, "fw.second.pushed", nav.view, pushed);
    });
    // The first one's view gone from the window: after the other went in, and
    // before it.
    DPAfter(c, 7.5, ^{
        DPSecondController *before = [DPSecondController new];
        before.accepts = secondFirst.accepts;
        put(c, "fw.second.then.alone", before.view, before);
        [secondFirst.view removeFromSuperview];
    });
    DPAfter(c, 9, ^{
        DPSecondController *alone = [DPSecondController new];
        alone.accepts = secondFirst.accepts;
        put(c, "fw.second.alone", alone.view, alone);
    });
    DPAfter(c, 10.5, ^{
        DPSecondUnasked *none = [DPSecondUnasked new];
        put(c, "fw.second.alone.unasked", none.view, none);
    });
    DPAfter(c, 12, ^{ [secondWindow addSubview:secondFirst.view]; });
    DPAfter(c, 13, ^{
        DPReport(c, "fw.second.first.again", YES, nil, DPJObject(@"later", DPJStr(placeOf(secondFirst.view)), nil));
        secondWindow.hidden = YES;
    });
}

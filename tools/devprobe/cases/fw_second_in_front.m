// Which of two controllers' views UIKit turns, both put into the window as the
// app launches (device): the first accepts the landscapes, and its view is what
// GL is drawn in; the second has no opinion, or refuses, or accepts what the
// first does. How each view lies in the interface a second later: "level", or
// the quarters it is turned from that.
//   fw.second.front.last      the second one's view is left in front
//   fw.second.front.first     the first one's is brought to the front again, as
//                             a game does whose second controller's pages come
//                             later
//   fw.second.front.refuses   ...with a second controller that accepts portrait
//                             alone
//   fw.second.front.accepts   ...with one that accepts the landscapes too
//   fw.second.front.again     the first one's is put in once more instead, with
//                             -addSubview:, which brings it to the front as well
//   fw.second.front.anew      ...and is taken out before that, so that the second
//                             one's was in the window first
//   fw.second.front.below     the second one's goes in under the first one's
// UIKit turns an app's first window alone, so each is a launch of its own, asked
// for by name. They say something in a bundle linked before iOS 6 whose
// Info.plist names no orientation, or the landscapes.

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPFrontGLView : UIView
@end
@implementation DPFrontGLView
+ (Class)layerClass {
    return [CAEAGLLayer class];
}
@end

// No opinion of its own, as most of the time.
@interface DPFrontPlain : UIViewController
@end
@implementation DPFrontPlain
@end
@interface DPFrontController : UIViewController
@property (nonatomic) unsigned accepts;
@end
@implementation DPFrontController
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return (self.accepts & (1u << o)) != 0;
}
@end

static const char *frontName;
static UIWindow *frontWindow;
static UIViewController *frontFirst, *frontSecond;
static const unsigned kBoth = 1u << UIInterfaceOrientationLandscapeRight | 1u << UIInterfaceOrientationLandscapeLeft;

enum { kLast, kFront, kAgain, kAnew, kBelow };
static void make(const char *name, UIViewController *second, int how) {
    if (frontName) return;
    frontName = name;
    frontWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    DPFrontController *first = [DPFrontController new];
    first.accepts = kBoth;
    first.view = [[DPFrontGLView alloc] initWithFrame:frontWindow.bounds];
    frontFirst = first;
    frontSecond = second;
    [frontWindow addSubview:first.view];
    UIView *plain = [[UIView alloc] initWithFrame:[UIScreen mainScreen].applicationFrame];
    plain.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    second.view = plain;
    if (how == kBelow)
        [frontWindow insertSubview:plain belowSubview:first.view];
    else
        [frontWindow addSubview:plain];
    if (how == kAnew) [first.view removeFromSuperview];
    if (how == kAgain || how == kAnew) [frontWindow addSubview:first.view];
    [frontWindow makeKeyAndVisible];
    if (how == kFront) [frontWindow bringSubviewToFront:first.view];
}

static DPFrontController *accepting(unsigned accepts) {
    DPFrontController *vc = [DPFrontController new];
    vc.accepts = accepts;
    return vc;
}

DP_LAUNCH_CASE(fw_second_front_last_made, device) { make("fw.second.front.last", [DPFrontPlain new], kLast); }
DP_LAUNCH_CASE(fw_second_front_first_made, device) { make("fw.second.front.first", [DPFrontPlain new], kFront); }
DP_LAUNCH_CASE(fw_second_front_refuses_made, device) { make("fw.second.front.refuses", accepting(1u << UIInterfaceOrientationPortrait), kFront); }
DP_LAUNCH_CASE(fw_second_front_accepts_made, device) { make("fw.second.front.accepts", accepting(kBoth), kFront); }
DP_LAUNCH_CASE(fw_second_front_again_made, device) { make("fw.second.front.again", accepting(kBoth), kAgain); }
DP_LAUNCH_CASE(fw_second_front_anew_made, device) { make("fw.second.front.anew", accepting(kBoth), kAnew); }
DP_LAUNCH_CASE(fw_second_front_below_made, device) { make("fw.second.front.below", accepting(kBoth), kBelow); }

// The window's own long side is across where a window follows the interface;
// where it does not, the interface's left-to-right is down or up it.
static NSString *liesAs(UIView *v) {
    if (!v.window) return @"in no window";
    const CGPoint a = [v convertPoint:CGPointZero toView:frontWindow], b = [v convertPoint:CGPointMake(100, 0) toView:frontWindow];
    const CGRect w = frontWindow.bounds;
    CGPoint across = CGPointMake(1, 0);
    const UIInterfaceOrientation now = [UIApplication sharedApplication].statusBarOrientation;
    if (w.size.width < w.size.height && now == UIInterfaceOrientationLandscapeRight) across = CGPointMake(0, 1);
    if (w.size.width < w.size.height && now == UIInterfaceOrientationLandscapeLeft) across = CGPointMake(0, -1);
    const CGFloat dx = (b.x - a.x) / 100, dy = (b.y - a.y) / 100;
    const CGFloat along = dx * across.x + dy * across.y, aside = across.x * dy - across.y * dx;
    NSString *lies = along > 0.9 ? @"level" : along < -0.9 ? @"upside down" : aside > 0 ? @"a quarter to the right" : @"a quarter to the left";
    return [NSString stringWithFormat:@"%gx%g, %@", v.bounds.size.width, v.bounds.size.height, lies];
}

static void report(DPCase *c, const char *name) {
    if (!frontName || strcmp(frontName, name)) {
        DPSkip(c, name, "another of these made this launch's window");
        return;
    }
    DPAfter(c, 2, ^{
        const NSUInteger first = [frontWindow.subviews indexOfObject:frontFirst.view];
        const NSUInteger second = [frontWindow.subviews indexOfObject:frontSecond.view];
        NSString *front = first == NSNotFound || second == NSNotFound ? @"" : first > second ? @"the first" : @"the second";
        DPReport(c, name, YES, nil,
                 DPJObject(@"first", DPJStr(liesAs(frontFirst.view)), @"second", DPJStr(liesAs(frontSecond.view)), @"front",
                           DPJStr(front), @"interface", @([UIApplication sharedApplication].statusBarOrientation), nil));
        frontWindow.hidden = YES;
    });
}

DP_CASE(fw_second_front_last, device) { report(c, "fw.second.front.last"); }
DP_CASE(fw_second_front_first, device) { report(c, "fw.second.front.first"); }
DP_CASE(fw_second_front_refuses, device) { report(c, "fw.second.front.refuses"); }
DP_CASE(fw_second_front_accepts, device) { report(c, "fw.second.front.accepts"); }
DP_CASE(fw_second_front_again, device) { report(c, "fw.second.front.again"); }
DP_CASE(fw_second_front_anew, device) { report(c, "fw.second.front.anew"); }
DP_CASE(fw_second_front_below, device) { report(c, "fw.second.front.below"); }

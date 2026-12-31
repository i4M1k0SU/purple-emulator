// Where the pages of a navigation controller are whose view the app put into
// another's by hand, in a window it draws a landscape world in (device). A social
// library of 2009 shows its pages so: the view around them is turned a quarter,
// neither controller is a child of the other, and the bar is hidden. Each page is a
// scroll view with as much in it as it shows; what is said of it is its rectangle on
// the window, how far it is scrolled, and its first row's rectangle.
//   fw.inset.first    the page it was made with, put up in the launch
//   fw.inset.pushed   ...one pushed two seconds later, when a host that follows the
//                     status bar has turned
//   fw.inset.popped   ...and the first again
// Asked for alone: the window is made in the launch.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPInsetPage : UIViewController
@end
@implementation DPInsetPage
- (void)loadView {
    UIScrollView *v = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, 480, 320)];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    v.backgroundColor = [UIColor grayColor];
    v.contentSize = v.bounds.size;
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 480, 44)];
    row.backgroundColor = [UIColor redColor];
    [v addSubview:row];
    self.view = v;
}
@end

static UIWindow *insetWindow;
static UIViewController *insetAround;
static UINavigationController *insetStack;
static UIViewController *insetGone;

DP_LAUNCH_CASE(fw_inset_after_turn_made, device) {
    UIApplication *app = [UIApplication sharedApplication];
    [app setStatusBarHidden:YES withAnimation:UIStatusBarAnimationNone];
    insetWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    [insetWindow addSubview:[[UIView alloc] initWithFrame:insetWindow.bounds]];
    [insetWindow makeKeyAndVisible];
    [app setStatusBarOrientation:UIInterfaceOrientationLandscapeRight animated:NO];
    insetAround = [UIViewController new];
    insetAround.view.transform = CGAffineTransformMakeRotation((CGFloat)M_PI_2);
    insetAround.view.bounds = CGRectMake(0, 0, 480, 320);
    insetAround.view.center = CGPointMake(160, 240);
    [insetWindow addSubview:insetAround.view];
    insetStack = [[UINavigationController alloc] initWithRootViewController:[DPInsetPage new]];
    insetStack.navigationBarHidden = YES;
    insetStack.view.frame = insetAround.view.bounds;
    [insetAround.view addSubview:insetStack.view];
    // Asked for once more in its window, as the library asks.
    insetStack.view.backgroundColor = [UIColor blackColor];
}

static NSString *insetRect(UIView *v) {
    const CGRect r = [v convertRect:v.bounds toView:insetWindow];
    return [NSString stringWithFormat:@"%.0f,%.0f %.0fx%.0f", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

// Not by asking the navigation controller for its -view.
static void insetSay(DPCase *c, const char *name) {
    UIScrollView *page = (UIScrollView *)insetStack.topViewController.view;
    [insetWindow layoutIfNeeded];
    DPReport(c, name, YES, nil,
             DPJObject(@"page", DPJStr(insetRect(page)), @"scrolled", DPJStr(NSStringFromCGPoint(page.contentOffset)),
                       @"row", DPJStr(insetRect([page.subviews objectAtIndex:0])), nil));
}

DP_CASE(fw_inset_after_turn, device) {
    if (!insetWindow) {
        DPSkip(c, "fw.inset.first", "asked for alone, at the launch");
        return;
    }
    DPAfter(c, 2, ^{
        insetSay(c, "fw.inset.first");
        [insetStack pushViewController:[DPInsetPage new] animated:NO];
    });
    DPAfter(c, 4, ^{
        insetSay(c, "fw.inset.pushed");
        insetGone = [insetStack popViewControllerAnimated:NO];
    });
    DPAfter(c, 6, ^{
        insetSay(c, "fw.inset.popped");
        insetWindow.hidden = YES;
    });
}

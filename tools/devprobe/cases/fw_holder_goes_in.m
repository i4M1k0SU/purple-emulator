// A navigation or a tab bar controller of the system's own, whose page takes the landscapes
// alone, goes into the window with -addSubview: as the app launches (device).
//   fw.holder.in.nav, .tabs, .navboth, .navlater, .plainlater
//                 how the holder's view and the page's stand, what orientation the bar and both
//                 controllers answer, and what the page has heard: as the holder's view goes in,
//                 as the window is shown and two seconds later. navboth: a page that takes
//                 portrait as well. navlater: in a window that was shown before. plainlater: the
//                 page by itself in one
// To be asked of a build for an SDK before iOS 6 whose Info.plist names no orientation, one
// name a launch.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *s_heard, *s_said;
static BOOL s_both;
static UIWindow *s_window;
static UIViewController *s_holder, *s_page;

static NSString *standing(UIView *v) {
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%gx%g [%.0f %.0f %.0f %.0f]", v.bounds.size.width, v.bounds.size.height,
                                      t.a, t.b, t.c, t.d];
}

@interface DPHeldPageController : UIViewController
@end
@implementation DPHeldPageController
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    [s_heard addObject:[NSString stringWithFormat:@"asked %ld", (long)o]];
    return o == UIInterfaceOrientationLandscapeRight || o == UIInterfaceOrientationLandscapeLeft ||
           (s_both && o == UIInterfaceOrientationPortrait);
}
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [s_heard addObject:[NSString stringWithFormat:@"will %ld", (long)o]];
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [s_heard addObject:[NSString stringWithFormat:@"animate %ld", (long)o]];
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    [s_heard addObject:[NSString stringWithFormat:@"did %ld", (long)o]];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    // What a page builds itself by.
    [s_heard addObject:[NSString stringWithFormat:@"loaded <bar %ld, itself %ld %@, holder %@>",
                                                  (long)[UIApplication sharedApplication].statusBarOrientation,
                                                  (long)self.interfaceOrientation, standing(self.view),
                                                  s_holder ? standing(s_holder.view) : @"none"]];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [s_heard addObject:[NSString stringWithFormat:@"appears <itself %@>", standing(self.view)]];
}
@end


static void note(NSString *when) {
    NSString *page = s_page.isViewLoaded ? standing(s_page.view) : @"not loaded";
    NSString *heard = [s_heard componentsJoinedByString:@" "];
    [s_heard removeAllObjects];
    [s_said addObject:DPJObject(when, DPJStr([NSString stringWithFormat:@"bar %ld, holder %ld %@, page %ld %@, heard (%@)",
                                                       (long)[UIApplication sharedApplication].statusBarOrientation,
                                                       (long)s_holder.interfaceOrientation, standing(s_holder.view),
                                                       (long)s_page.interfaceOrientation, page, heard]), nil)];
}

static void begin(int holder, BOOL both, BOOL first) {
    s_heard = [NSMutableArray new];
    s_said = [NSMutableArray new];
    s_both = both;
    s_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    if (first) s_window.hidden = NO;
    s_page = [DPHeldPageController new];
    if (holder == 2) {
        s_holder = s_page;
    } else if (holder == 1) {
        UITabBarController *t = [UITabBarController new];
        t.viewControllers = @[ s_page ];
        s_holder = t;
    } else {
        s_holder = [[UINavigationController alloc] initWithRootViewController:s_page];
    }
    [s_window addSubview:s_holder.view];
    note(@"in");
    [s_window makeKeyAndVisible];
    note(@"shown");
}

DP_LAUNCH_CASE(fw_holder_in_nav_made, device) { begin(0, NO, NO); }
DP_LAUNCH_CASE(fw_holder_in_tabs_made, device) { begin(1, NO, NO); }
DP_LAUNCH_CASE(fw_holder_in_both_made, device) { begin(0, YES, NO); }
DP_LAUNCH_CASE(fw_holder_in_later_made, device) { begin(0, NO, YES); }
DP_LAUNCH_CASE(fw_holder_in_plain_made, device) { begin(2, NO, YES); }

static void end(DPCase *c, const char *name) {
    if (!s_window) {
        DPSkip(c, name, "no window of this launch's");
        return;
    }
    DPAfter(c, 2.0, ^{
        note(@"later");
        DPReport(c, name, YES, nil, DPJArray(s_said));
        s_window.hidden = YES;
        s_window = nil;
    });
}

DP_CASE(fw_holder_in_nav, device) { end(c, "fw.holder.in.nav"); }
DP_CASE(fw_holder_in_tabs, device) { end(c, "fw.holder.in.tabs"); }
DP_CASE(fw_holder_in_both, device) { end(c, "fw.holder.in.navboth"); }
DP_CASE(fw_holder_in_later, device) { end(c, "fw.holder.in.navlater"); }
DP_CASE(fw_holder_in_plain, device) { end(c, "fw.holder.in.plainlater"); }

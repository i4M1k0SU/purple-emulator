// A page presented full screen over a controller whose view UIKit turned for a landscape, in
// an app that sets the bar itself, and taken away again (device).
//   fw.back.nav, .nav.still, .plain
//                 how the presenter's view stands, and what orientation the bar and the
//                 presenter answer: before, with the page up, on the line after the
//                 dismissal, and a second later. nav: a navigation controller of the
//                 system's own presents, plain: a page by itself. still: neither the coming
//                 nor the going is animated
// To be asked of a build for an SDK before iOS 6 whose Info.plist names no orientation, one
// name a launch.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *s_said;
static UIWindow *s_window;
static UIViewController *s_under, *s_shows, *s_over;

@interface DPAcrossController : UIViewController
@end
@implementation DPAcrossController
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return UIInterfaceOrientationIsLandscape(o);
}
@end

static NSString *standing(UIView *v) {
    const CGAffineTransform t = v.transform;
    const CGRect f = v.frame;
    return [NSString stringWithFormat:@"%gx%g [%.0f %.0f %.0f %.0f] at %.0f,%.0f %@", v.bounds.size.width,
                                      v.bounds.size.height, t.a, t.b, t.c, t.d, f.origin.x, f.origin.y,
                                      v.window ? @"in" : @"out"];
}

static void note(NSString *when) {
    [s_said addObject:DPJObject(when, DPJStr([NSString stringWithFormat:@"bar %ld, presenter %ld %@, page %@",
                                                       (long)[UIApplication sharedApplication].statusBarOrientation,
                                                       (long)s_under.interfaceOrientation, standing(s_under.view),
                                                       s_over ? standing(s_over.view) : @"none"]), nil)];
}

static void begin(BOOL nav) {
    s_said = [NSMutableArray new];
    s_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    s_shows = [DPAcrossController new];
    s_under = nav ? [[UINavigationController alloc] initWithRootViewController:s_shows] : s_shows;
    [s_window addSubview:s_under.view];
    // As a game does whose library shows a page of its own at the start.
    const UIInterfaceOrientation was = [UIApplication sharedApplication].statusBarOrientation;
    [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationLandscapeRight animated:NO];
    [s_window makeKeyAndVisible];
    [[UIApplication sharedApplication] setStatusBarOrientation:was animated:NO];
}

DP_LAUNCH_CASE(fw_back_to_nav_made, device) { begin(YES); }
DP_LAUNCH_CASE(fw_back_to_plain_made, device) { begin(NO); }
DP_LAUNCH_CASE(fw_back_to_still_made, device) { begin(YES); }

static void end(DPCase *c, const char *name, BOOL animated) {
    if (!s_window) {
        DPSkip(c, name, "no window of this launch's");
        return;
    }
    DPAfter(c, 2.0, ^{
        note(@"before");
        s_over = [DPAcrossController new];
        s_over.modalPresentationStyle = UIModalPresentationFullScreen;
        [s_shows presentViewController:s_over animated:animated completion:nil];
        DPAfter(c, 1.5, ^{
            note(@"up");
            [s_shows dismissViewControllerAnimated:animated completion:nil];
            note(@"taken away");
            DPAfter(c, 1.5, ^{
                note(@"later");
                DPReport(c, name, YES, nil, DPJArray(s_said));
                s_window.hidden = YES;
                s_window = nil;
            });
        });
    });
}

DP_CASE(fw_back_to_nav, device) { end(c, "fw.back.nav", YES); }
DP_CASE(fw_back_to_plain, device) { end(c, "fw.back.plain", YES); }
DP_CASE(fw_back_to_still, device) { end(c, "fw.back.nav.still", NO); }

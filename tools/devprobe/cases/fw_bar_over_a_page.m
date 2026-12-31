// A landscape game puts a page made for the upright window into it and sets the status bar
// upright, and later takes the page out and says nothing more (device). Its controller takes
// the landscapes alone.
//   fw.bar.page   where the window, the controller's view, the page and the bar stand, and what
//                 the controller has heard: at first, as the bar is set, two seconds
//                 later, and two and four after the page has gone
// To be asked of a build for an SDK before iOS 6, once with an Info.plist that names no
// orientation and once with one that names the landscapes.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *s_heard;

@interface DPBarPageController : UIViewController
@end
@implementation DPBarPageController
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == UIInterfaceOrientationLandscapeRight || o == UIInterfaceOrientationLandscapeLeft;
}
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [s_heard addObject:[NSString stringWithFormat:@"will %ld", (long)o]];
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    [s_heard addObject:[NSString stringWithFormat:@"did %ld", (long)o]];
}
@end

static UIWindow *s_window;
static UIView *s_page;

static NSString *standing(UIView *v) {
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%gx%g [%.0f %.0f %.0f %.0f]", v.bounds.size.width, v.bounds.size.height, t.a, t.b,
                                      t.c, t.d];
}

static NSString *stands(void) {
    NSString *heard = [s_heard componentsJoinedByString:@" "];
    [s_heard removeAllObjects];
    return [NSString stringWithFormat:@"bar %ld, screen %gx%g, window %@, view %@, page %@, controller %ld, heard (%@)",
                                      (long)[UIApplication sharedApplication].statusBarOrientation,
                                      [UIScreen mainScreen].bounds.size.width, [UIScreen mainScreen].bounds.size.height,
                                      standing(s_window), standing(s_window.rootViewController.view),
                                      s_page.window ? standing(s_page) : @"none",
                                      (long)s_window.rootViewController.interfaceOrientation, heard];
}

DP_LAUNCH_CASE(fw_bar_over_a_page_made, device) {
    s_heard = [NSMutableArray new];
    s_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    DPBarPageController *vc = [DPBarPageController new];
    vc.view.backgroundColor = [UIColor redColor];
    UILabel *top = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 200, 40)];
    top.text = @"the game's top left";
    [vc.view addSubview:top];
    s_window.rootViewController = vc;
    [s_window makeKeyAndVisible];
}

DP_CASE(fw_bar_over_a_page, device) {
    if (!s_window) {
        DPSkip(c, "fw.bar.page", "no window of this launch's");
        return;
    }
    DPAfter(c, 1.5, ^{
        NSString *first = stands();
        s_page = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        s_page.backgroundColor = [UIColor yellowColor];
        UILabel *top = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 200, 40)];
        top.text = @"the page's top left";
        [s_page addSubview:top];
        [s_window addSubview:s_page];
        [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationPortrait animated:NO];
        NSString *set = stands();
        DPAfter(c, 2.0, ^{
            NSString *later = stands();
            [s_page removeFromSuperview];
            DPAfter(c, 2.0, ^{
                NSString *gone = stands();
                DPAfter(c, 2.0, ^{
                    DPReport(c, "fw.bar.page", YES, nil,
                             DPJObject(@"at first", DPJStr(first), @"as the bar is set", DPJStr(set), @"later",
                                       DPJStr(later), @"the page gone", DPJStr(gone), @"and later", DPJStr(stands()),
                                       nil));
                    s_window.hidden = YES;
                    s_window = nil;
                });
            });
        });
    });
}

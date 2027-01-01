// A controller that comes to take other orientations than it took at the launch, as a game
// does that is played across and, by two people at one table, upright (device).
//   fw.mind.upright, .all, .pushed
//                 what is asked of it and how it, its view and the status bar stand: once it
//                 takes the others, with a page put up over it and taken away on the next
//                 line, neither of them animated, and a second later. upright: it takes
//                 portrait alone from then on, all: portrait beside the landscapes, and the
//                 page takes the same; pushed: as upright, with the page left up a second
//   fw.mind.back, .page, .page.same
//                 the same where the two differ: it has come to take portrait alone and the page
//                 takes portrait beside the landscapes; the page takes portrait alone and it the
//                 landscapes as before, with the page taken away at once and a second later
//   fw.mind.down  as back, and what it has come to take is upside down alone: the order in
//                 which the orientations are tried
//   fw.mind.held, .held.back, .plain
//                 it takes portrait beside the landscapes and the page portrait alone, left up a
//                 second, with the device reported across all the while (held) and with the two
//                 answers the other way about, the app upright and the device too (held.back);
//                 plain: as held, and the page is UIViewController's own
//   fw.mind.turned, .turned.no
//                 the same with no page, and the device turned upright (and across again):
//                 it has come to take portrait beside the landscapes, or has not
// To be asked of a build for an SDK before iOS 6 whose Info.plist names a landscape alone, one
// name a launch.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *s_said, *s_asked;
static UIWindow *s_window;
static UIViewController *s_under, *s_over;
static unsigned s_page_takes;
static unsigned s_takes = 1u << UIInterfaceOrientationLandscapeRight | 1u << UIInterfaceOrientationLandscapeLeft;

@interface DPMindController : UIViewController
@end
@implementation DPMindController
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    const BOOL yes = ((self == s_under ? s_takes : s_page_takes) >> o & 1u) != 0;
    [s_asked addObject:[NSString stringWithFormat:@"%@%ld%@", self == s_under ? @"" : @"page ", (long)o, yes ? @"+" : @"-"]];
    return yes;
}
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [s_asked addObject:[NSString stringWithFormat:@"%@will %ld", self == s_under ? @"" : @"page ", (long)o]];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [s_asked addObject:self == s_under ? @"appears" : @"page appears"];
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    [s_asked addObject:[NSString stringWithFormat:@"%@did from %ld", self == s_under ? @"" : @"page ", (long)o]];
}
@end

static void note(NSString *when) {
    UIView *const v = s_under.view;
    const CGAffineTransform t = v.transform;
    const CGRect f = v.frame;
    NSString *const asked = [s_asked componentsJoinedByString:@" "];
    [s_asked removeAllObjects];
    [s_said addObject:DPJObject(when, DPJStr([NSString stringWithFormat:@"%@| bar %ld, it %ld, %gx%g [%.0f %.0f %.0f %.0f] at %.0f,%.0f",
                                                       asked, (long)[UIApplication sharedApplication].statusBarOrientation,
                                                       (long)s_under.interfaceOrientation, v.bounds.size.width,
                                                       v.bounds.size.height, t.a, t.b, t.c, t.d, f.origin.x, f.origin.y]), nil)];
}

static void begin(void) {
    s_said = [NSMutableArray new];
    s_asked = [NSMutableArray new];
    s_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    s_under = [DPMindController new];
    [s_window addSubview:s_under.view];
    [s_window makeKeyAndVisible];
}

DP_LAUNCH_CASE(fw_mind_upright_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_all_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_pushed_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_return_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_down_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_held_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_back_held_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_plain_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_page_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_over_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_turned_made, device) { begin(); }
DP_LAUNCH_CASE(fw_mind_same_made, device) { begin(); }

static void said(DPCase *c, const char *name) {
    DPReport(c, name, YES, nil, DPJArray(s_said));
    s_window.hidden = YES;
    s_window = nil;
}

static void withAPage(DPCase *c, const char *name, unsigned takes, unsigned page_takes, NSTimeInterval up) {
    if (!s_window) {
        DPSkip(c, name, "no window of this launch's");
        return;
    }
    DPAfter(c, 2.0, ^{
        note(@"before");
        s_takes = takes;
        s_page_takes = page_takes;
        s_over = [DPMindController new];
        [s_under presentModalViewController:s_over animated:NO];
        note(@"up");
        void (^away)(void) = ^{
            [s_under dismissModalViewControllerAnimated:NO];
            note(@"taken away");
            DPAfter(c, 1.5, ^{
                note(@"later");
                said(c, name);
            });
        };
        if (up > 0) {
            DPAfter(c, up, ^{
                note(@"still up");
                away();
            });
        } else {
            away();
        }
    });
}

static void turnTheDevice(int to) {
    [[UIDevice currentDevice] setValue:@(to) forKey:@"orientation"];
}

static void withATurn(DPCase *c, const char *name, unsigned takes) {
    if (!s_window) {
        DPSkip(c, name, "no window of this launch's");
        return;
    }
    DPAfter(c, 2.0, ^{
        turnTheDevice(UIDeviceOrientationLandscapeLeft);
        DPAfter(c, 1.0, ^{
            note(@"before");
            s_takes = takes;
            turnTheDevice(UIDeviceOrientationPortrait);
            DPAfter(c, 1.5, ^{
                note(@"upright");
                turnTheDevice(UIDeviceOrientationLandscapeLeft);
                DPAfter(c, 1.5, ^{
                    note(@"across");
                    said(c, name);
                });
            });
        });
    });
}

// The device says `held` for a second before, and the page is of `page`'s class.
static void withADevice(DPCase *c, const char *name, int held, unsigned page_takes, Class page) {
    if (!s_window) {
        DPSkip(c, name, "no window of this launch's");
        return;
    }
    s_takes = 1u << 1 | 1u << 3 | 1u << 4;
    s_page_takes = page_takes;
    DPAfter(c, 2.0, ^{
        turnTheDevice(held);
        DPAfter(c, 1.0, ^{
            note(@"before");
            s_over = [page new];
            [s_under presentModalViewController:s_over animated:NO];
            note(@"up");
            DPAfter(c, 1.0, ^{
                note(@"still up");
                [s_under dismissModalViewControllerAnimated:NO];
                note(@"taken away");
                DPAfter(c, 1.5, ^{
                    note(@"later");
                    said(c, name);
                });
            });
        });
    });
}

enum { kUpright = 1u << UIInterfaceOrientationPortrait, kDown = 1u << UIInterfaceOrientationPortraitUpsideDown,
       kAcross = 1u << UIInterfaceOrientationLandscapeRight | 1u << UIInterfaceOrientationLandscapeLeft };

DP_CASE(fw_mind_upright, device) { withAPage(c, "fw.mind.upright", kUpright, kUpright, 0); }
DP_CASE(fw_mind_all, device) { withAPage(c, "fw.mind.all", kUpright | kAcross, kUpright | kAcross, 0); }
DP_CASE(fw_mind_pushed, device) { withAPage(c, "fw.mind.pushed", kUpright, kUpright, 1.0); }
DP_CASE(fw_mind_return, device) { withAPage(c, "fw.mind.back", kUpright, kUpright | kAcross, 0); }
DP_CASE(fw_mind_down, device) { withAPage(c, "fw.mind.down", kDown, kUpright | kAcross, 0); }
DP_CASE(fw_mind_page, device) { withAPage(c, "fw.mind.page", kAcross, kUpright, 0); }
DP_CASE(fw_mind_over, device) { withAPage(c, "fw.mind.page.same", kAcross, kUpright, 1.0); }
DP_CASE(fw_mind_turned, device) { withATurn(c, "fw.mind.turned", kUpright | kAcross); }
DP_CASE(fw_mind_same, device) { withATurn(c, "fw.mind.turned.no", kAcross); }
DP_CASE(fw_mind_held, device) { withADevice(c, "fw.mind.held", UIDeviceOrientationLandscapeLeft, kUpright, [DPMindController class]); }
DP_CASE(fw_mind_back_held, device) { withADevice(c, "fw.mind.held.back", UIDeviceOrientationPortrait, kAcross, [DPMindController class]); }
DP_CASE(fw_mind_plain, device) { withADevice(c, "fw.mind.plain", UIDeviceOrientationLandscapeLeft, 0, [UIViewController class]); }

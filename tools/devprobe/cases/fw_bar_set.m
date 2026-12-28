// What -[UIApplication setStatusBarOrientation:] does, by what the root
// controller of the window answers -supportedInterfaceOrientations with
// (device). A game that draws its own world sets the bar as it puts a screen of
// the system's up and as it takes it down.
//
// Each launch makes one window: the launch case of the name the launch asked
// for, and in a run of every case the first.
//   fw.barset.portrait    a root that names portrait alone
//   fw.barset.landscapes  the two landscapes
//   fw.barset.most        everything but upside down
//   fw.barset.nothing     0
//   fw.barset.unsaid      a root with no such method
// Each says the bar's orientation, the window's root view and the screen as
// they are, then after each of the sets 3, 1, 4 and 1: at once, and half a
// second later. What they say depends on the SDK the bundle is linked with
// (build.py --sdk) and on the orientation its Info.plist starts it in.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPBarController : UIViewController
@end
@implementation DPBarController
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return YES;
}
@end

static NSUInteger s_names;
@interface DPBarNamingController : DPBarController
@end
@implementation DPBarNamingController
- (NSUInteger)supportedInterfaceOrientations {
    return s_names;
}
@end

static UIWindow *s_window;
static const char *s_name;

static void make(const char *name, Class controller, NSUInteger names) {
    if (s_name) return;
    s_name = name;
    s_names = names;
    s_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    s_window.rootViewController = [controller new];
    [s_window makeKeyAndVisible];
}

static NSString *stands(void) {
    UIView *v = s_window.rootViewController.view;
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%ld %gx%g [%.0f %.0f %.0f %.0f]",
                                      (long)[UIApplication sharedApplication].statusBarOrientation, v.bounds.size.width,
                                      v.bounds.size.height, t.a, t.b, t.c, t.d];
}

static void setNext(DPCase *c, NSMutableArray *said, NSUInteger at) {
    static const UIInterfaceOrientation kSets[] = {UIInterfaceOrientationLandscapeRight, UIInterfaceOrientationPortrait,
                                                   UIInterfaceOrientationLandscapeLeft, UIInterfaceOrientationPortrait};
    if (at == sizeof(kSets) / sizeof(kSets[0])) {
        DPReport(c, s_name, YES, nil, DPJStr([said componentsJoinedByString:@"; "]));
        s_window.hidden = YES;
        s_window = nil;
        return;
    }
    [[UIApplication sharedApplication] setStatusBarOrientation:kSets[at] animated:NO];
    NSString *now = stands();
    DPAfter(c, 0.5, ^{
        [said addObject:[NSString stringWithFormat:@"set %ld: %@, later %@", (long)kSets[at], now, stands()]];
        setNext(c, said, at + 1);
    });
}

static void report(DPCase *c, const char *name) {
    if (!s_name || strcmp(s_name, name)) {
        DPSkip(c, name, "another of these made this launch's window");
        return;
    }
    setNext(c, [NSMutableArray arrayWithObject:[@"at first " stringByAppendingString:stands()]], 0);
}

DP_LAUNCH_CASE(fw_bar_set_portrait_made, device) { make("fw.barset.portrait", [DPBarNamingController class], 1u << 1); }
DP_LAUNCH_CASE(fw_bar_set_landscapes_made, device) {
    make("fw.barset.landscapes", [DPBarNamingController class], 1u << 3 | 1u << 4);
}
DP_LAUNCH_CASE(fw_bar_set_most_made, device) {
    make("fw.barset.most", [DPBarNamingController class], 1u << 1 | 1u << 3 | 1u << 4);
}
DP_LAUNCH_CASE(fw_bar_set_nothing_made, device) { make("fw.barset.nothing", [DPBarNamingController class], 0); }
DP_LAUNCH_CASE(fw_bar_set_unsaid_made, device) { make("fw.barset.unsaid", [DPBarController class], 0); }
DP_CASE(fw_bar_set_portrait, device) { report(c, "fw.barset.portrait"); }
DP_CASE(fw_bar_set_landscapes, device) { report(c, "fw.barset.landscapes"); }
DP_CASE(fw_bar_set_most, device) { report(c, "fw.barset.most"); }
DP_CASE(fw_bar_set_nothing, device) { report(c, "fw.barset.nothing"); }
DP_CASE(fw_bar_set_unsaid, device) { report(c, "fw.barset.unsaid"); }

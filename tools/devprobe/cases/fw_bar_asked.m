// What -[UIViewController interfaceOrientation] answers once the app has set the
// status bar by itself, and what the bar is said to be (device). A game that
// puts a page of its own up sets the bar upright for it, and as it takes the
// page down sets the bar to what its controller answers.
//
// Each launch makes one window: the launch case of the name the launch asked
// for, and in a run of every case the first.
//   fw.barasked.landscape  a controller that accepts the two landscapes and
//                          whose view goes into the window during the launch
//   fw.barasked.first      the same, once the app has set the bar to 3
//   fw.barasked.upright    a controller that accepts portrait alone
//   fw.barasked.every      one that accepts all four
//   fw.barasked.root       as landscape, made the window's root instead
//   fw.barasked.outside    one whose view never goes into a window
//   fw.barasked.refuses    controllers made for the question, their views never
//                          made, that accept some orientations and refuse the
//                          bar's: "<bar>: <accepts>=<answer> ..." for the bar at
//                          1, 3, 4 and 2, <accepts> the orientations' numbers
//   fw.barasked.others, fw.barasked.others.upright
//                          the first and the third again, with others put in
//                          once the app is up: "<bar>:" and then the first
//                          controller's answer and those of one beside it that
//                          accepts all four, one beside it that accepts portrait
//                          alone, one whose view is inside the first's, one of
//                          UIViewController itself beside it, one of it that is
//                          nowhere, one in a second window, made with the bar at
//                          3, and one whose view was taken out again
//   fw.barasked.plain, fw.barasked.nav, fw.barasked.nav.every
//                          the first controller is UIViewController itself, or a
//                          navigation controller whose page accepts the two
//                          landscapes or all four: "<bar>:" and then its answer,
//                          its page's, that of a navigation controller that is
//                          nowhere with such a page, and that one's page's
// The first six say "<bar> <controller>, <another's>" at the end of the launch, half a
// second later, and after each of the sets 3, 1, 4 and 1: at once, and half a
// second later. The other is a controller made for that one question, that
// accepts all four, before its view is made. What they say depends on the SDK
// the bundle is linked with (build.py --sdk) and the orientations its Info.plist
// names.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static const unsigned kBothLandscapes = 1u << UIInterfaceOrientationLandscapeRight | 1u << UIInterfaceOrientationLandscapeLeft;

@interface DPAskedController : UIViewController {
@public
    unsigned accepts;
}
@end
@implementation DPAskedController
- (void)loadView {
    self.view = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return (accepts & (1u << o)) != 0;
}
- (NSUInteger)supportedInterfaceOrientations {
    return accepts;
}
@end

static UIWindow *s_window;
static DPAskedController *s_controller;
static const char *s_name;
static NSMutableArray *s_said;

static NSString *answers(void) {
    DPAskedController *another = [DPAskedController new];
    another->accepts = 0x1e;
    return [NSString stringWithFormat:@"%ld %ld, %ld", (long)[UIApplication sharedApplication].statusBarOrientation,
                                      (long)s_controller.interfaceOrientation, (long)another.interfaceOrientation];
}

static void make(const char *name, unsigned accepts, BOOL barFirst, int how) {
    if (s_name) return;
    s_name = name;
    s_said = [NSMutableArray array];
    s_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    if (barFirst) [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationLandscapeRight animated:NO];
    s_controller = [DPAskedController new];
    s_controller->accepts = accepts;
    UIView *v = s_controller.view;
    if (how == 1)
        s_window.rootViewController = s_controller;
    else if (how == 0)
        [s_window addSubview:v];
    [s_window makeKeyAndVisible];
    [s_said addObject:[@"launch: " stringByAppendingString:answers()]];
}

static NSString *answersOfThoseThatRefuse(void) {
    static const char *const kAccepts[] = {"34", "4", "3", "2", "1", "0", "14", "13", "24", "23", "12", "234", "134"};
    NSMutableString *said =
        [NSMutableString stringWithFormat:@"%ld:", (long)[UIApplication sharedApplication].statusBarOrientation];
    for (size_t i = 0; i < sizeof(kAccepts) / sizeof(kAccepts[0]); ++i) {
        DPAskedController *one = [DPAskedController new];
        for (const char *p = kAccepts[i]; *p; ++p) one->accepts |= 1u << (*p - '0');
        [said appendFormat:@" %s=%ld", kAccepts[i], (long)one.interfaceOrientation];
    }
    return said;
}

static void askNext(DPCase *c, NSUInteger at) {
    static const UIInterfaceOrientation kSets[] = {UIInterfaceOrientationLandscapeRight, UIInterfaceOrientationPortrait,
                                                   UIInterfaceOrientationLandscapeLeft, UIInterfaceOrientationPortrait};
    if (at == sizeof(kSets) / sizeof(kSets[0])) {
        DPReport(c, s_name, YES, nil, DPJStr([s_said componentsJoinedByString:@"; "]));
        s_window.hidden = YES;
        s_window = nil;
        return;
    }
    [[UIApplication sharedApplication] setStatusBarOrientation:kSets[at] animated:NO];
    NSString *now = answers();
    DPAfter(c, 0.5, ^{
        [s_said addObject:[NSString stringWithFormat:@"set %ld: %@, later %@", (long)kSets[at], now, answers()]];
        askNext(c, at + 1);
    });
}

static UIWindow *s_second;
static NSArray *s_others;

static UIViewController *one(Class cls, unsigned accepts, UIView *into) {
    UIViewController *vc = [cls new];
    if ([vc isKindOfClass:[DPAskedController class]]) ((DPAskedController *)vc)->accepts = accepts;
    vc.view.frame = CGRectMake(0, 0, 100, 60);
    [into addSubview:vc.view];
    return vc;
}

static NSString *othersAnswer(void) {
    NSMutableString *said =
        [NSMutableString stringWithFormat:@"%ld:", (long)[UIApplication sharedApplication].statusBarOrientation];
    for (UIViewController *vc in s_others) [said appendFormat:@" %ld", (long)vc.interfaceOrientation];
    return said;
}

static void reportOthers(DPCase *c, const char *name) {
    if (!s_name || strcmp(s_name, name)) {
        DPSkip(c, name, "another of these made this launch's window");
        return;
    }
    [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationLandscapeRight animated:NO];
    s_second = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 100, 100)];
    UIViewController *out = one([DPAskedController class], 0x1e, s_window);
    s_others = [NSArray arrayWithObjects:s_controller, one([DPAskedController class], 0x1e, s_window),
                                         one([DPAskedController class], 1u << UIInterfaceOrientationPortrait, s_window),
                                         one([DPAskedController class], 0x1e, s_controller.view),
                                         one([UIViewController class], 0, s_window), [UIViewController new],
                                         one([DPAskedController class], 0x1e, s_second), out, nil];
    s_second.hidden = NO;
    [out.view removeFromSuperview];
    static const UIInterfaceOrientation kSets[] = {UIInterfaceOrientationLandscapeRight, UIInterfaceOrientationPortrait,
                                                   UIInterfaceOrientationLandscapeLeft};
    for (size_t i = 0; i < sizeof(kSets) / sizeof(kSets[0]); ++i) {
        [[UIApplication sharedApplication] setStatusBarOrientation:kSets[i] animated:NO];
        [s_said addObject:othersAnswer()];
    }
    DPReport(c, name, YES, nil, DPJStr([s_said componentsJoinedByString:@"; "]));
    s_second.hidden = YES;
    s_window.hidden = YES;
}

static void report(DPCase *c, const char *name) {
    if (!s_name || strcmp(s_name, name)) {
        DPSkip(c, name, "another of these made this launch's window");
        return;
    }
    [s_said addObject:[@"up: " stringByAppendingString:answers()]];
    askNext(c, 0);
}

DP_LAUNCH_CASE(fw_barasked_landscape_made, device) { make("fw.barasked.landscape", kBothLandscapes, NO, 0); }
DP_LAUNCH_CASE(fw_barasked_first_made, device) { make("fw.barasked.first", kBothLandscapes, YES, 0); }
DP_LAUNCH_CASE(fw_barasked_upright_made, device) { make("fw.barasked.upright", 1u << UIInterfaceOrientationPortrait, NO, 0); }
DP_LAUNCH_CASE(fw_barasked_every_made, device) { make("fw.barasked.every", 0x1e, NO, 0); }
DP_LAUNCH_CASE(fw_barasked_root_made, device) { make("fw.barasked.root", kBothLandscapes, NO, 1); }
DP_LAUNCH_CASE(fw_barasked_outside_made, device) { make("fw.barasked.outside", kBothLandscapes, NO, 2); }
static UIViewController *s_first;

static UINavigationController *navigation(unsigned accepts) {
    DPAskedController *page = [DPAskedController new];
    page->accepts = accepts;
    return [[UINavigationController alloc] initWithRootViewController:page];
}

static NSString *firstAnswers(unsigned accepts) {
    NSMutableString *said =
        [NSMutableString stringWithFormat:@"%ld: %ld", (long)[UIApplication sharedApplication].statusBarOrientation,
                                          (long)s_first.interfaceOrientation];
    if (accepts) {
        UINavigationController *const nowhere = navigation(accepts);
        [said appendFormat:@" %ld, %ld %ld", (long)((UINavigationController *)s_first).topViewController.interfaceOrientation,
                           (long)nowhere.interfaceOrientation, (long)nowhere.topViewController.interfaceOrientation];
    }
    return said;
}

static void makeFirst(const char *name, unsigned accepts) {
    if (s_name) return;
    s_name = name;
    s_said = [NSMutableArray array];
    s_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    s_first = accepts ? navigation(accepts) : [UIViewController new];
    [s_window addSubview:s_first.view];
    [s_window makeKeyAndVisible];
    [s_said addObject:[@"launch: " stringByAppendingString:firstAnswers(accepts)]];
}

static void reportFirst(DPCase *c, const char *name, unsigned accepts) {
    if (!s_name || strcmp(s_name, name)) {
        DPSkip(c, name, "another of these made this launch's window");
        return;
    }
    [s_said addObject:[@"up: " stringByAppendingString:firstAnswers(accepts)]];
    static const UIInterfaceOrientation kSets[] = {UIInterfaceOrientationLandscapeRight, UIInterfaceOrientationPortrait,
                                                   UIInterfaceOrientationLandscapeLeft};
    for (size_t i = 0; i < sizeof(kSets) / sizeof(kSets[0]); ++i) {
        [[UIApplication sharedApplication] setStatusBarOrientation:kSets[i] animated:NO];
        [s_said addObject:firstAnswers(accepts)];
    }
    DPReport(c, name, YES, nil, DPJStr([s_said componentsJoinedByString:@"; "]));
    s_window.hidden = YES;
}

DP_LAUNCH_CASE(fw_barasked_plain_made, device) { makeFirst("fw.barasked.plain", 0); }
DP_LAUNCH_CASE(fw_barasked_nav_made, device) { makeFirst("fw.barasked.nav", kBothLandscapes); }
DP_LAUNCH_CASE(fw_barasked_nav_every_made, device) { makeFirst("fw.barasked.nav.every", 0x1e); }
DP_CASE(fw_barasked_plain, device) { reportFirst(c, "fw.barasked.plain", 0); }
DP_CASE(fw_barasked_nav, device) { reportFirst(c, "fw.barasked.nav", kBothLandscapes); }
DP_CASE(fw_barasked_nav_every, device) { reportFirst(c, "fw.barasked.nav.every", 0x1e); }
DP_LAUNCH_CASE(fw_barasked_others_made, device) { make("fw.barasked.others", kBothLandscapes, NO, 0); }
DP_LAUNCH_CASE(fw_barasked_others_upright_made, device) {
    make("fw.barasked.others.upright", 1u << UIInterfaceOrientationPortrait, NO, 0);
}
DP_CASE(fw_barasked_others, device) { reportOthers(c, "fw.barasked.others"); }
DP_CASE(fw_barasked_others_upright, device) { reportOthers(c, "fw.barasked.others.upright"); }
DP_CASE(fw_barasked_landscape, device) { report(c, "fw.barasked.landscape"); }
DP_CASE(fw_barasked_first, device) { report(c, "fw.barasked.first"); }
DP_CASE(fw_barasked_upright, device) { report(c, "fw.barasked.upright"); }
DP_CASE(fw_barasked_every, device) { report(c, "fw.barasked.every"); }
DP_CASE(fw_barasked_root, device) { report(c, "fw.barasked.root"); }
DP_CASE(fw_barasked_outside, device) { report(c, "fw.barasked.outside"); }
DP_CASE(fw_barasked_refuses, device) {
    static const UIInterfaceOrientation kSets[] = {UIInterfaceOrientationPortrait, UIInterfaceOrientationLandscapeRight,
                                                   UIInterfaceOrientationLandscapeLeft,
                                                   UIInterfaceOrientationPortraitUpsideDown};
    NSMutableArray *said = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(kSets) / sizeof(kSets[0]); ++i) {
        [[UIApplication sharedApplication] setStatusBarOrientation:kSets[i] animated:NO];
        [said addObject:answersOfThoseThatRefuse()];
    }
    [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationPortrait animated:NO];
    DPReport(c, "fw.barasked.refuses", YES, nil, DPJStr([said componentsJoinedByString:@"; "]));
}

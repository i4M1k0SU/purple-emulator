// What else in a window is laid out as the view of a landscape controller goes
// into it and is turned. A game has its GL view in its nib's window, puts its
// first controller's view in beside it, and loads its pictures before its launch
// returns; the scale of each is a division by the size that view learns in its
// -layoutSubviews.
//
// Inside the launch, a way a launch: run it seven times. What was laid out as the
// view went in ("in") and what the controller heard, in order. "beside"
// is a view of the window's, "inner" one within that, "under" one in the
// controller's view, "elsewhere" one of another shown window.
// Lines fw.view_given.<what>.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *s_said;

@interface DPGivenView : UIView
@property (copy) NSString *called;
@end
@implementation DPGivenView
- (void)layoutSubviews {
    [super layoutSubviews];
    [s_said addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f", self.called, self.bounds.size.width, self.bounds.size.height]];
}
@end

static void put(NSString *called, CGRect frame, UIView *into) {
    DPGivenView *v = [[DPGivenView alloc] initWithFrame:frame];
    v.called = called;
    [into addSubview:v];
}

// Drawn with GL, which is what the launcher turns inside the send.
@interface DPGivenDrawn : DPGivenView
@end
@implementation DPGivenDrawn
+ (Class)layerClass {
    return NSClassFromString(@"CAEAGLLayer");
}
@end

@interface DPGivenHolder : UIViewController
@end
@implementation DPGivenHolder
- (void)loadView {
    DPGivenDrawn *its = [[DPGivenDrawn alloc] initWithFrame:[UIScreen mainScreen].bounds];
    its.called = @"its";
    self.view = its;
    put(@"under", CGRectMake(0, 0, 50, 50), its);
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return UIInterfaceOrientationIsLandscape(o);
}
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [s_said addObject:[NSString stringWithFormat:@"will %d", (int)o]];
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [s_said addObject:[NSString stringWithFormat:@"animate %d", (int)o]];
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    [s_said addObject:[NSString stringWithFormat:@"did %d", (int)o]];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [s_said addObject:@"appears"];
}
@end

@interface DPGivenUpright : UIViewController
@end
@implementation DPGivenUpright
@end

typedef struct {
    BOOL shown;      // the window is on the screen before the view goes in
    BOOL upright;    // the controller takes portrait alone
    BOOL after;      // the view beside goes in after the controller's
    BOOL as_root;    // the controller is made the window's root
    BOOL laid;       // the view beside has been laid out before
} Way;

static NSString *go(Way w) {
    const CGRect all = [UIScreen mainScreen].bounds;
    UIWindow *other = [[UIWindow alloc] initWithFrame:all], *window = [[UIWindow alloc] initWithFrame:all];
    s_said = [NSMutableArray array];
    put(@"elsewhere", all, other);
    other.hidden = NO;
    if (!w.after) {
        put(@"beside", all, window);
        put(@"inner", CGRectMake(0, 0, 50, 50), window.subviews.lastObject);
    }
    if (w.shown) window.hidden = NO;
    if (w.laid) [window layoutIfNeeded];
    [s_said removeAllObjects];
    UIViewController *one = w.upright ? [DPGivenUpright new] : [DPGivenHolder new];
    if (w.as_root) window.rootViewController = one;
    else [window addSubview:one.view];
    NSString *in_ = [s_said componentsJoinedByString:@", "];
    [s_said removeAllObjects];
    if (w.after) {
        put(@"beside", all, window);
        put(@"inner", CGRectMake(0, 0, 50, 50), window.subviews.lastObject);
    }
    if (!w.shown) window.hidden = NO;
    NSString *then = [s_said componentsJoinedByString:@", "];
    NSString *out = [NSString stringWithFormat:@"in: %@ | then: %@ | bar %d, its %@", in_, then,
                                               (int)[UIApplication sharedApplication].statusBarOrientation,
                                               NSStringFromCGRect(one.view.bounds)];
    window.hidden = YES;
    other.hidden = YES;
    return out;
}

static const struct {
    const char *called;
    Way way;
} s_ways[] = {
    {"beside", {.shown = YES}},
    {"beside, laid before", {.shown = YES, .laid = YES}},
    {"beside, not shown", {.shown = NO}},
    {"an upright controller", {.shown = YES, .upright = YES}},
    {"beside goes in after", {.shown = YES, .after = YES}},
    {"as the root", {.shown = YES, .as_root = YES}},
    {"as the root, not shown", {.as_root = YES}},
};

// UIKit turns as the first view of a launch goes in and not again, so a launch
// has one way, and the case, once it has said it, leaves the next for the next.
static NSString *const kNext = @"fw_view_given_way";
static NSString *s_was;
DP_LAUNCH_CASE(fw_view_given_armed, behaviour) {
    const NSUInteger n = [[NSUserDefaults standardUserDefaults] integerForKey:kNext] % (sizeof s_ways / sizeof *s_ways);
    s_was = [NSString stringWithFormat:@"%s: %@", s_ways[n].called, go(s_ways[n].way)];
}

DP_CASE(fw_view_given, behaviour) {
    NSUserDefaults *kept = [NSUserDefaults standardUserDefaults];
    [kept setInteger:([kept integerForKey:kNext] + 1) % (sizeof s_ways / sizeof *s_ways) forKey:kNext];
    [kept synchronize];
    DPReport(c, "fw.view_given.launch", YES, nil, s_was ? DPJStr(s_was) : @"null");
}

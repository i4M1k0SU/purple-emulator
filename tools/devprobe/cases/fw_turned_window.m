// Where UIKit turns the view of a controller an app from before iOS 6 puts into
// its window (device), and whether a GL view inside it, or a window already
// shown, makes a difference. Such an app reads the view's bounds on the next
// lines, or in the first orientation it is told of, and sizes its GL surface
// by them.
//
// UIKit turns an app's first window alone, so a launch makes one: the launch
// case of the name the launch asked for, and in a run of every case the first.
//   fw.turned.plain        the view goes in with -addSubview:, then the window
//                          is made key and visible
//   fw.turned.gl           the same, with a GL view in the controller's
//   fw.turned.shown.plain  the window is made key and visible first
//   fw.turned.shown.gl     the same, with a GL view in the controller's
//   fw.turned.root.gl      the controller is made the window's root instead
//   fw.turned.refused.gl   as fw.turned.gl, of a controller that accepts nothing
//   fw.turned.only3.gl     ...and of one that accepts one landscape of the two,
//   fw.turned.only4.gl     by its number
//   fw.turned.with1.gl     ...and of one that accepts portrait and landscape 3
//   fw.turned.every.gl     ...and of one that accepts all four
//   fw.turned.number.gl    a root that answers iOS 6's question by the number of
//   fw.turned.number.no.gl the landscape, 3, where a mask is asked: portrait
//                          alone. And one that will not turn as well.
//   fw.turned.own.*        a view the app has laid out itself before it goes into
//                          the window already shown: twice the landscape screen,
//                          with a quarter turn on it (cw, ccw) or none (large),
//                          the screen's own upright size with one (upright), a
//                          fifth of the landscape screen (small), half of it
//                          drawn twice as large (scaled), and the landscape
//                          screen's own size, level (across); first.cw is cw in a
//                          window shown afterwards, and root is ccw given to the
//                          window as its root controller's
//   fw.turned.own.beside   across, into a window that has a view of no controller
//   fw.turned.own.late     across, half a second after an empty window was shown
//   fw.turned.own.after    both: half a second later, beside the view of no controller
//   fw.turned.own.upafter  after, of a view of the window's own upright size
//   fw.turned.given.*      a controller that is handed its view with -setView:,
//                          gl, or shown.gl
//   fw.turned.raw.*        ...and that was never initialised, only allocated:
//                          gl, shown.gl, root.gl, and nav as the first page
//                          of a navigation controller (given.nav: initialised)
// They say something only in a bundle linked before iOS 6 -- the two .number ones
// in one linked with 6.0 or later -- whose Info.plist
// starts it in landscape: build.py --sdk 4.3, and the two landscapes in the
// bundle's UISupportedInterfaceOrientations.

#import <OpenGLES/EAGLDrawable.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPTurnedGLView : UIView
@end
@implementation DPTurnedGLView
+ (Class)layerClass {
    return [CAEAGLLayer class];
}
@end

@interface DPTurnedController : UIViewController
@property (nonatomic) BOOL gl;
@property (nonatomic) unsigned accepts;
@property (nonatomic, strong) NSMutableArray *told;
@end
@implementation DPTurnedController
- (void)loadView {
    UIView *v = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    if (self.gl) [v addSubview:[[DPTurnedGLView alloc] initWithFrame:[UIScreen mainScreen].bounds]];
    self.view = v;
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    [self.told addObject:[NSString stringWithFormat:@"asked %ld", (long)o]];
    return (self.accepts & (1u << o)) != 0;
}
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [self.told addObject:[NSString stringWithFormat:@"will %ld", (long)o]];
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    [self.told addObject:[NSString stringWithFormat:@"did %ld", (long)o]];
}
@end

// Of an app that answers the question of iOS 6 with a number.
@interface DPNumberedController : DPTurnedController
@end
@implementation DPNumberedController
- (NSUInteger)supportedInterfaceOrientations {
    [self.told addObject:@"mask"];
    return UIInterfaceOrientationLandscapeRight;
}
@end
@interface DPNumberedStillController : DPNumberedController
@end
@implementation DPNumberedStillController
- (BOOL)shouldAutorotate {
    [self.told addObject:@"rotates"];
    return NO;
}
@end

// Whose view is of a size and under a turn of the app's own.
static CGFloat s_ownTurn;
static CGFloat s_ownSize;   // of the landscape screen, or 0 for the upright one's own
static CGFloat s_ownScale = 1;
@interface DPOwnShapeController : DPTurnedController
@end
@implementation DPOwnShapeController
- (void)loadView {
    const CGSize s = [UIScreen mainScreen].bounds.size;
    const CGFloat w = MIN(s.width, s.height), h = MAX(s.width, s.height);
    UIView *v = [[DPTurnedGLView alloc] initWithFrame:s_ownSize ? CGRectMake(0, 0, h * s_ownSize, w * s_ownSize) : CGRectMake(0, 0, w, h)];
    v.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
    v.transform = CGAffineTransformScale(CGAffineTransformMakeRotation(s_ownTurn), s_ownScale, s_ownScale);
    const CGRect f = v.frame;
    v.center = CGPointMake(f.size.width / 2, f.size.height / 2);
    self.view = v;
}
@end

static Class s_controller;  // what make() makes, or nil for the first
static BOOL s_given;        // its view is handed to it
static BOOL s_raw;          // ...and it is never initialised
static BOOL s_inBar;        // a navigation controller's view goes in, with it as its page

static const unsigned kLandscapes = 1u << UIInterfaceOrientationLandscapeRight | 1u << UIInterfaceOrientationLandscapeLeft;
static NSMutableDictionary *turnedRow;
static NSArray *turnedWindow;
static const char *turnedName;

static NSString *shapeOf(UIView *v) {
    const CGRect b = v.bounds;
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%gx%g [%.0f %.0f %.0f %.0f] at %.0f,%.0f", b.size.width, b.size.height, t.a, t.b, t.c,
                                      t.d, v.center.x, v.center.y];
}

static NSString *toldTo(DPTurnedController *vc) {
    return [vc.told componentsJoinedByString:@", "];
}

static void fill(UIWindow *w, BOOL gl, BOOL shownFirst, BOOL asRoot, unsigned accepts) {
    const Class kind = s_controller ?: [DPTurnedController class];
    DPTurnedController *vc = s_raw ? [kind alloc] : [kind new];
    vc.gl = gl;
    vc.accepts = accepts;
    vc.told = [NSMutableArray array];
    if (shownFirst) [w makeKeyAndVisible];
    if (s_given) vc.view = [[DPTurnedGLView alloc] initWithFrame:w.bounds];
    UIView *v = vc.view;
    UINavigationController *const bar = s_inBar ? [[UINavigationController alloc] initWithRootViewController:vc] : nil;
    if (bar) v = bar.view;
    turnedRow = [NSMutableDictionary dictionary];
    turnedRow[@"made"] = shapeOf(v);
    if (asRoot)
        w.rootViewController = vc;
    else
        [w addSubview:v];
    turnedRow[@"added"] = shapeOf(v);
    turnedRow[@"toldAdded"] = toldTo(vc);
    turnedRow[@"inside"] = gl && !s_given ? shapeOf(v.subviews[0]) : @"";
    turnedRow[@"root"] = w.rootViewController ? @"yes" : @"no";
    [w makeKeyAndVisible];
    turnedRow[@"visible"] = shapeOf(v);
    turnedWindow = @[ w, vc, bar ?: (id)vc ];
}

static void make(const char *name, BOOL gl, BOOL shownFirst, BOOL asRoot, unsigned accepts) {
    if (turnedName) return;
    turnedName = name;
    fill([[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds], gl, shownFirst, asRoot, accepts);
}

static void report(DPCase *c, const char *name) {
    if (!turnedName || strcmp(turnedName, name)) {
        DPSkip(c, name, "another of these made this launch's window");
        return;
    }
    UIWindow *w = turnedWindow[0];
    DPTurnedController *vc = turnedWindow[1];
    DPReport(c, name, YES, nil,
             DPJObject(@"made", DPJStr(turnedRow[@"made"]), @"added", DPJStr(turnedRow[@"added"]), @"toldAdded",
                       DPJStr(turnedRow[@"toldAdded"]), @"inside", DPJStr(turnedRow[@"inside"]), @"root",
                       DPJStr(turnedRow[@"root"]), @"visible", DPJStr(turnedRow[@"visible"]), @"window", DPJStr(shapeOf(w)), @"screen",
                       DPJStr(NSStringFromCGSize([UIScreen mainScreen].bounds.size)),
                       @"later", DPJStr(shapeOf([turnedWindow[2] view])), @"told", DPJStr(toldTo(vc)), @"statusBar",
                       @([UIApplication sharedApplication].statusBarOrientation), @"its", @(vc.interfaceOrientation), nil));
    w.hidden = YES;
    turnedWindow = nil;
}

DP_LAUNCH_CASE(fw_turned_plain_made, device) { make("fw.turned.plain", NO, NO, NO, kLandscapes); }
DP_LAUNCH_CASE(fw_turned_gl_made, device) { make("fw.turned.gl", YES, NO, NO, kLandscapes); }
DP_LAUNCH_CASE(fw_turned_shown_plain_made, device) { make("fw.turned.shown.plain", NO, YES, NO, kLandscapes); }
DP_LAUNCH_CASE(fw_turned_shown_gl_made, device) { make("fw.turned.shown.gl", YES, YES, NO, kLandscapes); }
DP_LAUNCH_CASE(fw_turned_root_gl_made, device) { make("fw.turned.root.gl", YES, NO, YES, kLandscapes); }
DP_LAUNCH_CASE(fw_turned_refused_gl_made, device) { make("fw.turned.refused.gl", YES, NO, NO, 0); }
DP_LAUNCH_CASE(fw_turned_only3_gl_made, device) { make("fw.turned.only3.gl", YES, NO, NO, 1u << 3); }
DP_LAUNCH_CASE(fw_turned_only4_gl_made, device) { make("fw.turned.only4.gl", YES, NO, NO, 1u << 4); }
DP_LAUNCH_CASE(fw_turned_with1_gl_made, device) { make("fw.turned.with1.gl", YES, NO, NO, 1u << 1 | 1u << 3); }
DP_LAUNCH_CASE(fw_turned_every_gl_made, device) { make("fw.turned.every.gl", YES, NO, NO, 0x1e); }
DP_LAUNCH_CASE(fw_turned_number_gl_made, device) {
    s_controller = [DPNumberedController class];
    make("fw.turned.number.gl", YES, NO, YES, kLandscapes);
}
DP_LAUNCH_CASE(fw_turned_number_no_gl_made, device) {
    s_controller = [DPNumberedStillController class];
    make("fw.turned.number.no.gl", YES, NO, YES, kLandscapes);
}
static BOOL s_ownRoot;
static void makeOwn(const char *name, CGFloat size, CGFloat turn, BOOL shownFirst) {
    if (turnedName) return;
    s_controller = [DPOwnShapeController class];
    s_ownSize = size;
    s_ownTurn = turn;
    make(name, NO, shownFirst, s_ownRoot, kLandscapes);
}
DP_LAUNCH_CASE(fw_turned_own_cw_made, device) { makeOwn("fw.turned.own.cw", 2, M_PI_2, YES); }
DP_LAUNCH_CASE(fw_turned_own_ccw_made, device) { makeOwn("fw.turned.own.ccw", 2, -M_PI_2, YES); }
DP_LAUNCH_CASE(fw_turned_own_large_made, device) { makeOwn("fw.turned.own.large", 2, 0, YES); }
DP_LAUNCH_CASE(fw_turned_own_upright_made, device) { makeOwn("fw.turned.own.upright", 0, M_PI_2, YES); }
DP_LAUNCH_CASE(fw_turned_own_first_cw_made, device) { makeOwn("fw.turned.own.first.cw", 2, M_PI_2, NO); }
DP_LAUNCH_CASE(fw_turned_own_small_made, device) { makeOwn("fw.turned.own.small", 0.2, 0, YES); }
DP_LAUNCH_CASE(fw_turned_own_across_made, device) { makeOwn("fw.turned.own.across", 1, 0, YES); }
static UIWindow *s_since;
static void since(const char *name, BOOL beside) {
    if (turnedName) return;
    turnedName = name;
    s_since = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    if (beside) [s_since addSubview:[[UIView alloc] initWithFrame:s_since.bounds]];
    [s_since makeKeyAndVisible];
}
DP_LAUNCH_CASE(fw_turned_own_late_made, device) { since("fw.turned.own.late", NO); }
DP_LAUNCH_CASE(fw_turned_own_after_made, device) { since("fw.turned.own.after", YES); }
DP_LAUNCH_CASE(fw_turned_own_upafter_made, device) { since("fw.turned.own.upafter", YES); }
DP_LAUNCH_CASE(fw_turned_own_beside_made, device) {
    if (turnedName) return;
    since("fw.turned.own.beside", YES);
    s_controller = [DPOwnShapeController class];
    s_ownSize = 1;
    fill(s_since, NO, YES, NO, kLandscapes);
}
DP_LAUNCH_CASE(fw_turned_own_scaled_made, device) {
    s_ownScale = 2;
    makeOwn("fw.turned.own.scaled", 0.5, 0, YES);
}
DP_LAUNCH_CASE(fw_turned_own_root_made, device) {
    s_ownRoot = YES;
    makeOwn("fw.turned.own.root", 2, -M_PI_2, YES);
}
static void makeGiven(const char *name, BOOL raw, BOOL shownFirst, BOOL asRoot) {
    if (turnedName) return;
    s_given = YES;
    s_raw = raw;
    make(name, YES, shownFirst, asRoot, kLandscapes);
}
DP_LAUNCH_CASE(fw_turned_given_gl_made, device) { makeGiven("fw.turned.given.gl", NO, NO, NO); }
DP_LAUNCH_CASE(fw_turned_given_shown_gl_made, device) { makeGiven("fw.turned.given.shown.gl", NO, YES, NO); }
DP_LAUNCH_CASE(fw_turned_raw_gl_made, device) { makeGiven("fw.turned.raw.gl", YES, NO, NO); }
DP_LAUNCH_CASE(fw_turned_raw_shown_gl_made, device) { makeGiven("fw.turned.raw.shown.gl", YES, YES, NO); }
DP_LAUNCH_CASE(fw_turned_raw_root_gl_made, device) { makeGiven("fw.turned.raw.root.gl", YES, NO, YES); }
DP_LAUNCH_CASE(fw_turned_given_nav_made, device) {
    s_inBar = !turnedName;
    makeGiven("fw.turned.given.nav", NO, NO, NO);
}
DP_LAUNCH_CASE(fw_turned_raw_nav_made, device) {
    s_inBar = !turnedName;
    makeGiven("fw.turned.raw.nav", YES, NO, NO);
}
DP_CASE(fw_turned_given_nav, device) { report(c, "fw.turned.given.nav"); }
DP_CASE(fw_turned_raw_nav, device) { report(c, "fw.turned.raw.nav"); }
DP_CASE(fw_turned_given_gl, device) { report(c, "fw.turned.given.gl"); }
DP_CASE(fw_turned_given_shown_gl, device) { report(c, "fw.turned.given.shown.gl"); }
DP_CASE(fw_turned_raw_gl, device) { report(c, "fw.turned.raw.gl"); }
DP_CASE(fw_turned_raw_shown_gl, device) { report(c, "fw.turned.raw.shown.gl"); }
DP_CASE(fw_turned_raw_root_gl, device) { report(c, "fw.turned.raw.root.gl"); }
DP_CASE(fw_turned_plain, device) { report(c, "fw.turned.plain"); }
DP_CASE(fw_turned_gl, device) { report(c, "fw.turned.gl"); }
DP_CASE(fw_turned_shown_plain, device) { report(c, "fw.turned.shown.plain"); }
DP_CASE(fw_turned_shown_gl, device) { report(c, "fw.turned.shown.gl"); }
DP_CASE(fw_turned_root_gl, device) { report(c, "fw.turned.root.gl"); }
DP_CASE(fw_turned_refused_gl, device) { report(c, "fw.turned.refused.gl"); }
DP_CASE(fw_turned_only3_gl, device) { report(c, "fw.turned.only3.gl"); }
DP_CASE(fw_turned_only4_gl, device) { report(c, "fw.turned.only4.gl"); }
DP_CASE(fw_turned_with1_gl, device) { report(c, "fw.turned.with1.gl"); }
DP_CASE(fw_turned_every_gl, device) { report(c, "fw.turned.every.gl"); }
DP_CASE(fw_turned_number_gl, device) { report(c, "fw.turned.number.gl"); }
DP_CASE(fw_turned_number_no_gl, device) { report(c, "fw.turned.number.no.gl"); }
DP_CASE(fw_turned_own_cw, device) { report(c, "fw.turned.own.cw"); }
DP_CASE(fw_turned_own_ccw, device) { report(c, "fw.turned.own.ccw"); }
DP_CASE(fw_turned_own_large, device) { report(c, "fw.turned.own.large"); }
DP_CASE(fw_turned_own_upright, device) { report(c, "fw.turned.own.upright"); }
DP_CASE(fw_turned_own_small, device) { report(c, "fw.turned.own.small"); }
DP_CASE(fw_turned_own_across, device) { report(c, "fw.turned.own.across"); }
static void later(DPCase *c, const char *name, CGFloat size) {
    if (!turnedName || strcmp(turnedName, name)) {
        DPSkip(c, name, "another of these made this launch's window");
        return;
    }
    DPAfter(c, 0.5, ^{
        s_controller = [DPOwnShapeController class];
        s_ownSize = size;
        fill(s_since, NO, YES, NO, kLandscapes);
        DPAfter(c, 1.0, ^{ report(c, name); });
    });
}
DP_CASE(fw_turned_own_beside, device) { report(c, "fw.turned.own.beside"); }
DP_CASE(fw_turned_own_late, device) { later(c, "fw.turned.own.late", 1); }
DP_CASE(fw_turned_own_after, device) { later(c, "fw.turned.own.after", 1); }
DP_CASE(fw_turned_own_upafter, device) { later(c, "fw.turned.own.upafter", 0); }
DP_CASE(fw_turned_own_scaled, device) { report(c, "fw.turned.own.scaled"); }
DP_CASE(fw_turned_own_root, device) { report(c, "fw.turned.own.root"); }
DP_CASE(fw_turned_own_first_cw, device) { report(c, "fw.turned.own.first.cw"); }

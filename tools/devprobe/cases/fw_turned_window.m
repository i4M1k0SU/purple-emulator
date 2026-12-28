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
// They say something only in a bundle linked before iOS 6 -- the last two in one
// linked with 6.0 or later -- whose Info.plist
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

static Class s_controller;  // what make() makes, or nil for the first

static const unsigned kLandscapes = 1u << UIInterfaceOrientationLandscapeRight | 1u << UIInterfaceOrientationLandscapeLeft;
static NSMutableDictionary *turnedRow;
static NSArray *turnedWindow;
static const char *turnedName;

static NSString *shapeOf(UIView *v) {
    const CGRect b = v.bounds;
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%gx%g [%.0f %.0f %.0f %.0f]", b.size.width, b.size.height, t.a, t.b, t.c, t.d];
}

static NSString *toldTo(DPTurnedController *vc) {
    return [vc.told componentsJoinedByString:@", "];
}

static void make(const char *name, BOOL gl, BOOL shownFirst, BOOL asRoot, unsigned accepts) {
    if (turnedName) return;
    turnedName = name;
    UIWindow *w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    DPTurnedController *vc = [s_controller ?: [DPTurnedController class] new];
    vc.gl = gl;
    vc.accepts = accepts;
    vc.told = [NSMutableArray array];
    if (shownFirst) [w makeKeyAndVisible];
    UIView *v = vc.view;
    turnedRow = [NSMutableDictionary dictionary];
    turnedRow[@"made"] = shapeOf(v);
    if (asRoot)
        w.rootViewController = vc;
    else
        [w addSubview:v];
    turnedRow[@"added"] = shapeOf(v);
    turnedRow[@"toldAdded"] = toldTo(vc);
    turnedRow[@"inside"] = gl ? shapeOf(v.subviews[0]) : @"";
    turnedRow[@"root"] = w.rootViewController ? @"yes" : @"no";
    [w makeKeyAndVisible];
    turnedRow[@"visible"] = shapeOf(v);
    turnedWindow = @[ w, vc ];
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
                       @"later", DPJStr(shapeOf(vc.view)), @"told", DPJStr(toldTo(vc)), @"statusBar",
                       @([UIApplication sharedApplication].statusBarOrientation), nil));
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

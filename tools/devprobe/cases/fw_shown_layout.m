// When a landscape app's first view is laid out: whether -layoutSubviews of the
// controller's view has come as the window is shown, or only after the launch
// (device). An app of before iOS 6 makes its surface as its view is made, and
// again from -layoutSubviews, and measures itself on the lines between.
//
// The marks are in the order the app went through them, each layout with the
// size and the turn it found.
//   fw.shown.layout.added    the view goes in with -addSubview:, the window is
//                            shown, its own -layoutSubviews sent, and the
//                            controller made its root
//   fw.shown.layout.root     the controller is the window's root before it is shown
//   fw.shown.layout.shown    ...and is made so once the window is on the screen
//   fw.shown.layout.nothing  the window is shown first and the view added to it
// UIKit turns an app's first window alone: a launch makes one of them. Before
// iOS 6 and in an app whose Info.plist names a landscape: build.py --sdk 4.3.

#import <OpenGLES/EAGLDrawable.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *s_marks;
static const char *s_name;
static NSArray *s_kept;

@interface DPLaidView : UIView
@end
@implementation DPLaidView
+ (Class)layerClass {
    return [CAEAGLLayer class];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    const CGSize b = self.bounds.size;
    const CGAffineTransform t = self.transform;
    [s_marks addObject:[NSString stringWithFormat:@"laid %.0fx%.0f [%.0f %.0f %.0f %.0f]", b.width, b.height, t.a, t.b, t.c, t.d]];
}
@end

@interface DPLaidController : UIViewController
@end
@implementation DPLaidController
- (void)loadView {
    self.view = [[DPLaidView alloc] initWithFrame:[UIScreen mainScreen].bounds];
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == UIInterfaceOrientationLandscapeRight;
}
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [s_marks addObject:[NSString stringWithFormat:@"will %ld", (long)o]];
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [s_marks addObject:[NSString stringWithFormat:@"animate %ld", (long)o]];
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    [s_marks addObject:[NSString stringWithFormat:@"did %ld", (long)o]];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [s_marks addObject:@"appears"];
}
@end

static void mark(NSString *what, UIView *v) {
    const CGSize b = v.bounds.size;
    [s_marks addObject:[NSString stringWithFormat:@"- %@ %.0fx%.0f", what, b.width, b.height]];
}

static void go(const char *name, int kind) {
    if (s_name) return;
    s_name = name;
    s_marks = [NSMutableArray array];
    UIWindow *w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    DPLaidController *vc = [DPLaidController new];
    UIView *v = vc.view;
    s_kept = @[ w, vc ];
    mark(@"made", v);
    if (kind >= 2) {
        [w makeKeyAndVisible];
        mark(@"shown", v);
    }
    if (kind == 1 || kind == 2)
        w.rootViewController = vc;
    else
        [w addSubview:v];
    mark(@"in", v);
    if (kind < 2) {
        [w makeKeyAndVisible];
        mark(@"shown", v);
    }
    [w layoutSubviews];
    mark(@"window's own", v);
    if (kind == 0) {
        w.rootViewController = vc;
        mark(@"root", v);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        mark(@"turn after", v);
    });
}

static void say(DPCase *c, const char *name) {
    if (!s_name || strcmp(s_name, name)) {
        DPSkip(c, name, "another of these made this launch's window");
        return;
    }
    DPAfter(c, 1.0, ^{
        UIWindow *w = s_kept[0];
        const CGSize b = w.bounds.size;
        DPReport(c, name, YES, nil,
                 DPJObject(@"marks", DPJStr([s_marks componentsJoinedByString:@"; "]), @"window",
                           DPJStr([NSString stringWithFormat:@"%.0fx%.0f", b.width, b.height]), nil));
        w.hidden = YES;
        s_kept = nil;
    });
}

DP_LAUNCH_CASE(fw_shown_layout_added_made, device) { go("fw.shown.layout.added", 0); }
DP_LAUNCH_CASE(fw_shown_layout_root_made, device) { go("fw.shown.layout.root", 1); }
DP_LAUNCH_CASE(fw_shown_layout_shown_made, device) { go("fw.shown.layout.shown", 2); }
DP_LAUNCH_CASE(fw_shown_layout_nothing_made, device) { go("fw.shown.layout.nothing", 3); }
DP_CASE(fw_shown_layout_added, device) { say(c, "fw.shown.layout.added"); }
DP_CASE(fw_shown_layout_root, device) { say(c, "fw.shown.layout.root"); }
DP_CASE(fw_shown_layout_shown, device) { say(c, "fw.shown.layout.shown"); }
DP_CASE(fw_shown_layout_nothing, device) { say(c, "fw.shown.layout.nothing"); }

// Which orientations a controller that takes the landscapes alone is asked about, in the order it is,
// and what is turned: a game that draws its own world may turn it by the last one it was asked about
// (device).
//   fw.asked.<way>.launch        once the launch is over: the controller's view, another view of the
//                                window, the window, the bar, and what the controller was asked and told
//   fw.asked.<way>.right, .left, .again, .upright
//                                the same after the device is turned on one side, straight over to the
//                                other, back, and upright; .over, to the other side from there
// The ways: "own", the view put into the window by the controller's own -loadView, before it is the
// controller's, and then again as the controller's, in a window already shown; "early", the same before
// the window is shown; "given", a view that is in the window made the controller's with -setView:, and
// not put in again; "moved", a view further down in the window made the controller's, and then put
// straight into the window; "passed", the view put in as another such controller's, whose words begin
// with "first", and then made this one's; "back", as "own", and then taken out and put in once more; "shown", put in once in
// a window already shown; "plain", put in before the window is shown; "nib", the window, the view in it
// and the controller whose view it is out of a nib (FWAskedWindow); "gl", as "shown", the other view one
// drawn with GL that fills the window; "any", as "gl", the controller one that takes every way up;
// "said", as "plain", the controller one that takes LandscapeLeft alone, and the app says the bar is upright
// before it puts the view in; "late", the same, said once the window is shown; "silent", never said.
// Each is a launch of its own, asked for by name, in a bundle linked before iOS 6.

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPAskedLast : UIViewController
@property (nonatomic) BOOL own;
@property (nonatomic) BOOL any;
@property (nonatomic) BOOL left;
@property (nonatomic) BOOL first;
@end

@interface DPAskedGL : UIView
@end

@implementation DPAskedGL
+ (Class)layerClass { return [CAEAGLLayer class]; }
@end

static UIWindow *askedWindow;
static UIView *askedOther;
static DPAskedLast *askedOne, *askedFirst;
static NSMutableArray *askedSaid;

@implementation DPAskedLast
- (void)say:(NSString *)what { [askedSaid addObject:self.first ? [@"first " stringByAppendingString:what] : what]; }
- (void)loadView {
    UIView *const v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    if (self.own) [askedWindow addSubview:v];
    self.view = v;
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    [self say:[NSString stringWithFormat:@"%d?", (int)o]];
    if (self.left) return o == UIInterfaceOrientationLandscapeLeft;
    return self.any || UIInterfaceOrientationIsLandscape(o);
}
- (void)viewWillAppear:(BOOL)a { [super viewWillAppear:a]; [self say:@"will appear"]; }
- (void)viewDidAppear:(BOOL)a { [super viewDidAppear:a]; [self say:@"appeared"]; }
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [self say:[NSString stringWithFormat:@"will turn to %d", (int)o]];
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    [self say:[NSString stringWithFormat:@"turned from %d", (int)o]];
}
@end

static void asks(BOOL own, BOOL shown, BOOL given, BOOL back) {
    if (askedWindow) return;
    askedSaid = [NSMutableArray array];
    askedWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    askedOther = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    [askedWindow addSubview:askedOther];
    if (shown) [askedWindow makeKeyAndVisible];
    askedOne = [DPAskedLast new];
    askedOne.own = own;
    if (given) {
        UIView *const v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        [askedWindow addSubview:v];
        askedOne.view = v;
    } else {
        [askedWindow addSubview:askedOne.view];
    }
    [askedSaid addObject:@"in"];
    if (back) {
        [askedOne.view removeFromSuperview];
        [askedSaid addObject:@"out"];
        [askedWindow addSubview:askedOne.view];
        [askedSaid addObject:@"back"];
    }
    [askedWindow makeKeyAndVisible];
    [askedSaid addObject:@"shown"];
}

static void asksBesideGL(BOOL any) {
    if (askedWindow) return;
    askedSaid = [NSMutableArray array];
    askedWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    askedOther = [[DPAskedGL alloc] initWithFrame:askedWindow.bounds];
    [askedWindow addSubview:askedOther];
    askedOne = [DPAskedLast new];
    askedOne.any = any;
    [askedWindow addSubview:askedOne.view];
    [askedSaid addObject:@"in"];
    [askedWindow makeKeyAndVisible];
    [askedSaid addObject:@"shown"];
}

static void saysUpright(void) {
    [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationPortrait animated:NO];
    [askedSaid addObject:@"said"];
}

static void asksAndSays(BOOL before, BOOL after) {
    if (askedWindow) return;
    askedSaid = [NSMutableArray array];
    askedWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    askedOther = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    [askedWindow addSubview:askedOther];
    if (before) saysUpright();
    askedOne = [DPAskedLast new];
    askedOne.left = YES;
    [askedWindow addSubview:askedOne.view];
    [askedSaid addObject:@"in"];
    [askedWindow makeKeyAndVisible];
    [askedSaid addObject:@"shown"];
    if (after) saysUpright();
}

static void asksMoved(void) {
    if (askedWindow) return;
    askedSaid = [NSMutableArray array];
    askedWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    askedOther = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    [askedWindow addSubview:askedOther];
    UIView *const v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    [askedOther addSubview:v];
    askedOne = [DPAskedLast new];
    askedOne.view = v;
    [askedSaid addObject:@"given"];
    [askedWindow addSubview:v];
    [askedSaid addObject:@"in"];
    [askedWindow makeKeyAndVisible];
    [askedSaid addObject:@"shown"];
}

static void asksPassed(void) {
    if (askedWindow) return;
    askedSaid = [NSMutableArray array];
    askedWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    askedOther = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    [askedWindow addSubview:askedOther];
    askedFirst = [DPAskedLast new];
    askedFirst.first = YES;
    [askedWindow addSubview:askedFirst.view];
    [askedSaid addObject:@"in"];
    askedOne = [DPAskedLast new];
    askedOne.view = askedFirst.view;
    [askedSaid addObject:@"given"];
    [askedWindow makeKeyAndVisible];
    [askedSaid addObject:@"shown"];
}

static void asksFromANib(void) {
    if (askedWindow) return;
    askedSaid = [NSMutableArray array];
    for (id one in [[NSBundle mainBundle] loadNibNamed:@"FWAskedWindow" owner:nil options:nil]) {
        if ([one isKindOfClass:[UIWindow class]]) askedWindow = one;
        if ([one isKindOfClass:[DPAskedLast class]]) askedOne = one;
    }
    askedOther = [askedWindow viewWithTag:1];
    [askedSaid addObject:askedOne.isViewLoaded && askedOne.view == [askedWindow viewWithTag:2] ? @"in" : @"not in"];
    [askedWindow makeKeyAndVisible];
    [askedSaid addObject:@"shown"];
}

DP_LAUNCH_CASE(fw_asked_own_made, device) { asks(YES, YES, NO, NO); }
DP_LAUNCH_CASE(fw_asked_early_made, device) { asks(YES, NO, NO, NO); }
DP_LAUNCH_CASE(fw_asked_given_made, device) { asks(NO, YES, YES, NO); }
DP_LAUNCH_CASE(fw_asked_back_made, device) { asks(YES, YES, NO, YES); }
DP_LAUNCH_CASE(fw_asked_shown_made, device) { asks(NO, YES, NO, NO); }
DP_LAUNCH_CASE(fw_asked_plain_made, device) { asks(NO, NO, NO, NO); }
DP_LAUNCH_CASE(fw_asked_nib_made, device) { asksFromANib(); }
DP_LAUNCH_CASE(fw_asked_moved_made, device) { asksMoved(); }
DP_LAUNCH_CASE(fw_asked_passed_made, device) { asksPassed(); }
DP_LAUNCH_CASE(fw_asked_gl_made, device) { asksBesideGL(NO); }
DP_LAUNCH_CASE(fw_asked_any_made, device) { asksBesideGL(YES); }
DP_LAUNCH_CASE(fw_asked_said_made, device) { asksAndSays(YES, NO); }
DP_LAUNCH_CASE(fw_asked_late_made, device) { asksAndSays(NO, YES); }
DP_LAUNCH_CASE(fw_asked_silent_made, device) { asksAndSays(NO, NO); }

static NSString *askedAt(UIView *v) {
    const CGRect b = v.bounds;
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%gx%g [%.0f %.0f %.0f %.0f]", b.size.width, b.size.height, t.a, t.b, t.c, t.d];
}

// What it heard is read first: asked what its orientation is, it is asked in its turn.
static void askedNow(DPCase *c, NSString *way, NSString *when) {
    NSString *const heard = [askedSaid componentsJoinedByString:@" "];
    [askedSaid removeAllObjects];
    NSString *const bar = [NSString stringWithFormat:@"%d, says %d", (int)[UIApplication sharedApplication].statusBarOrientation,
                                                     (int)askedOne.interfaceOrientation];
    DPReport(c, [NSString stringWithFormat:@"fw.asked.%@.%@", way, when].UTF8String, YES, nil,
             DPJObject(@"its view", DPJStr(askedAt(askedOne.view)), @"another", DPJStr(askedAt(askedOther)),
                       @"window", DPJStr(askedAt(askedWindow)), @"bar", DPJStr(bar), @"heard", DPJStr(heard),
                       @"as it said so", DPJStr([askedSaid componentsJoinedByString:@" "]), nil));
    [askedSaid removeAllObjects];
}

static void askedTurns(DPCase *c, NSString *way) {
    if (!askedWindow) {
        DPSkip(c, [@"fw.asked." stringByAppendingString:way].UTF8String, "asked for alone, at the launch");
        return;
    }
    askedNow(c, way, @"launch");
    NSArray *const held = @[ @(UIDeviceOrientationLandscapeLeft), @(UIDeviceOrientationLandscapeRight),
                             @(UIDeviceOrientationLandscapeLeft), @(UIDeviceOrientationPortrait),
                             @(UIDeviceOrientationLandscapeRight) ];
    NSArray *const names = @[ @"right", @"left", @"again", @"upright", @"over" ];
    for (NSUInteger i = 0; i < held.count; i++) {
        DPAfter(c, 1.5 * i, ^{ [[UIDevice currentDevice] setValue:held[i] forKey:@"orientation"]; });
        DPAfter(c, 1.5 * i + 1.3, ^{ askedNow(c, way, names[i]); });
    }
    DPAfter(c, 8.0, ^{ askedWindow.hidden = YES; });
}

DP_CASE(fw_asked_own, device) { askedTurns(c, @"own"); }
DP_CASE(fw_asked_early, device) { askedTurns(c, @"early"); }
DP_CASE(fw_asked_given, device) { askedTurns(c, @"given"); }
DP_CASE(fw_asked_back, device) { askedTurns(c, @"back"); }
DP_CASE(fw_asked_shown, device) { askedTurns(c, @"shown"); }
DP_CASE(fw_asked_plain, device) { askedTurns(c, @"plain"); }
DP_CASE(fw_asked_nib, device) { askedTurns(c, @"nib"); }
DP_CASE(fw_asked_moved, device) { askedTurns(c, @"moved"); }
DP_CASE(fw_asked_passed, device) { askedTurns(c, @"passed"); }
DP_CASE(fw_asked_gl, device) { askedTurns(c, @"gl"); }
DP_CASE(fw_asked_any, device) { askedTurns(c, @"any"); }
DP_CASE(fw_asked_said, device) { askedTurns(c, @"said"); }
DP_CASE(fw_asked_late, device) { askedTurns(c, @"late"); }
DP_CASE(fw_asked_silent, device) { askedTurns(c, @"silent"); }

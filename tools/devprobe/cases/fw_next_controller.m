// What UIKit makes of a controller's view that takes the place of another's in the window, the
// first of a controller that is upright alone and the next of one that is landscape alone, and
// the other way round (device).
//   fw.next.<way>        the next one's view as it is put in, a turn of the run loop later and a
//                        second later, with the window, the status bar, what the controller says
//                        its orientation is, and what the two were told
//   fw.next.<way>.back   the first one's view put in again in its place
//   fw.next.free.*       a first controller that takes every orientation, with the device turned on
//                        its side and back: the control of the rest
//   fw.next.again.*      the first view taken out and put in again, and the device turned
//   fw.next.freed.*      the first controller let go for good; then the next one, which takes every
//                        orientation or the landscapes alone, and the device turned
// The ways: "out", the first view taken out and the next put in; "in", the next put in and the
// first taken out; "curl", as "out" inside an animation block with a transition of the window;
// "bar", the status bar set to what the next controller answers, then as "out", and set upright
// for the way back; "barafter", the same with the bar set after; "small", as "out" for a view a
// nib would have made, 480x320; "any", for a next controller that takes every orientation.
// With "held" before it the device is turned on its side before the next view goes in, and with
// "turned" half a second after; it is put upright again after the way back. The device is turned
// by its own property, which UIKit follows as it follows the real one.
// Each case is a launch of its own, asked for by name, in a bundle linked before iOS 6.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPNextController : UIViewController
@property (nonatomic) unsigned accepts;
@property (nonatomic) BOOL small;
@end

static UIWindow *nextWindow;
static DPNextController *nextFirst;
static NSMutableArray *nextTold;

static NSString *standsAt(UIView *v) {
    const CGRect b = v.bounds;
    const CGPoint p = v.center;
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%gx%g at %g,%g [%.0f %.0f %.0f %.0f]", b.size.width, b.size.height, p.x, p.y,
                                      t.a, t.b, t.c, t.d];
}

@implementation DPNextController
- (void)tell:(NSString *)what {
    [nextTold addObject:[NSString stringWithFormat:@"%@ %@", self == nextFirst ? @"first" : @"next", what]];
}
- (void)loadView {
    [super loadView];
    if (!self.small) return;
    UIView *const v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 480, 320)];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.view = v;
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return (self.accepts & (1u << o)) != 0;
}
- (void)viewWillAppear:(BOOL)a { [super viewWillAppear:a]; [self tell:@"will appear"]; }
- (void)viewDidAppear:(BOOL)a { [super viewDidAppear:a]; [self tell:@"appeared"]; }
- (void)viewDidDisappear:(BOOL)a { [super viewDidDisappear:a]; [self tell:@"disappeared"]; }
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [self tell:[NSString stringWithFormat:@"will turn to %d in %g", (int)o, d]];
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [self tell:[NSString stringWithFormat:@"turns to %d", (int)o]];
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    [self tell:[NSString stringWithFormat:@"turned from %d", (int)o]];
}
@end

static NSString *all(DPNextController *vc) {
    return [NSString stringWithFormat:@"%@; window %@; bar %d; says %d", standsAt(vc.view), standsAt(nextWindow),
                                      (int)[UIApplication sharedApplication].statusBarOrientation, (int)vc.interfaceOrientation];
}

static NSString *told(DPNextController *vc) {
    return [NSString stringWithFormat:@"%@; told %@; device %d", vc ? all(vc) : @"", [nextTold componentsJoinedByString:@", "],
                                      (int)[UIDevice currentDevice].orientation];
}

static void begins(void) {
    if (nextWindow) return;
    nextTold = [NSMutableArray array];
    nextWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    nextFirst = [DPNextController new];
    nextFirst.accepts = 1u << UIInterfaceOrientationPortrait;
    nextFirst.view.backgroundColor = [UIColor blueColor];
    [nextWindow addSubview:nextFirst.view];
    [nextWindow makeKeyAndVisible];
}

DP_LAUNCH_CASE(fw_next_controller_made, device) { begins(); }
DP_LAUNCH_CASE(fw_next_controller_any_made, device) { begins(); }

static void hold(int o) { [[UIDevice currentDevice] setValue:@(o) forKey:@"orientation"]; }

static void put(DPCase *c, NSString *name, NSString *way, DPNextController *from, DPNextController *to, dispatch_block_t then) {
    [nextTold removeAllObjects];
    const BOOL held = [way hasPrefix:@"held"], turned = [way hasPrefix:@"turned"];
    if (held) way = [way substringFromIndex:4];
    if (turned) way = [way substringFromIndex:6];
    if (held && to != nextFirst) hold(UIDeviceOrientationLandscapeLeft);
    UIApplication *const app = [UIApplication sharedApplication];
    const BOOL curls = [way isEqualToString:@"curl"];
    const UIInterfaceOrientation says = to == nextFirst ? UIInterfaceOrientationPortrait : to.interfaceOrientation;
    if ([way isEqualToString:@"bar"]) [app setStatusBarOrientation:says animated:NO];
    if (curls) {
        [UIView beginAnimations:nil context:NULL];
        [UIView setAnimationDuration:0.5];
        [UIView setAnimationTransition:UIViewAnimationTransitionCurlUp forView:nextWindow cache:YES];
    }
    if ([way isEqualToString:@"in"]) {
        [nextWindow addSubview:to.view];
        [from.view removeFromSuperview];
    } else {
        [from.view removeFromSuperview];
        [nextWindow addSubview:to.view];
    }
    if (curls) [UIView commitAnimations];
    if ([way isEqualToString:@"barafter"]) [app setStatusBarOrientation:says animated:NO];
    NSString *const in = all(to);
    if (turned && to != nextFirst) DPAfter(c, 0.5, ^{ hold(UIDeviceOrientationLandscapeLeft); });
    DPAfter(c, 0.05, ^{
        NSString *const turn = all(to);
        DPAfter(c, held || turned ? 1.6 : 0.9, ^{
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"in", DPJStr(in), @"turn", DPJStr(turn), @"later", DPJStr(all(to)), @"told", FWJStrs(nextTold), nil));
            if ((held || turned) && to == nextFirst) hold(UIDeviceOrientationPortrait);
            then();
        });
    });
}

static void round_(DPCase *c, NSArray *ways, NSUInteger at) {
    if (at == ways.count) {
        nextWindow.hidden = YES;
        nextWindow = nil;
        return;
    }
    NSString *const way = ways[at];
    DPNextController *const next = [DPNextController new];
    next.accepts = [way hasSuffix:@"any"] ? 0x1e : 1u << UIInterfaceOrientationLandscapeRight | 1u << UIInterfaceOrientationLandscapeLeft;
    next.small = [way hasSuffix:@"small"];
    next.view.backgroundColor = [UIColor greenColor];
    NSString *const name = [@"fw.next." stringByAppendingString:way];
    put(c, name, way, nextFirst, next, ^{
        put(c, [name stringByAppendingString:@".back"], way, next, nextFirst, ^{ round_(c, ways, at + 1); });
    });
}

DP_CASE(fw_next_controller, device) {
    if (!nextWindow) {
        DPSkip(c, "fw.next.out", "asked for alone, at the launch");
        return;
    }
    DPReport(c, "fw.next.first", YES, nil, DPJStr(all(nextFirst)));
    round_(c, @[ @"out", @"in", @"curl", @"bar", @"barafter", @"small", @"any", @"heldout", @"heldin", @"heldbar", @"heldsmall",
                 @"turnedout", @"turnedbar", @"turnedsmall", @"turnedany" ], 0);
}

// The same with a first controller that takes every orientation, whose view is turned with the
// device: the control of what "held" and "turned" say above.
DP_CASE(fw_next_controller_any, device) {
    if (!nextWindow) {
        DPSkip(c, "fw.next.free", "asked for alone, at the launch");
        return;
    }
    nextFirst.accepts = 0x1e;
    [nextTold removeAllObjects];
    hold(UIDeviceOrientationLandscapeLeft);
    DPAfter(c, 1.5, ^{
        DPReport(c, "fw.next.free.sideways", YES, nil, DPJStr(told(nextFirst)));
        [nextTold removeAllObjects];
        hold(UIDeviceOrientationPortrait);
        DPAfter(c, 1.5, ^{
            DPReport(c, "fw.next.free.upright", YES, nil, DPJStr(told(nextFirst)));
            round_(c, @[ @"out", @"heldout", @"heldin", @"heldbar", @"heldsmall", @"turnedout", @"turnedbar", @"turnedsmall",
                         @"turnedany" ], 0);
        });
    });
}

// After the first view is gone for good: the first one put back and the device turned; then the
// first controller let go, and one after it that takes all, and one that takes the landscape alone.
DP_LAUNCH_CASE(fw_next_controller_freed_made, device) { begins(); }

static DPNextController *nextHeld;

static void say(DPCase *c, const char *name) {
    DPReport(c, name, YES, nil, DPJStr(told(nextHeld)));
    [nextTold removeAllObjects];
}

static void holdOne(unsigned accepts) {
    nextHeld = [DPNextController new];
    nextHeld.accepts = accepts;
    [nextWindow addSubview:nextHeld.view];
}

DP_CASE(fw_next_controller_freed, device) {
    if (!nextWindow) {
        DPSkip(c, "fw.next.freed", "asked for alone, at the launch");
        return;
    }
    const unsigned landscapes = 1u << UIInterfaceOrientationLandscapeRight | 1u << UIInterfaceOrientationLandscapeLeft;
    nextFirst.accepts = 0x1e;
    [nextTold removeAllObjects];
    [nextFirst.view removeFromSuperview];
    [nextWindow addSubview:nextFirst.view];
    nextHeld = nextFirst;
    DPAfter(c, 0.5, ^{ hold(UIDeviceOrientationLandscapeLeft); });
    DPAfter(c, 2, ^{ say(c, "fw.next.again.turned"); hold(UIDeviceOrientationPortrait); });
    __weak DPNextController *const gone = nextFirst;
    DPAfter(c, 3.5, ^{
        say(c, "fw.next.again.upright");
        @autoreleasepool {
            [nextFirst.view removeFromSuperview];
            nextFirst = nil;
            nextHeld = nil;
        }
    });
    DPAfter(c, 4.5, ^{
        DPReport(c, "fw.next.freed", YES, nil, DPJStr(gone ? @"still there" : @"gone"));
        [nextTold removeAllObjects];
        holdOne(0x1e);
    });
    DPAfter(c, 5.5, ^{ say(c, "fw.next.freed.any.in"); hold(UIDeviceOrientationLandscapeLeft); });
    DPAfter(c, 7, ^{ say(c, "fw.next.freed.any.turned"); hold(UIDeviceOrientationPortrait); });
    DPAfter(c, 8.5, ^{
        say(c, "fw.next.freed.any.upright");
        @autoreleasepool {
            [nextHeld.view removeFromSuperview];
            nextHeld = nil;
        }
    });
    DPAfter(c, 9.5, ^{
        [nextTold removeAllObjects];
        holdOne(landscapes);
    });
    DPAfter(c, 11, ^{ say(c, "fw.next.freed.land.in"); hold(UIDeviceOrientationLandscapeLeft); });
    DPAfter(c, 12.5, ^{
        say(c, "fw.next.freed.land.turned");
        [nextHeld.view removeFromSuperview];
        holdOne(landscapes);
    });
    DPAfter(c, 14, ^{ say(c, "fw.next.freed.land.held"); });
}

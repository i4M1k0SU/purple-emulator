// A landscape game adds its controller's view to its window as it launches, makes a picture
// 480x320 for it and sets the status bar to one of the landscapes itself, whichever UIKit
// turned the controller for (device). Its controller takes both.
//   fw.bar.otherway.right, .left, .shown
//                 the bar set to LandscapeRight or LandscapeLeft: how the window, the controller's
//                 view and the picture stand and what the controller has heard, as the view goes
//                 in, as the bar is set and two seconds later. shown: LandscapeRight, in a
//                 window that was shown before the view went in
// To be asked of a build for an SDK before iOS 6 whose Info.plist names no orientation, one
// name a launch.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *s_heard, *s_said;

@interface DPOtherWayController : UIViewController
@end
@implementation DPOtherWayController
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
static DPOtherWayController *s_controller;
static UIView *s_picture;

static NSString *standing(UIView *v) {
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%gx%g [%.0f %.0f %.0f %.0f] at %g,%g", v.bounds.size.width, v.bounds.size.height,
                                      t.a, t.b, t.c, t.d, v.center.x, v.center.y];
}

static void note(NSString *when) {
    NSString *heard = [s_heard componentsJoinedByString:@" "];
    [s_heard removeAllObjects];
    [s_said addObject:when];
    [s_said addObject:DPJStr([NSString stringWithFormat:@"bar %ld, window %@, view %@, picture %@, controller %ld, heard (%@)",
                                                        (long)[UIApplication sharedApplication].statusBarOrientation,
                                                        standing(s_window), standing(s_controller.view),
                                                        s_picture ? standing(s_picture) : @"none",
                                                        (long)s_controller.interfaceOrientation, heard])];
}

static void begin(UIInterfaceOrientation bar, BOOL first) {
    s_heard = [NSMutableArray new];
    s_said = [NSMutableArray new];
    s_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    if (first) s_window.hidden = NO;
    s_controller = [DPOtherWayController new];
    s_controller.view.backgroundColor = [UIColor redColor];
    [s_window addSubview:s_controller.view];
    note(@"in");
    s_picture = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 480, 320)];
    s_picture.backgroundColor = [UIColor greenColor];
    UILabel *top = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 240, 40)];
    top.text = @"the picture's top left";
    [s_picture addSubview:top];
    [[UIApplication sharedApplication] setStatusBarOrientation:bar];
    [s_controller.view addSubview:s_picture];
    note(@"set");
    [s_window makeKeyAndVisible];
    note(@"shown");
}

DP_LAUNCH_CASE(fw_bar_other_way_right_made, device) { begin(UIInterfaceOrientationLandscapeRight, NO); }
DP_LAUNCH_CASE(fw_bar_other_way_left_made, device) { begin(UIInterfaceOrientationLandscapeLeft, NO); }
DP_LAUNCH_CASE(fw_bar_other_way_shown_made, device) { begin(UIInterfaceOrientationLandscapeRight, YES); }

static void end(DPCase *c, const char *name) {
    if (!s_window) {
        DPSkip(c, name, "no window of this launch's");
        return;
    }
    DPAfter(c, 2.0, ^{
        note(@"later");
        NSMutableArray *said = [NSMutableArray new];
        for (NSUInteger i = 0; i + 1 < s_said.count; i += 2)
            [said addObject:DPJObject(s_said[i], s_said[i + 1], nil)];
        DPReport(c, name, YES, nil, DPJArray(said));
        s_window.hidden = YES;
        s_window = nil;
    });
}

DP_CASE(fw_bar_other_way_right, device) { end(c, "fw.bar.otherway.right"); }
DP_CASE(fw_bar_other_way_shown, device) { end(c, "fw.bar.otherway.shown"); }
DP_CASE(fw_bar_other_way_left, device) { end(c, "fw.bar.otherway.left"); }

// Where a window lies that the app made larger than the screen, or beside it, and a view
// put into it (device). A game of iPhone OS 2 makes its window 20 points taller than the
// screen and 20 points up, and its GL view as tall, with the picture at the lower end.
//   fw.windowframe.<frame>.<made>
// <frame>: `tall`, 20 points up and as many taller; `below`, the application's frame under
// a status bar; `down`, the screen's size 20 points down; `wide`, 30 points out on every
// side. <made>: `init`, by -initWithFrame:; `set`, by -setFrame: after a plain one;
// each once shown, and `later`, half a second on. `sideways.` before the frame's name: with
// the status bar hidden and turned to LandscapeRight, by a case of its own. `view` is where
// the corners of a view lie on the screen that has the size of the frame and is at the
// window's 0,0.

#import <UIKit/UIKit.h>

#import "fw_common.h"
#import "runner.h"

static UIWindow *windowFrameUnder, *windowFrameWindow;

static void windowFrameSay(DPCase *c, NSString *name, UIView *view) {
    FWTry(c, name.UTF8String, ^{
        const CGRect f = windowFrameWindow.frame, b = windowFrameWindow.bounds;
        const CGPoint a = [view convertPoint:CGPointZero toView:windowFrameUnder];
        const CGPoint z = [view convertPoint:CGPointMake(view.bounds.size.width, view.bounds.size.height)
                                      toView:windowFrameUnder];
        DPReport(c, name.UTF8String, NO, nil,
                 DPJObject(@"window", DPJStr([NSString stringWithFormat:@"%g,%g %gx%g b %g,%g %gx%g", f.origin.x,
                                                                        f.origin.y, f.size.width, f.size.height,
                                                                        b.origin.x, b.origin.y, b.size.width,
                                                                        b.size.height]),
                           @"view", DPJStr([NSString stringWithFormat:@"%g,%g to %g,%g", a.x, a.y, z.x, z.y]), nil));
    });
}

static void windowFrameRun(DPCase *c, NSString *how) {
    const CGRect screen = [UIScreen mainScreen].bounds;
    const CGFloat w = screen.size.width, h = screen.size.height;
    windowFrameUnder = [[UIWindow alloc] initWithFrame:screen];
    windowFrameUnder.backgroundColor = [UIColor blackColor];
    windowFrameUnder.hidden = NO;
    NSArray *names = @[ @"tall", @"below", @"down", @"wide" ];
    const CGRect frames[4] = {CGRectMake(0, -20, w, h + 20), CGRectMake(0, 20, w, h - 20), CGRectMake(0, 20, w, h),
                              CGRectMake(-30, -30, w + 60, h + 60)};
    double at = 0.1;
    for (int i = 0; i < 4; i++) {
        const CGRect frame = frames[i];
        for (NSString *made in @[ @"init", @"set" ]) {
            NSString *name = [NSString stringWithFormat:@"fw.windowframe.%@%@.%@", how, names[i], made];
            __block UIView *view = nil;
            DPAfter(c, at, ^{
                const BOOL set = [made isEqual:@"set"];
                windowFrameWindow = [[UIWindow alloc] initWithFrame:set ? screen : frame];
                view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, frame.size.width, frame.size.height)];
                view.backgroundColor = [UIColor redColor];
                [windowFrameWindow addSubview:view];
                [windowFrameWindow makeKeyAndVisible];
                if (set) windowFrameWindow.frame = frame;
                windowFrameSay(c, name, view);
            });
            DPAfter(c, at + 0.6, ^{
                windowFrameSay(c, [name stringByAppendingString:@".later"], view);
                windowFrameWindow.hidden = YES;
                windowFrameWindow = nil;
            });
            at += 0.9;
        }
    }
    DPAfter(c, at, ^{
        windowFrameUnder.hidden = YES;
        windowFrameUnder = nil;
    });
}

DP_CASE(fw_window_frame, device) { windowFrameRun(c, @""); }

DP_CASE(fw_window_frame_sideways, device) {
    if (![DPAskedFor() isEqual:@"fw_window_frame_sideways"]) {
        DPSkip(c, "fw.windowframe.sideways", "asked for by name in a launch of its own");
        return;
    }
    [[UIApplication sharedApplication] setStatusBarHidden:YES];
    [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationLandscapeRight animated:NO];
    windowFrameRun(c, @"sideways.");
}

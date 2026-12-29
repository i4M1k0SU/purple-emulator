// A controller let go of while its view is straight in a window that is on the
// screen and has no root controller (device): the window of the era held the
// view and not the controller, so that the app's last release was its end.
//   fw.letgo.plain    let go of by a plain last release
//   fw.letgo.said     ...once the status bar has been said to be upright, as it
//                     is, right after the view went in
//   fw.letgo.fade     lets go of itself as a fade of its view ends, from the
//                     animation's did-stop
//   fw.letgo.out      takes its view out of the window in its -dealloc
//   fw.letgo.held     a list has it as well, which is emptied 0.4 s later
//   fw.letgo.next     its view is taken out first, and another controller's is
//                     put in, before it is let go of
// The plain one and the one after it are the case fw_let_go_shown; the others are
// a case each, fw_let_go_fade and so on, because the status bar is news only once
// a launch.
// "told" is every message in order and between bars where the program was: "in|"
// once the view is in the window, "let|" after the send that let go (for the
// fade, after the one that began it), "later|" 0.4 s on and "end|" 0.8 s on.
// "there" is whether the view is in the window at the end, "at" its centre and
// "views" how many the window has.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableString *s_let_said;
static UIView *s_let_view;

static void fwLetSay(NSString *what) {
    [s_let_said appendFormat:@"%@%@", s_let_said.length ? @" " : @"", what];
}

@interface FWLetGo : UIViewController
@property(nonatomic, copy) NSString *how;
- (void)fade;
@end
@implementation FWLetGo
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    fwLetSay([self.how stringByAppendingString:@".will"]);
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    fwLetSay([self.how stringByAppendingString:@".did"]);
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    fwLetSay([self.how stringByAppendingString:@".willGo"]);
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    fwLetSay([self.how stringByAppendingString:@".gone"]);
}
- (void)fade {
    // One reference of its own, given back as the fade ends.
    CFBridgingRetain(self);
    [UIView beginAnimations:@"fade" context:NULL];
    [UIView setAnimationDuration:0.2];
    [UIView setAnimationDelegate:self];
    [UIView setAnimationDidStopSelector:@selector(faded:finished:context:)];
    self.view.alpha = 0.5;
    [UIView commitAnimations];
}
- (void)faded:(NSString *)name finished:(NSNumber *)finished context:(void *)context {
    fwLetSay(@"faded");
    CFRelease((__bridge CFTypeRef)self);
}
- (void)dealloc {
    fwLetSay([self.how stringByAppendingString:@".dealloc"]);
    if ([self.how isEqual:@"out"]) [s_let_view removeFromSuperview];
}
@end

static UIWindow *s_let_window;
static FWLetGo *s_let_top, *s_let_next;
static NSMutableArray *s_let_list;

static void fwLetShow(void) {
    s_let_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIView *drawn = [[UIView alloc] initWithFrame:s_let_window.bounds];
    drawn.backgroundColor = [UIColor blueColor];
    [s_let_window addSubview:drawn];
    [s_let_window makeKeyAndVisible];
}

static FWLetGo *fwLetMake(NSString *how) {
    FWLetGo *c = [FWLetGo new];
    c.how = how;
    c.view.backgroundColor = [UIColor greenColor];
    return c;
}

static void fwLetPutIn(NSString *how) {
    s_let_said = [NSMutableString new];
    @autoreleasepool {
        s_let_top = fwLetMake(how);
        s_let_view = s_let_top.view;
        [s_let_window addSubview:s_let_view];
        if (![how isEqual:@"plain"])
            [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationPortrait animated:NO];
        if ([how isEqual:@"held"]) s_let_list = [NSMutableArray arrayWithObject:s_let_top];
    }
    fwLetSay(@"in|");
}

static void fwLetGoOfIt(NSString *how) {
    @autoreleasepool {
        if ([how isEqual:@"next"]) {
            [s_let_view removeFromSuperview];
            s_let_next = fwLetMake(@"second");
            [s_let_window addSubview:s_let_next.view];
        }
        if ([how isEqual:@"fade"]) [s_let_top fade];
        s_let_top = nil;
    }
    fwLetSay(@"let|");
}

static void fwLetTell(DPCase *c, NSString *how) {
    fwLetSay(@"end|");
    NSString *said = [s_let_said copy];
    CGPoint at = s_let_view.center;
    DPReport(c, [[@"fw.letgo." stringByAppendingString:how] UTF8String], YES, nil,
             DPJObject(@"told", DPJStr(said), @"there", DPJInt(s_let_view.window == s_let_window), @"at",
                       DPJStr(([NSString stringWithFormat:@"%.0f,%.0f", at.x, at.y])), @"views",
                       DPJInt((long)s_let_window.subviews.count), nil));
    @autoreleasepool {
        [s_let_next.view removeFromSuperview];
        [s_let_view removeFromSuperview];
        s_let_next = nil;
        s_let_view = nil;
        s_let_window.hidden = YES;
        s_let_window = nil;
    }
}

static void fwLetRun(DPCase *c, NSArray *ways) {
    [ways enumerateObjectsUsingBlock:^(NSString *how, NSUInteger i, BOOL *stop) {
        DPAfter(c, 2.2 * i, ^{ fwLetShow(); });
        DPAfter(c, 2.2 * i + 0.4, ^{ fwLetPutIn(how); });
        DPAfter(c, 2.2 * i + 1.0, ^{ fwLetGoOfIt(how); });
        DPAfter(c, 2.2 * i + 1.4, ^{
            fwLetSay(@"later|");
            @autoreleasepool {
                s_let_list = nil;
            }
        });
        DPAfter(c, 2.2 * i + 1.8, ^{ fwLetTell(c, how); });
    }];
}

DP_CASE(fw_let_go_shown, device) { fwLetRun(c, @[ @"plain", @"said" ]); }
DP_CASE(fw_let_go_fade, device) { fwLetRun(c, @[ @"fade" ]); }
DP_CASE(fw_let_go_out, device) { fwLetRun(c, @[ @"out" ]); }
DP_CASE(fw_let_go_held, device) { fwLetRun(c, @[ @"held" ]); }
DP_CASE(fw_let_go_next, device) { fwLetRun(c, @[ @"next" ]); }

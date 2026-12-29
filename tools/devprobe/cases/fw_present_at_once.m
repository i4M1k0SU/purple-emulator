// What a presentation and a dismissal without an animation have done by the
// time the call returns, and what becomes of a presentation asked for on the
// line after a dismissal (device).
//   fw.atonce.up            presented, looked at in the same turn
//   fw.atonce.up.later      ...and 0.7 seconds on
//   fw.atonce.down          dismissed, in the same turn
//   fw.atonce.down.later
//   fw.atonce.again         dismissed and another presented on the next line
//   fw.atonce.again.later
//   fw.atonce.moving        dismissed with an animation and another presented
//   fw.atonce.moving.later  on the next line
//   fw.atonce.over          another presented over it with the first still up
//   fw.atonce.over.later
//   fw.atonce.both          presented and dismissed in one turn
//   fw.atonce.both.later
//   fw.atonce.chain         presented, and another by its -viewDidAppear:
//   fw.atonce.chain.later
//   fw.atonce.unchain       both dismissed
//   fw.atonce.unchain.later
//   fw.atonce.slides        presented with an animation
//   fw.atonce.slides.later
//   fw.atonce.slides.off    ...and dismissed with one
//   fw.atonce.slides.off.later
//   fw.atonce.queued        presented from a block of the main queue, and
//                           another from its completion
//   fw.atonce.queued.later
// `told` is what the controllers were told, in order: "+" before a will and
// "-" before a willDisappear, the same doubled for the did, and "called" for the
// completion of the last four. `up` names what the first controller says it
// presents, `loaded` and `views` whose views are made and in a window. The
// answers go by the SDK the app is linked against.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *onceTold;

@interface DPOnce : UIViewController
@property (nonatomic, copy) NSString *who;
@property (nonatomic, strong) UIViewController *next;
@end
@implementation DPOnce
- (void)viewWillAppear:(BOOL)a {
    [super viewWillAppear:a];
    [onceTold addObject:[@"+" stringByAppendingString:self.who]];
}
- (void)viewDidAppear:(BOOL)a {
    [super viewDidAppear:a];
    [onceTold addObject:[@"++" stringByAppendingString:self.who]];
    if (self.next) [self presentViewController:self.next animated:NO completion:nil];
}
- (void)viewWillDisappear:(BOOL)a {
    [super viewWillDisappear:a];
    [onceTold addObject:[@"-" stringByAppendingString:self.who]];
}
- (void)viewDidDisappear:(BOOL)a {
    [super viewDidDisappear:a];
    [onceTold addObject:[@"--" stringByAppendingString:self.who]];
}
@end

static UIWindow *onceWindow;
static DPOnce *onceRoot, *onceA, *onceB;

static DPOnce *once(NSString *who) {
    DPOnce *vc = [DPOnce new];
    vc.who = who;
    return vc;
}

static void onceSaid(DPCase *c, const char *name) {
    NSMutableArray *in = [NSMutableArray new], *loaded = [NSMutableArray new];
    for (DPOnce *vc in @[onceRoot, onceA, onceB])
        if (vc.isViewLoaded) {
            [loaded addObject:vc.who];
            if (vc.view.window) [in addObject:vc.who];
        }
    UIViewController *up = onceRoot.presentedViewController;
    DPReport(c, name, YES, nil,
             DPJObject(@"told", DPJStr([onceTold componentsJoinedByString:@" "]), @"up",
                       DPJStr([up isKindOfClass:[DPOnce class]] ? ((DPOnce *)up).who : @"none"), @"views",
                       DPJStr([in componentsJoinedByString:@" "]), @"loaded",
                       DPJStr([loaded componentsJoinedByString:@" "]), nil));
    [onceTold removeAllObjects];
}

// Nothing up, and nothing told of it.
static void onceClear(void) {
    if (onceRoot.presentedViewController) [onceRoot dismissViewControllerAnimated:NO completion:nil];
}

static void onceAsked(DPCase *c) {
    onceTold = [NSMutableArray new];
    onceRoot = once(@"root");
    onceA = once(@"a");
    onceB = once(@"b");
    onceWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    onceWindow.rootViewController = onceRoot;
    [onceWindow makeKeyAndVisible];
    DPAfter(c, 1, ^{
        [onceTold removeAllObjects];
        [onceRoot presentViewController:onceA animated:NO completion:nil];
        onceSaid(c, "fw.atonce.up");
    });
    DPAfter(c, 1.7, ^{
        onceSaid(c, "fw.atonce.up.later");
        [onceRoot dismissViewControllerAnimated:NO completion:nil];
        onceSaid(c, "fw.atonce.down");
    });
    DPAfter(c, 2.4, ^{
        onceSaid(c, "fw.atonce.down.later");
        [onceRoot presentViewController:onceA animated:NO completion:nil];
    });
    DPAfter(c, 3.1, ^{
        [onceTold removeAllObjects];
        [onceRoot dismissViewControllerAnimated:NO completion:nil];
        [onceRoot presentViewController:onceB animated:NO completion:nil];
        onceSaid(c, "fw.atonce.again");
    });
    DPAfter(c, 3.8, ^{
        onceSaid(c, "fw.atonce.again.later");
        onceClear();
    });
    DPAfter(c, 4.5, ^{ [onceRoot presentViewController:onceA animated:NO completion:nil]; });
    DPAfter(c, 5.2, ^{
        [onceTold removeAllObjects];
        [onceRoot dismissViewControllerAnimated:YES completion:nil];
        [onceRoot presentViewController:onceB animated:NO completion:nil];
        onceSaid(c, "fw.atonce.moving");
    });
    DPAfter(c, 6.4, ^{
        onceSaid(c, "fw.atonce.moving.later");
        onceClear();
    });
    DPAfter(c, 7.1, ^{
        onceClear();
        [onceRoot presentViewController:onceA animated:NO completion:nil];
    });
    DPAfter(c, 7.8, ^{
        [onceTold removeAllObjects];
        [onceRoot presentViewController:onceB animated:NO completion:nil];
        onceSaid(c, "fw.atonce.over");
    });
    DPAfter(c, 8.5, ^{
        onceSaid(c, "fw.atonce.over.later");
        onceClear();
    });
    DPAfter(c, 9.2, ^{
        onceClear();
        [onceTold removeAllObjects];
    });
    DPAfter(c, 9.9, ^{
        [onceTold removeAllObjects];
        [onceRoot presentViewController:onceA animated:NO completion:nil];
        [onceRoot dismissViewControllerAnimated:NO completion:nil];
        onceSaid(c, "fw.atonce.both");
    });
    DPAfter(c, 10.6, ^{
        onceSaid(c, "fw.atonce.both.later");
        // The first one's -viewDidAppear: presents the second.
        onceA.next = onceB;
        [onceRoot presentViewController:onceA animated:NO completion:^{ [onceTold addObject:@"called"]; }];
        onceSaid(c, "fw.atonce.chain");
    });
    DPAfter(c, 11.3, ^{
        onceSaid(c, "fw.atonce.chain.later");
        onceA.next = nil;
        [onceRoot dismissViewControllerAnimated:NO completion:^{ [onceTold addObject:@"called"]; }];
        onceSaid(c, "fw.atonce.unchain");
    });
    DPAfter(c, 12, ^{
        onceSaid(c, "fw.atonce.unchain.later");
        onceClear();
        onceA = once(@"a");
    });
    DPAfter(c, 12.7, ^{
        [onceTold removeAllObjects];
        [onceRoot presentViewController:onceA animated:YES completion:^{ [onceTold addObject:@"called"]; }];
        onceSaid(c, "fw.atonce.slides");
    });
    DPAfter(c, 15.2, ^{
        onceSaid(c, "fw.atonce.slides.later");
        [onceRoot dismissViewControllerAnimated:YES completion:^{ [onceTold addObject:@"called"]; }];
        onceSaid(c, "fw.atonce.slides.off");
    });
    DPAfter(c, 17.7, ^{
        onceSaid(c, "fw.atonce.slides.off.later");
        dispatch_async(dispatch_get_main_queue(), ^{
            [onceRoot presentViewController:onceA animated:NO completion:^{
                [onceTold addObject:@"called"];
                [onceA presentViewController:onceB animated:NO completion:nil];
                [onceTold addObject:@"returned"];
            }];
            onceSaid(c, "fw.atonce.queued");
        });
    });
    DPAfter(c, 18.7, ^{ onceSaid(c, "fw.atonce.queued.later"); });
}

DP_CASE(fw_present_at_once, device) { onceAsked(c); }

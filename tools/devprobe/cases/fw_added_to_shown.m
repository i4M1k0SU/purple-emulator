// What a controller hears whose view is put straight into a window that is on
// the screen already, and has no root controller (device): an app of the era
// drew in a view of its own and laid a library's page over it that way.
//   fw.added.plain    a plain controller's view
//   fw.added.again    ...taken out, and put in a second time
//   fw.added.bar      a navigation controller's, with a page in it
//   fw.added.tabs     a tab bar controller's, with two pages in it
//   fw.added.root     a plain controller's, and the same controller made the
//                     window's root on the next line
//   fw.added.window   a plain controller's, and another window shown over it on
//                     the next line, as a library does with a panel of its own
//   fw.added.window.tabs  ...a tab bar controller's
//   fw.added.said     a plain controller's, and the status bar said to be
//                     upright, as it is, on the next line
//   fw.added.said.tabs    ...a tab bar controller's
//   fw.added.said.late    ...a plain one's, said 0.3 s later
//   fw.added.said.shut    ...a plain one's, which presents another full screen
//                         as it is told it appeared, and is not taken out
// "told" is every message in order, by the controller's name, and between bars
// where the program was: "in|" once the view is in the window, "later|" 0.6 s
// on, "out|" once the view has been taken out again and "end|" 0.4 s after.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableString *s_said;

@class FWAdded;
static FWAdded *fwAddedMake(NSString *name);
static void fwAddedSay(NSString *what) { [s_said appendFormat:@"%@%@", s_said.length ? @" " : @"", what]; }

@interface FWAdded : UIViewController
@end
@implementation FWAdded
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    fwAddedSay([self.title stringByAppendingString:@".will"]);
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    fwAddedSay([self.title stringByAppendingString:@".did"]);
    if ([self.title isEqual:@"shut"]) {
        self.title = @"under";
        [self presentViewController:fwAddedMake(@"over") animated:NO completion:nil];
    }
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    fwAddedSay([self.title stringByAppendingString:@".willGo"]);
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    fwAddedSay([self.title stringByAppendingString:@".gone"]);
}
@end

static FWAdded *fwAddedMake(NSString *name) {
    FWAdded *c = [FWAdded new];
    c.title = name;
    return c;
}

static UIWindow *s_added_window, *s_added_over;
static UIViewController *s_added_top;

static void fwAddedShow(void) {
    s_added_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIView *drawn = [[UIView alloc] initWithFrame:s_added_window.bounds];
    drawn.backgroundColor = [UIColor blueColor];
    [s_added_window addSubview:drawn];
    [s_added_window makeKeyAndVisible];
}

static void fwAddedSayUpright(void) {
    [[UIApplication sharedApplication] setStatusBarOrientation:UIInterfaceOrientationPortrait animated:NO];
}

static void fwAddedPutIn(NSString *how) {
    s_said = [NSMutableString new];
    @autoreleasepool {
        if ([how isEqual:@"bar"]) {
            s_added_top = [[UINavigationController alloc] initWithRootViewController:fwAddedMake(@"page")];
        } else if ([how hasSuffix:@"tabs"]) {
            UITabBarController *tabs = [UITabBarController new];
            tabs.viewControllers = @[ fwAddedMake(@"page"), fwAddedMake(@"other") ];
            s_added_top = tabs;
        } else if (![how isEqual:@"again"]) {
            s_added_top = fwAddedMake([how hasSuffix:@"shut"] ? @"shut" : @"plain");
        }
        [s_added_window addSubview:s_added_top.view];
        if ([how isEqual:@"root"]) s_added_window.rootViewController = s_added_top;
        if ([how hasPrefix:@"said"] && ![how hasSuffix:@"late"]) fwAddedSayUpright();
        if ([how hasPrefix:@"window"]) {
            s_added_over = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
            s_added_over.alpha = 0.5;
            [s_added_over makeKeyAndVisible];
        }
    }
    fwAddedSay(@"in|");
}

static void fwAddedTakeOut(NSString *how) {
    fwAddedSay(@"later|");
    if ([how hasSuffix:@"shut"]) return;
    @autoreleasepool {
        [s_added_top.view removeFromSuperview];
    }
    fwAddedSay(@"out|");
}

static void fwAddedTell(DPCase *c, NSString *how) {
    fwAddedSay(@"end|");
    DPReport(c, [[@"fw.added." stringByAppendingString:how] UTF8String], YES, nil,
             DPJObject(@"told", DPJStr(s_said), nil));
    // The plain one is put in again next, into the same window.
    if ([how isEqual:@"plain"]) return;
    if (s_added_top.presentedViewController) [s_added_top dismissViewControllerAnimated:NO completion:nil];
    s_added_top = nil;
    s_added_over.hidden = YES;
    s_added_over = nil;
    s_added_window.hidden = YES;
    s_added_window = nil;
}

DP_CASE(fw_added_to_shown, device) {
    NSArray *ways = @[ @"plain", @"again", @"bar", @"tabs", @"root", @"window", @"window.tabs", @"said", @"said.tabs",
                       @"said.late", @"said.shut" ];
    [ways enumerateObjectsUsingBlock:^(NSString *how, NSUInteger i, BOOL *stop) {
        if (![how isEqual:@"again"]) DPAfter(c, 1.8 * i, ^{ fwAddedShow(); });
        DPAfter(c, 1.8 * i + 0.5, ^{ fwAddedPutIn(how); });
        if ([how hasSuffix:@"late"]) DPAfter(c, 1.8 * i + 0.8, ^{ fwAddedSayUpright(); });
        DPAfter(c, 1.8 * i + 1.1, ^{ fwAddedTakeOut(how); });
        DPAfter(c, 1.8 * i + 1.5, ^{ fwAddedTell(c, how); });
    }];
}

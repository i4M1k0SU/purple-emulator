// The order of a window's views as an app moves them itself (device). Apps of the era
// put a controller's view and a cover over it straight into the window, and take the
// cover away as the window's first view once the controller's has been brought to the
// front.
//   fw.stack.<how>.<step>  the window's children after the step, the lowest first
// <how>: `added` with the controller's view added by hand, `root` with it the window's
// root, and each once more with a view of the app's own class (`added-own`, `root-own`).
// The steps follow one another; `first-gone` takes the first of the children away
// and `put-back` adds what it took.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface FWStackView : UIView
@end

@implementation FWStackView
@end

static UIWindow *stackWindow;
static UIViewController *stackPage;
static UIView *stackCover, *stackOther;

static NSString *stackNow(void) {
    NSMutableArray *names = [NSMutableArray new];
    for (UIView *v in stackWindow.subviews)
        [names addObject:v == stackPage.view ? @"page" : v == stackCover ? @"cover" : v == stackOther ? @"other" : NSStringFromClass([v class])];
    return [names componentsJoinedByString:@" "];
}

static void stackSaid(DPCase *c, NSString *how, NSString *step) {
    DPReport(c, [NSString stringWithFormat:@"fw.stack.%@.%@", how, step].UTF8String, YES, nil, DPJStr(stackNow()));
}

static void stackUp(DPCase *c, NSString *how) {
    const CGRect all = [UIScreen mainScreen].bounds;
    stackWindow = [[UIWindow alloc] initWithFrame:all];
    stackPage = [UIViewController new];
    if ([how hasSuffix:@"own"]) stackPage.view = [[FWStackView alloc] initWithFrame:all];
    stackPage.view.backgroundColor = [UIColor whiteColor];
    stackCover = [[UIView alloc] initWithFrame:all];
    stackOther = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 40, 40)];
    const BOOL root = [how hasPrefix:@"root"];
    if (root) stackWindow.rootViewController = stackPage;
    [stackWindow addSubview:stackCover];
    if (!root) [stackWindow addSubview:stackPage.view];
    [stackWindow bringSubviewToFront:stackCover];
    [stackWindow makeKeyAndVisible];
    stackSaid(c, how, @"00-at-once");
}

static void stackMoved(DPCase *c, NSString *how) {
    UIView *const page = stackPage.view;
    stackSaid(c, how, @"01-later");
    [stackWindow bringSubviewToFront:stackCover];
    stackSaid(c, how, @"02-cover-to-front");
    [stackWindow bringSubviewToFront:page];
    stackSaid(c, how, @"03-page-to-front");
    UIView *const first = stackWindow.subviews.count ? [stackWindow.subviews objectAtIndex:0] : nil;
    [first removeFromSuperview];
    stackSaid(c, how, @"04-first-gone");
    if (first) [stackWindow addSubview:first];
    stackSaid(c, how, @"05-put-back");
    [stackWindow sendSubviewToBack:stackCover];
    stackSaid(c, how, @"06-cover-to-back");
    [stackWindow sendSubviewToBack:page];
    stackSaid(c, how, @"07-page-to-back");
    [stackWindow insertSubview:stackCover belowSubview:page];
    stackSaid(c, how, @"08-cover-below");
    [stackWindow insertSubview:stackCover aboveSubview:page];
    stackSaid(c, how, @"09-cover-above");
    [stackWindow insertSubview:stackOther atIndex:1];
    stackSaid(c, how, @"10-other-at-1");
    [stackWindow exchangeSubviewAtIndex:0 withSubviewAtIndex:2];
    stackSaid(c, how, @"11-ends-exchanged");
    [stackWindow insertSubview:stackOther atIndex:0];
    stackSaid(c, how, @"12-other-at-0");
    [stackWindow insertSubview:page atIndex:0];
    stackSaid(c, how, @"13-page-at-0");
    [stackWindow insertSubview:page aboveSubview:stackCover];
    stackSaid(c, how, @"14-page-above-cover");
}

DP_CASE(fw_window_stack, device) {
    double at = 0.5;
    for (NSString *how in @[ @"added", @"root", @"added-own", @"root-own" ]) {
        DPAfter(c, at, ^{ stackUp(c, how); });
        DPAfter(c, at + 1.5, ^{ stackMoved(c, how); });
        DPAfter(c, at + 2.5, ^{
            stackSaid(c, how, @"15-later-still");
            stackWindow.hidden = YES;
            stackWindow = nil;
            stackPage = nil;
            stackCover = stackOther = nil;
        });
        at += 3;
    }
}

// What a presented controller's view is in, and the presenter's while the other
// is up and after it (device). An app of the time laid its pages in a view of its
// own, presented another over one of them, and had that one reach the first view
// through its own view's superview.
//   fw.presentedin.<where>.<how>.up     once the other is up
//   fw.presentedin.<where>.<how>.gone   a second after it was dismissed
// <where> is where the presenter's view is: `nested` in a view of the app's in the
// window, `window` in the window itself, `root` as the root controller's.
// <how>: `still` without an animation, `moving` with one.
// `page` and `list` name the views above the presented and the presenting
// controller's, from the nearest: "game" the app's view, "window", and any other by
// its class. `at` is the presenter's place among its siblings, `beside` how many.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *presentedInWindow;
static UIView *presentedInGame;
static UIViewController *presentedInList, *presentedInPage;

static NSString *presentedInAbove(UIViewController *vc) {
    if (!vc.isViewLoaded) return @"no view";
    NSMutableArray *names = [NSMutableArray new];
    for (UIView *v = vc.view.superview; v; v = v.superview)
        [names addObject:v == presentedInGame ? @"game" : v == presentedInWindow ? @"window" : NSStringFromClass([v class])];
    return names.count ? [names componentsJoinedByString:@" "] : @"nothing";
}

static void presentedInSaid(DPCase *c, NSString *name) {
    UIView *list = presentedInList.view;
    NSArray *siblings = list.superview.subviews;
    DPReport(c, name.UTF8String, YES, nil,
             DPJObject(@"page", DPJStr(presentedInAbove(presentedInPage)), @"list", DPJStr(presentedInAbove(presentedInList)),
                       @"at", DPJInt(siblings ? (long long)[siblings indexOfObject:list] : -1),
                       @"beside", DPJInt((long long)siblings.count), nil));
}

static void presentedInUp(NSString *where, BOOL animated) {
    presentedInWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    presentedInGame = [[UIView alloc] initWithFrame:presentedInWindow.bounds];
    presentedInList = [UIViewController new];
    presentedInPage = [UIViewController new];
    presentedInPage.view.backgroundColor = [UIColor redColor];
    const BOOL nested = [where isEqualToString:@"nested"];
    [presentedInWindow addSubview:presentedInGame];
    UIView *in = nested ? presentedInGame : presentedInWindow;
    if ([where isEqualToString:@"root"])
        presentedInWindow.rootViewController = presentedInList;
    else
        [in addSubview:presentedInList.view];
    if (nested) [in addSubview:[UIView new]];
    [presentedInWindow makeKeyAndVisible];
    [presentedInList presentModalViewController:presentedInPage animated:animated];
}

DP_CASE(fw_presented_in, device) {
    double at = 0.5;
    for (NSString *where in @[ @"nested", @"window", @"root" ])
        for (NSString *how in @[ @"still", @"moving" ]) {
            const BOOL animated = [how isEqualToString:@"moving"];
            NSString *name = [NSString stringWithFormat:@"fw.presentedin.%@.%@", where, how];
            DPAfter(c, at, ^{ presentedInUp(where, animated); });
            DPAfter(c, at + 1.2, ^{
                presentedInSaid(c, [name stringByAppendingString:@".up"]);
                [presentedInList dismissModalViewControllerAnimated:animated];
            });
            DPAfter(c, at + 2.4, ^{ presentedInSaid(c, [name stringByAppendingString:@".gone"]); });
            at += 2.6;
        }
}

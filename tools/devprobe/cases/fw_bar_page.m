// Where a navigation bar stands in the window and where the page under it begins.
//
//   fw.bar.page.<status bar>.<what holds the page>.<the bar's look>
//
// The answer has, in the window: the bar's top and height, the page's view's top and foot,
// and for a page that scrolls the insets it was given and where its first row lies; and all
// of it again where it has changed over a second later. The case makes a window of its own
// for each.
#import <UIKit/UIKit.h>
#import "fw_common.h"
#import "runner.h"

static BOOL hidden;

@interface FWBarPage : UIViewController
@end
@implementation FWBarPage
- (BOOL)prefersStatusBarHidden { return hidden; }
@end
@interface FWBarTable : UITableViewController
@end
@implementation FWBarTable
- (BOOL)prefersStatusBarHidden { return hidden; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return 40; }
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)p {
    return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
}
@end

static NSString *whereItLies(UIWindow *w, UINavigationController *nav, UIViewController *page) {
    CGRect const bar = [nav.navigationBar convertRect:nav.navigationBar.bounds toView:w];
    CGRect const at = [page.view convertRect:page.view.bounds toView:w];
    NSMutableString *said = [NSMutableString string];
    if (nav.navigationBarHidden) [said appendString:@"no bar; "];
    else [said appendFormat:@"bar %g+%g; ", bar.origin.y, bar.size.height];
    if ([page.view isKindOfClass:[UITableView class]]) {
        UITableView *const t = (UITableView *)page.view;
        UITableViewCell *const first = [t cellForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
        [said appendFormat:@"table %g to %g, inset %g %g, first row %g", CGRectGetMinY([t.superview convertRect:t.frame toView:w]),
                           CGRectGetMaxY([t.superview convertRect:t.frame toView:w]), t.contentInset.top, t.contentInset.bottom,
                           [first convertRect:first.bounds toView:w].origin.y];
    } else {
        [said appendFormat:@"page %g to %g", CGRectGetMinY(at), CGRectGetMaxY(at)];
    }
    return said;
}

static void each(DPCase *c, NSArray *stands, NSUInteger i, void (^next)(void)) {
    if (i >= stands.count) { next(); return; }
    NSArray *const words = [stands[i] componentsSeparatedByString:@"."];
    hidden = [words[0] isEqual:@"hidden"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [[UIApplication sharedApplication] setStatusBarHidden:hidden withAnimation:UIStatusBarAnimationNone];
#pragma clang diagnostic pop
    UIWindow *const w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    BOOL const table = [words[1] hasSuffix:@"table"];
    UIViewController *const page = table ? [[FWBarTable alloc] initWithStyle:UITableViewStylePlain] : [FWBarPage new];
    page.title = @"Page";
    UINavigationController *const nav = [[UINavigationController alloc] initWithRootViewController:page];
    if ([words[2] isEqual:@"black"]) nav.navigationBar.barStyle = UIBarStyleBlack;
    if ([words[2] isEqual:@"seethrough"]) { nav.navigationBar.barStyle = UIBarStyleBlack; nav.navigationBar.translucent = YES; }
    if ([words[2] isEqual:@"solid"]) nav.navigationBar.translucent = NO;
    if ([words[2] isEqual:@"nobar"]) nav.navigationBarHidden = YES;
    UIViewController *root = nav;
    if ([words[1] hasPrefix:@"tabs"]) {
        UITabBarController *const tabs = [UITabBarController new];
        tabs.viewControllers = @[nav];
        root = tabs;
    }
    BOOL const over = [words[1] hasPrefix:@"over"];
    w.rootViewController = over ? [FWBarPage new] : root;
    [w makeKeyAndVisible];
    if (over) {
        root.modalPresentationStyle = UIModalPresentationFullScreen;
        [w.rootViewController presentViewController:root animated:NO completion:nil];
    }
    DPAfter(c, 0.6, ^{
        [w layoutIfNeeded];
        NSString *const soon = whereItLies(w, nav, page);
        DPAfter(c, 1.2, ^{
            [w layoutIfNeeded];
            NSString *const late = whereItLies(w, nav, page);
            NSString *const said = [late isEqual:soon] ? soon : [NSString stringWithFormat:@"%@; and later %@", soon, late];
            DPReport(c, [@"fw.bar.page." stringByAppendingString:stands[i]].UTF8String, YES, nil, DPJStr(said));
            w.hidden = YES;
            if (over) [w.rootViewController dismissViewControllerAnimated:NO completion:nil];
            each(c, stands, i + 1, next);
        });
    });
}

DP_CASE(fw_bar_page, device) {
    if (![DPAskedFor() isEqual:@"fw_bar_page"]) {
        DPSkip(c, "fw.bar.page", "asked for by name: it shows and hides the status bar");
        return;
    }
    UIWindow *const probes = [UIApplication sharedApplication].keyWindow;
    NSMutableArray *const stands = [NSMutableArray array];
    for (NSString *bar in @[@"shown", @"hidden"])
        for (NSString *how in @[@"page.plain", @"page.black", @"page.seethrough", @"page.solid", @"page.nobar", @"table.plain",
                                @"table.solid", @"table.nobar", @"tabspage.plain", @"tabstable.plain", @"overpage.plain"])
            [stands addObject:[NSString stringWithFormat:@"%@.%@", bar, how]];
    each(c, stands, 0, ^{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [[UIApplication sharedApplication] setStatusBarHidden:NO withAnimation:UIStatusBarAnimationNone];
#pragma clang diagnostic pop
        [probes makeKeyAndVisible];
    });
}

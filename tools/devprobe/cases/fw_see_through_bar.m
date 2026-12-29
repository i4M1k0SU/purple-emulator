// Where a navigation controller lays its page under a bar the app asked to be seen
// through (device). Before iOS 7 a bar was opaque until an app said otherwise, by
// UIBarStyleBlackTranslucent or by -setTranslucent:, and a page under one that is
// seen through began behind it.
//   fw.seethrough.<how>.<page>      half a second after the controller is shown
//   fw.seethrough.<how>.<page>.then half a second after the bar was changed
// <how> is what the bar is given before it is shown: `plain` nothing, `black` style
// 1, `blackclear` style 2, `clear` translucent, `blackset` style 1 and translucent,
// `setblack` translucent and then style 1, `setplain` translucent and then style 0,
// `blackno` style 2 and then told NO, `noblack` the other way about, `opaque` told
// NO and nothing else, `picture` a background picture with no clear pixel, `glass`
// one that is half clear, `faded` an alpha of 0. `foot` is a toolbar shown and
// nothing else, `footclear` a toolbar of style 2, `clearfoot` a bar of style 2 over
// a plain toolbar, `bothclear` both of style 2, `opaquefoot` a bar told NO over a
// plain toolbar, `bothopaque` both told NO. `later` and `laterset` are plain bars
// given style 2 and translucent once shown, `back` one of style 2 given style 0,
// `backset` a translucent one told NO.
// <page> is `view`, a controller with a plain view, or `table`, a table's.
// `page` is the page's view in the window, `bar` the bar's; `style` and `clear` are
// what the bar answers, `inset` and `offset` the table's.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *seeThroughWindow;
static UINavigationController *seeThroughNav;

static NSString *seeThroughRect(UIView *v) {
    const CGRect r = [v convertRect:v.bounds toView:seeThroughWindow];
    return [NSString stringWithFormat:@"%.0f,%.0f %.0fx%.0f", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

static void seeThroughSaid(DPCase *c, NSString *name) {
    // A phone whose screen has gone dark meanwhile lays nothing out by itself.
    [seeThroughWindow layoutIfNeeded];
    UIView *page = seeThroughNav.topViewController.view;
    UINavigationBar *bar = seeThroughNav.navigationBar;
    NSString *inset = @"none", *offset = @"none";
    if ([page isKindOfClass:[UIScrollView class]]) {
        const UIEdgeInsets i = [(UIScrollView *)page contentInset];
        const CGPoint o = [(UIScrollView *)page contentOffset];
        inset = [NSString stringWithFormat:@"%.0f %.0f %.0f %.0f", i.top, i.left, i.bottom, i.right];
        offset = [NSString stringWithFormat:@"%.0f,%.0f", o.x, o.y];
    }
    DPReport(c, name.UTF8String, YES, nil,
             DPJObject(@"page", DPJStr(seeThroughRect(page)), @"bar", DPJStr(seeThroughRect(bar)),
                       @"style", DPJInt((long long)bar.barStyle), @"clear", DPJBool(bar.translucent),
                       @"inset", DPJStr(inset), @"offset", DPJStr(offset), nil));
}

static UIImage *seeThroughPicture(CGFloat alpha) {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(320, 44), alpha == 1, 1);
    [[UIColor colorWithRed:0 green:0 blue:1 alpha:alpha] setFill];
    UIRectFill(CGRectMake(0, 0, 320, 44));
    UIImage *made = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return made;
}

static void seeThroughShow(NSString *how, BOOL table) {
    seeThroughWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *page = table ? [[UITableViewController alloc] initWithStyle:UITableViewStylePlain] : [UIViewController new];
    page.view.backgroundColor = [UIColor redColor];
    page.title = @"page";
    seeThroughNav = [[UINavigationController alloc] initWithRootViewController:page];
    UINavigationBar *bar = seeThroughNav.navigationBar;
    if ([how isEqualToString:@"black"] || [how isEqualToString:@"blackset"]) bar.barStyle = UIBarStyleBlack;
    if ([how isEqualToString:@"blackclear"] || [how isEqualToString:@"back"]) bar.barStyle = UIBarStyleBlackTranslucent;
    if ([how isEqualToString:@"clear"] || [how isEqualToString:@"blackset"] || [how isEqualToString:@"backset"]) bar.translucent = YES;
    if ([how hasPrefix:@"set"]) {
        bar.translucent = YES;
        bar.barStyle = [how isEqualToString:@"setblack"] ? UIBarStyleBlack : UIBarStyleDefault;
    }
    if ([how isEqualToString:@"noblack"]) {
        bar.translucent = NO;
        bar.barStyle = UIBarStyleBlackTranslucent;
    }
    if ([how isEqualToString:@"picture"] || [how isEqualToString:@"glass"])
        [bar setBackgroundImage:seeThroughPicture([how isEqualToString:@"glass"] ? 0.5 : 1) forBarMetrics:UIBarMetricsDefault];
    if ([how isEqualToString:@"faded"]) bar.alpha = 0;
    if ([how isEqualToString:@"clearfoot"] || [how isEqualToString:@"bothclear"] || [how isEqualToString:@"blackno"])
        bar.barStyle = UIBarStyleBlackTranslucent;
    if ([@[ @"blackno", @"opaque", @"opaquefoot", @"bothopaque" ] containsObject:how]) bar.translucent = NO;
    if ([how hasPrefix:@"foot"] || [how hasPrefix:@"both"] || [how hasSuffix:@"foot"]) seeThroughNav.toolbarHidden = NO;
    if ([how isEqualToString:@"bothopaque"]) seeThroughNav.toolbar.translucent = NO;
    if ([how isEqualToString:@"footclear"] || [how isEqualToString:@"bothclear"])
        seeThroughNav.toolbar.barStyle = UIBarStyleBlackTranslucent;
    seeThroughWindow.rootViewController = seeThroughNav;
    [seeThroughWindow makeKeyAndVisible];
}

static BOOL seeThroughThen(NSString *how) {
    UINavigationBar *bar = seeThroughNav.navigationBar;
    if ([how isEqualToString:@"later"]) bar.barStyle = UIBarStyleBlackTranslucent;
    else if ([how isEqualToString:@"laterset"]) bar.translucent = YES;
    else if ([how isEqualToString:@"back"]) bar.barStyle = UIBarStyleDefault;
    else if ([how isEqualToString:@"backset"]) bar.translucent = NO;
    else return NO;
    return YES;
}

DP_CASE(fw_see_through_bar, device) {
    double at = 0.3;
    for (NSString *how in @[ @"plain", @"black", @"blackclear", @"clear", @"blackset", @"setblack", @"setplain",
                             @"blackno", @"noblack", @"opaque", @"picture", @"glass", @"faded", @"foot",
                             @"footclear", @"clearfoot", @"bothclear", @"opaquefoot", @"bothopaque",
                             @"later", @"laterset", @"back", @"backset" ])
        for (NSString *page in @[ @"view", @"table" ]) {
            NSString *name = [NSString stringWithFormat:@"fw.seethrough.%@.%@", how, page];
            DPAfter(c, at, ^{ seeThroughShow(how, [page isEqualToString:@"table"]); });
            __block BOOL changed = NO;
            DPAfter(c, at + 0.6, ^{
                seeThroughSaid(c, name);
                changed = seeThroughThen(how);
            });
            DPAfter(c, at + 1.2, ^{ if (changed) seeThroughSaid(c, [name stringByAppendingString:@".then"]); });
            at += 1.3;
        }
    DPAfter(c, at, ^{ seeThroughWindow.hidden = YES; });
}

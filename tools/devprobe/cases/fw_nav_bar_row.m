// Where a navigation bar puts the items at its ends, and what a space that does not grow does there,
// one of less than nothing among them.
//
//   fw.navrow.<row>     a bar 320x44 with a view 100 wide for its title, and the same items at the left
//                       and, in the order they are given, at the right
// A row is its items by name: `view` one of the app's, 50x30; `icon` the system's; `words` "Words"; `m10` a
// space of -10 and `p10` one of 10. Each answers the items' places, "x+width", those of the left and those
// of the right, and the title's.
#import <UIKit/UIKit.h>
#import "fw_common.h"
#import "runner.h"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static NSArray *rowItems(NSString *how) {
    NSMutableArray *const items = [NSMutableArray array];
    for (NSString *one in [how componentsSeparatedByString:@"."]) {
        unichar const first = [one characterAtIndex:0];
        if (first == 'm' || first == 'p') {
            UIBarButtonItem *const space = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFixedSpace target:nil action:NULL];
            space.width = (first == 'm' ? -1 : 1) * [[one substringFromIndex:1] doubleValue];
            [items addObject:space];
        } else if ([one isEqual:@"icon"]) {
            [items addObject:[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemTrash target:nil action:NULL]];
        } else if ([one isEqual:@"words"]) {
            [items addObject:[[UIBarButtonItem alloc] initWithTitle:@"Words" style:UIBarButtonItemStyleBordered target:nil action:NULL]];
        } else {
            [items addObject:[[UIBarButtonItem alloc] initWithCustomView:[[UIView alloc] initWithFrame:CGRectMake(0, 0, 50, 30)]]];
        }
    }
    return items;
}
static NSString *rowPlaces(NSArray *items, UIView *bar) {
    NSMutableArray *const at = [NSMutableArray array];
    for (UIBarButtonItem *i in items) {
        UIView *v = i.customView;
        if (!v) @try { v = [i valueForKey:@"view"]; } @catch (NSException *e) { v = nil; }
        if (![v isKindOfClass:[UIView class]]) continue;
        CGRect const r = [v convertRect:v.bounds toView:bar];
        [at addObject:[NSString stringWithFormat:@"%g+%g%@", round(r.origin.x * 2) / 2, round(r.size.width * 2) / 2, v.window ? @"" : @" nowhere"]];
    }
    return [at componentsJoinedByString:@" | "];
}
static void rowEach(DPCase *c, NSArray *hows, NSUInteger i, UIWindow *probes) {
    if (i >= hows.count) { [probes makeKeyAndVisible]; return; }
    UIWindow *const w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    w.rootViewController = [UIViewController new];
    w.rootViewController.view.backgroundColor = [UIColor whiteColor];
    UINavigationBar *const bar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 100, 320, 44)];
    UINavigationItem *const in = [[UINavigationItem alloc] initWithTitle:@""];
    UIView *const title = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 100, 30)];
    in.titleView = title;
    in.leftBarButtonItems = rowItems(hows[i]);
    in.rightBarButtonItems = rowItems(hows[i]);
    bar.items = @[in];
    [w.rootViewController.view addSubview:bar];
    [w makeKeyAndVisible];
    DPAfter(c, 0.4, ^{
        [w layoutIfNeeded];
        CGRect const t = [title convertRect:title.bounds toView:bar];
        DPReport(c, [@"fw.navrow." stringByAppendingString:hows[i]].UTF8String, YES, nil,
                 DPJObject(@"left", DPJStr(rowPlaces(in.leftBarButtonItems, bar)), @"right", DPJStr(rowPlaces(in.rightBarButtonItems, bar)),
                           @"title", DPJStr([NSString stringWithFormat:@"%g+%g", t.origin.x, t.size.width]), nil));
        w.hidden = YES;
        rowEach(c, hows, i + 1, probes);
    });
}
DP_CASE(fw_navrow_views, device) {
    rowEach(c, @[@"view", @"m10.view", @"m16.view", @"p10.view", @"view.view", @"view.m10.view", @"view.p10.view"], 0, [UIApplication sharedApplication].keyWindow);
}
DP_CASE(fw_navrow_systems, device) {
    rowEach(c, @[@"icon", @"m10.icon", @"icon.icon", @"words", @"m10.words", @"icon.view", @"view.icon"], 0, [UIApplication sharedApplication].keyWindow);
}

// A toolbar an app made itself, with more in it than the system of today would put side by side:
// where each item lies, and whether any is taken away.
//
//   fw.crowd.<row>.<width>   five buttons of that width, 50 high, in a bar of 50 by the screen's
//                            width: `row` with a flexible space before each and after the last,
//                            `tight` with no space, `fixed` with fixed ones of 10 between them
//   fw.crowd.high.<height>   three buttons 50 wide of that height
//   fw.crowd.low.<height>    the same in a bar 44 high
//   fw.crowd.placed          three buttons whose frames begin at 10,4
//   fw.crowd.words.<count>   items of text, and fw.crowd.icons.<count> of the system's icons, with
//                            flexible spaces
//   fw.crowd.later           the items of `row.50` changed for three others, and back
// "lie" is each item's view in the bar; an item that is in no window or hidden says so.
#import <UIKit/UIKit.h>
#import "fw_common.h"
#import "runner.h"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static UIBarButtonItem *crowdSpace(UIBarButtonSystemItem kind, CGFloat w) {
    UIBarButtonItem *const i = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:kind target:nil action:NULL];
    if (w > 0) i.width = w;
    return i;
}
static UIBarButtonItem *crowdButton(CGRect f) {
    UIButton *const b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = f;
    b.backgroundColor = [UIColor redColor];
    return [[UIBarButtonItem alloc] initWithCustomView:b];
}
static NSArray *crowdItems(NSString *how, CGFloat n) {
    NSMutableArray *const items = [NSMutableArray array];
    BOOL const five = [@[@"row", @"tight", @"fixed"] containsObject:how], words = [how isEqual:@"words"];
    NSUInteger const count = five ? 5 : words || [how isEqual:@"icons"] ? (NSUInteger)n : 3;
    for (NSUInteger i = 0; i < count; i++) {
        if ([how isEqual:@"fixed"] && i) [items addObject:crowdSpace(UIBarButtonSystemItemFixedSpace, 10)];
        if (![how isEqual:@"fixed"] && ![how isEqual:@"tight"]) [items addObject:crowdSpace(UIBarButtonSystemItemFlexibleSpace, 0)];
        if (five) [items addObject:crowdButton(CGRectMake(0, 0, n, 50))];
        else if (words) [items addObject:[[UIBarButtonItem alloc] initWithTitle:@"Words" style:UIBarButtonItemStyleBordered target:nil action:NULL]];
        else if ([how isEqual:@"icons"]) [items addObject:[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemTrash target:nil action:NULL]];
        else if ([how isEqual:@"placed"]) [items addObject:crowdButton(CGRectMake(10, 4, 50, 36))];
        else [items addObject:crowdButton(CGRectMake(0, 0, 50, n))];
    }
    if (![how isEqual:@"fixed"] && ![how isEqual:@"tight"]) [items addObject:crowdSpace(UIBarButtonSystemItemFlexibleSpace, 0)];
    return items;
}
static NSString *crowdSays(UIToolbar *bar) {
    [bar.window layoutIfNeeded];
    NSMutableArray *const at = [NSMutableArray array];
    for (UIBarButtonItem *i in bar.items) {
        UIView *v = i.customView;
        if (!v) @try { v = [i valueForKey:@"view"]; } @catch (NSException *e) { v = nil; }
        if (![v isKindOfClass:[UIView class]]) continue;
        CGRect const r = [v convertRect:v.bounds toView:bar];
        BOOL hidden = NO;
        for (UIView *up = v; up; up = up.superview) hidden |= up.hidden || up.alpha < 0.01;
        [at addObject:[NSString stringWithFormat:@"%g,%g %gx%g%@", round(r.origin.x * 2) / 2, round(r.origin.y * 2) / 2,
                                                 round(r.size.width * 2) / 2, round(r.size.height * 2) / 2,
                                                 !v.window ? @" nowhere" : hidden ? @" hidden" : @""]];
    }
    return DPJObject(@"bar", DPJStr(NSStringFromCGSize(bar.bounds.size)), @"lie", DPJStr([at componentsJoinedByString:@" | "]), nil);
}
static void crowdEach(DPCase *c, NSArray *hows, NSUInteger i, UIWindow *probes) {
    if (i >= hows.count) { [probes makeKeyAndVisible]; return; }
    NSArray *const words = [hows[i] componentsSeparatedByString:@"."];
    NSString *const how = words[0];
    CGFloat const n = words.count > 1 ? [words[1] doubleValue] : 50;
    UIWindow *const w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *const page = [UIViewController new];
    w.rootViewController = page;
    page.view.backgroundColor = [UIColor whiteColor];
    UIToolbar *const bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 200, page.view.bounds.size.width, [how isEqual:@"low"] ? 44 : 50)];
    bar.barStyle = UIBarStyleBlack;
    [page.view addSubview:bar];
    BOOL const later = [how isEqual:@"later"];
    bar.items = later ? crowdItems(@"row", 50) : crowdItems(how, n);
    [w makeKeyAndVisible];
    void (^const next)(void) = ^{ w.hidden = YES; crowdEach(c, hows, i + 1, probes); };
    DPAfter(c, 0.5, ^{
        DPReport(c, [@"fw.crowd." stringByAppendingString:hows[i]].UTF8String, YES, nil, crowdSays(bar));
        if (!later) { next(); return; }
        NSArray *const first = bar.items;
        bar.items = crowdItems(@"high", 44);
        DPAfter(c, 0.5, ^{
            DPReport(c, "fw.crowd.later.three", YES, nil, crowdSays(bar));
            [bar setItems:first animated:YES];
            DPAfter(c, 0.9, ^{
                DPReport(c, "fw.crowd.later.back", YES, nil, crowdSays(bar));
                next();
            });
        });
    });
}
static void crowd(DPCase *c, NSArray *hows) { crowdEach(c, hows, 0, [UIApplication sharedApplication].keyWindow); }

DP_CASE(fw_crowded_toolbar_row, device) {
    crowd(c, @[@"row.40", @"row.50", @"row.56", @"row.60", @"row.64", @"row.70", @"tight.50", @"tight.64", @"tight.70", @"fixed.50", @"fixed.60"]);
}
DP_CASE(fw_crowded_toolbar_kinds, device) {
    crowd(c, @[@"high.30", @"high.44", @"high.50", @"high.60", @"low.50", @"low.44", @"placed", @"words.4", @"words.6", @"icons.6", @"icons.9"]);
}
DP_CASE(fw_crowded_toolbar_later, device) { crowd(c, @[@"later"]); }

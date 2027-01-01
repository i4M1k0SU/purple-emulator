// What becomes of a view an app gives a bar as an item's: the size and the place it has in the
// bar, by what it is, and as its frame is changed.
//
//   fw.itemview.<bar>.<what>   a navigation bar's left and right item, or two of a toolbar's with
//                              flexible spaces; both bars 44 high and 320 across; `title`, the first
//                              as the title of a navigation bar with nothing else in it
//   <what>: plain, button (empty), image, back (a button with a picture of 24x18, or with one for its
//           ground), picture (an image view of it), label, field, segments, switch, slider: framed
//           50x30; tall 50x60, wide 200x30 (two do not fit), empty 0x0
// Each answers the two views' places "before", framed 50x30 as the items are made; "framed" 80x20 by
// the app once it is shown; "late", where the items were made of views of no size that were framed
// 50x30 before the bar was shown; and "fitted", after a -sizeToFit.
#import <UIKit/UIKit.h>
#import "fw_common.h"
#import "runner.h"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static UIImage *itemPicture(void) {
    UIGraphicsBeginImageContext(CGSizeMake(24, 18));
    [[UIColor redColor] setFill];
    UIRectFill(CGRectMake(0, 0, 24, 18));
    UIImage *const made = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return made;
}
static UIView *itemView(NSString *what) {
    if ([@[@"button", @"image", @"back"] containsObject:what]) {
        UIButton *const b = [UIButton buttonWithType:UIButtonTypeCustom];
        if ([what isEqual:@"image"]) [b setImage:itemPicture() forState:UIControlStateNormal];
        if ([what isEqual:@"back"]) [b setBackgroundImage:itemPicture() forState:UIControlStateNormal];
        return b;
    }
    if ([what isEqual:@"picture"]) return [[UIImageView alloc] initWithImage:itemPicture()];
    if ([what isEqual:@"label"]) { UILabel *const l = [UILabel new]; l.text = @"Words"; return l; }
    if ([what isEqual:@"field"]) return [UITextField new];
    if ([what isEqual:@"segments"]) return [[UISegmentedControl alloc] initWithItems:@[@"A", @"B"]];
    if ([what isEqual:@"switch"]) return [UISwitch new];
    if ([what isEqual:@"slider"]) return [UISlider new];
    return [UIView new];
}
static UIBarButtonItem *itemGap(void) {
    return [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:NULL];
}
static NSString *itemPlaces(NSArray *views, UIView *bar) {
    [bar.window layoutIfNeeded];
    if (![views[1] superview]) views = @[views[0]];
    NSMutableArray *const at = [NSMutableArray array];
    for (UIView *v in views) {
        CGRect const r = [v convertRect:v.bounds toView:bar];
        [at addObject:[NSString stringWithFormat:@"%g,%g %gx%g%@", round(r.origin.x), round(r.origin.y * 2) / 2, round(r.size.width),
                                                 round(r.size.height), v.window ? @"" : @" nowhere"]];
    }
    return [at componentsJoinedByString:@" | "];
}
static UIView *itemBar(BOOL nav, BOOL title, NSArray *views, UIWindow *w) {
    UIBarButtonItem *const a = [[UIBarButtonItem alloc] initWithCustomView:views[0]], *const b = [[UIBarButtonItem alloc] initWithCustomView:views[1]];
    if (nav) {
        UINavigationBar *const bar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 100, 320, 44)];
        UINavigationItem *const in = [[UINavigationItem alloc] initWithTitle:@"T"];
        if (title) in.titleView = views[0];
        if (!title) in.leftBarButtonItem = a;
        if (!title) in.rightBarButtonItem = b;
        bar.items = @[in];
        [w.rootViewController.view addSubview:bar];
        return bar;
    }
    UIToolbar *const bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 200, 320, 44)];
    bar.items = @[itemGap(), a, itemGap(), b, itemGap()];
    [w.rootViewController.view addSubview:bar];
    return bar;
}
static void itemEach(DPCase *c, NSArray *hows, NSUInteger i, UIWindow *probes) {
    if (i >= hows.count) { [probes makeKeyAndVisible]; return; }
    NSArray *const words = [hows[i] componentsSeparatedByString:@"."];
    BOOL const title = [words[0] isEqual:@"title"], nav = title || [words[0] isEqual:@"nav"];
    NSString *const what = words[1];
    CGSize const s = [what isEqual:@"tall"] ? CGSizeMake(50, 60) : [what isEqual:@"wide"] ? CGSizeMake(200, 30) : [what isEqual:@"empty"] ? CGSizeZero : CGSizeMake(50, 30);
    UIWindow *const w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    w.rootViewController = [UIViewController new];
    w.rootViewController.view.backgroundColor = [UIColor whiteColor];
    NSArray *const first = @[itemView(what), itemView(what)], *const late = @[itemView(what), itemView(what)];
    for (UIView *v in first) v.frame = (CGRect){CGPointZero, s};
    for (UIView *v in late) v.frame = CGRectZero;
    UIView *const bar = itemBar(nav, title, first, w), *const other = itemBar(nav, title, late, w);
    other.frame = CGRectOffset(other.frame, 0, 60);
    for (UIView *v in late) v.frame = (CGRect){CGPointZero, s};
    [w makeKeyAndVisible];
    DPAfter(c, 0.35, ^{
        NSString *const before = itemPlaces(first, bar), *const later = itemPlaces(late, other);
        for (UIView *v in first) { CGRect f = v.frame; f.size = CGSizeMake(80, 20); v.frame = f; }
        DPAfter(c, 0.2, ^{
            NSString *const framed = itemPlaces(first, bar);
            for (UIView *v in first) [v sizeToFit];
            DPAfter(c, 0.2, ^{
                DPReport(c, [@"fw.itemview." stringByAppendingString:hows[i]].UTF8String, YES, nil,
                         DPJObject(@"before", DPJStr(before), @"late", DPJStr(later), @"framed", DPJStr(framed), @"fitted", DPJStr(itemPlaces(first, bar)), nil));
                w.hidden = YES;
                itemEach(c, hows, i + 1, probes);
            });
        });
    });
}
static void items(DPCase *c, NSString *bar, NSArray *whats) {
    NSMutableArray *const hows = [NSMutableArray array];
    for (NSString *what in whats) [hows addObject:[NSString stringWithFormat:@"%@.%@", bar, what]];
    itemEach(c, hows, 0, [UIApplication sharedApplication].keyWindow);
}
DP_CASE(fw_itemview_nav_one, device) { items(c, @"nav", @[@"plain", @"button", @"image", @"back", @"picture", @"label", @"field"]); }
DP_CASE(fw_itemview_nav_two, device) { items(c, @"nav", @[@"segments", @"switch", @"slider", @"tall", @"wide", @"empty"]); }
DP_CASE(fw_itemview_title, device) { items(c, @"title", @[@"plain", @"button", @"back", @"picture", @"label", @"field", @"tall", @"wide"]); }
DP_CASE(fw_itemview_tool_one, device) { items(c, @"tool", @[@"plain", @"button", @"image", @"back", @"picture", @"label", @"field"]); }
DP_CASE(fw_itemview_tool_two, device) { items(c, @"tool", @[@"segments", @"switch", @"slider", @"tall", @"wide", @"empty"]); }

// A navigation controller's toolbar: where it stands, whose view it is in, where the page
// above it ends and where its items lie.
//
//   fw.foot.<how>           0.6 s after the window is shown
//   fw.foot.<how>.<then>    0.9 s after what was done to it
//
// The items carry views of a size of their own (30x20) where nothing else is said, which say
// where UIKit put them: `two` has two and nothing between them, `middle` a flexible space
// between, `fixed` a fixed one of 50, `one` a single item, `wide` one of 280x30, `words` two
// of text, `three` text, a flexible space and an icon; `none` is a page without items. `table`
// is a table's controller, `tabs` a navigation controller in a tab, `black` a bar of that style,
// `own` one the app put a view of its own into, `hides` a page that hides its bottom bar when
// it is pushed.
//
//   fw.foot.sizes           what the bars of the system say they fit, with and without a width
//   fw.foot.across.<how>    the same page in an app that is in landscape, in the controller's view:
//                           for a bundle whose plist names the landscapes alone
#import <UIKit/UIKit.h>
#import "fw_common.h"
#import "runner.h"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static BOOL footAcross;
@interface FWFootPage : UIViewController
@end
@implementation FWFootPage
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)to { return footAcross ? UIInterfaceOrientationIsLandscape(to) : to == UIInterfaceOrientationPortrait; }
@end
@interface FWFootTable : UITableViewController
@end
@implementation FWFootTable
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return 40; }
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)p {
    return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
}
@end

static UIBarButtonItem *footView(CGFloat w, CGFloat h) {
    UIView *const v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    v.backgroundColor = [UIColor redColor];
    return [[UIBarButtonItem alloc] initWithCustomView:v];
}
static UIBarButtonItem *footSpace(UIBarButtonSystemItem kind, CGFloat w) {
    UIBarButtonItem *const i = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:kind target:nil action:NULL];
    if (w > 0) i.width = w;
    return i;
}
static UIBarButtonItem *footText(NSString *s) {
    return [[UIBarButtonItem alloc] initWithTitle:s style:UIBarButtonItemStyleBordered target:nil action:NULL];
}
static NSArray *footItems(NSString *how) {
    if ([how isEqual:@"none"]) return nil;
    if ([how isEqual:@"two"]) return @[footView(30, 20), footView(30, 20)];
    if ([how isEqual:@"fixed"]) return @[footView(30, 20), footSpace(UIBarButtonSystemItemFixedSpace, 50), footView(30, 20)];
    if ([how isEqual:@"one"]) return @[footView(30, 20)];
    if ([how isEqual:@"wide"]) return @[footView(280, 30)];
    if ([how isEqual:@"words"]) return @[footText(@"Left"), footText(@"Other")];
    if ([how isEqual:@"three"])
        return @[footText(@"Left"), footSpace(UIBarButtonSystemItemFlexibleSpace, 0),
                 [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemTrash target:nil action:NULL]];
    return @[footView(30, 20), footSpace(UIBarButtonSystemItemFlexibleSpace, 0), footView(30, 20)];
}
static NSString *footRect(UIView *v, UIWindow *w) {
    if (!v) return @"-";
    CGRect const r = [v convertRect:v.bounds toView:w];
    return [NSString stringWithFormat:@"%g,%g %gx%g%@", r.origin.x, r.origin.y, r.size.width, r.size.height, v.window == w ? @"" : @" nowhere"];
}
static NSString *footIn(UIView *v, UIView *of) {
    CGRect const r = [v convertRect:v.bounds toView:of];
    return [NSString stringWithFormat:@"%g,%g %gx%g", r.origin.x, r.origin.y, r.size.width, r.size.height];
}
static NSString *footSize(CGSize s) { return [NSString stringWithFormat:@"%gx%g", s.width, s.height]; }
static NSString *footSays(UIWindow *w, UINavigationController *nav) {
    [w layoutIfNeeded];
    UIToolbar *const bar = nav.toolbar;
    UIViewController *const page = nav.topViewController;
    NSMutableArray *const at = [NSMutableArray array];
    for (UIBarButtonItem *i in bar.items) {
        UIView *v = i.customView;
        if (!v) @try { v = [i valueForKey:@"view"]; } @catch (NSException *e) { v = nil; }
        if ([v isKindOfClass:[UIView class]]) [at addObject:footRect(v, w)];
    }
    return DPJObject(@"bar", DPJStr([footRect(bar, w) stringByAppendingString:nav.toolbarHidden ? @" hidden" : @""]),
                     @"in", DPJStr(bar.superview == nav.view ? @"the controller's view" : bar.superview ? NSStringFromClass([bar.superview class]) : @"nothing"),
                     @"over the page", DPJBool([nav.view.subviews indexOfObject:bar] != NSNotFound
                         && [nav.view.subviews indexOfObject:bar] > 0),
                     @"page", DPJStr(footRect(page.view, w)),
                     @"items", DPJStr([NSString stringWithFormat:@"%lu, of the page %lu", (unsigned long)bar.items.count, (unsigned long)page.toolbarItems.count]),
                     @"lie", DPJStr([at componentsJoinedByString:@" | "]),
                     @"style", DPJStr([NSString stringWithFormat:@"%ld %@", (long)bar.barStyle, bar.translucent ? @"clear" : @"solid"]), nil);
}

static void footEach(DPCase *c, NSArray *hows, NSUInteger i, UIWindow *probes) {
    if (i >= hows.count) { [probes makeKeyAndVisible]; return; }
    NSArray *const words = [hows[i] componentsSeparatedByString:@"."];
    NSString *const how = words[0], *const then = words.count > 1 ? words[1] : nil;
    UIWindow *const w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *const page = [how isEqual:@"table"] ? [[FWFootTable alloc] initWithStyle:UITableViewStylePlain] : [FWFootPage new];
    page.title = @"Page";
    page.toolbarItems = footItems(how);
    UINavigationController *const nav = [[UINavigationController alloc] initWithRootViewController:page];
    if ([how isEqual:@"black"]) nav.toolbar.barStyle = UIBarStyleBlack;
    if (![then isEqual:@"shown"] && ![then isEqual:@"slides"]) nav.toolbarHidden = NO;
    UIViewController *root = nav;
    if ([how isEqual:@"tabs"]) { UITabBarController *const t = [UITabBarController new]; t.viewControllers = @[nav]; root = t; }
    w.rootViewController = root;
    [w makeKeyAndVisible];
    UILabel *const own = [[UILabel alloc] initWithFrame:CGRectMake(100, 10, 120, 24)];
    if ([how isEqual:@"own"]) [nav.toolbar addSubview:own];
    DPAfter(c, 0.6, ^{
        NSString *said = footSays(w, nav);
        if ([how isEqual:@"own"]) said = [NSString stringWithFormat:@"[%@,%@]", said, DPJStr(footRect(own, w))];
        DPReport(c, [NSString stringWithFormat:@"fw.foot.%@", how].UTF8String, YES, nil, said);
        if ([then isEqual:@"shown"]) nav.toolbarHidden = NO;
        if ([then isEqual:@"slides"]) [nav setToolbarHidden:NO animated:YES];
        if ([then isEqual:@"away"]) [nav setToolbarHidden:YES animated:YES];
        if ([then isEqual:@"others"]) page.toolbarItems = footItems(@"two");
        if ([then isEqual:@"slide"]) [page setToolbarItems:footItems(@"two") animated:YES];
        if ([then isEqual:@"set"]) @try { nav.toolbar.items = footItems(@"two"); } @catch (NSException *e) { NSLog(@"%@", e); }
        if ([then isEqual:@"pushed"] || [then isEqual:@"hides"] || [then isEqual:@"back"]) {
            FWFootPage *const next = [FWFootPage new];
            next.title = @"Next";
            next.toolbarItems = footItems(@"two");
            next.hidesBottomBarWhenPushed = ![then isEqual:@"pushed"];
            [nav pushViewController:next animated:![then isEqual:@"back"]];
            if ([then isEqual:@"back"]) (void)[[nav popViewControllerAnimated:YES] class];
        }
        DPAfter(c, then ? 0.9 : 0.01, ^{
            if (then) DPReport(c, [NSString stringWithFormat:@"fw.foot.%@.%@", how, then].UTF8String, YES, nil, footSays(w, nav));
            w.hidden = YES;
            footEach(c, hows, i + 1, probes);
        });
    });
}

static void foot(DPCase *c, NSArray *hows) { footEach(c, hows, 0, [UIApplication sharedApplication].keyWindow); }

static NSString *footFits(UIView *bar) {
    return [NSString stringWithFormat:@"%@, %@", footSize([bar sizeThatFits:CGSizeZero]), footSize([bar sizeThatFits:CGSizeMake(200, 10)])];
}
DP_CASE(fw_nav_toolbar_across, device) {
    UIWindow *const w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds], *const probes = [UIApplication sharedApplication].keyWindow;
    footAcross = YES;
    __block void (^each)(NSUInteger) = nil;
    NSArray *const hows = @[@"middle", @"words", @"tabs"];
    void (^const run)(NSUInteger) = ^(NSUInteger i) {
        if (i >= hows.count) { w.hidden = YES; [probes makeKeyAndVisible]; each = nil; footAcross = NO; return; }
        UIViewController *const page = [FWFootPage new];
        page.title = @"Page";
        page.toolbarItems = footItems(hows[i]);
        UINavigationController *const nav = [[UINavigationController alloc] initWithRootViewController:page];
        nav.toolbarHidden = NO;
        UIViewController *root = nav;
        if ([hows[i] isEqual:@"tabs"]) { UITabBarController *const t = [UITabBarController new]; t.viewControllers = @[nav]; root = t; }
        w.rootViewController = root;
        [w makeKeyAndVisible];
        DPAfter(c, 0.6, ^{
            [w layoutIfNeeded];
            UIView *const in = nav.view;
            NSMutableArray *const at = [NSMutableArray array];
            for (UIBarButtonItem *item in nav.toolbar.items) if (item.customView) [at addObject:footIn(item.customView, in)];
            DPReport(c, [@"fw.foot.across." stringByAppendingString:hows[i]].UTF8String, YES, nil,
                     DPJObject(@"controller", DPJStr(footIn(in, in)), @"navigation bar", DPJStr(footIn(nav.navigationBar, in)),
                               @"bar", DPJStr(footIn(nav.toolbar, in)), @"page", DPJStr(footIn(page.view, in)),
                               @"tabs", DPJStr(nav.tabBarController ? footIn(nav.tabBarController.tabBar, in) : @"-"),
                               @"lie", DPJStr([at componentsJoinedByString:@" | "]),
                               @"fits", DPJStr(footFits(nav.toolbar)), nil));
            each(i + 1);
        });
    };
    each = run;
    run(0);
}
DP_CASE(fw_nav_toolbar_sizes, device) {
    UIToolbar *const tools = [UIToolbar new], *const sized = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 200, 60)];
    [sized sizeToFit];
    DPReport(c, "fw.foot.sizes", YES, nil,
             DPJObject(@"toolbar", DPJStr(footFits(tools)), @"sized to fit", DPJStr(footSize(sized.bounds.size)),
                       @"navigation bar", DPJStr(footFits([UINavigationBar new])), @"tab bar", DPJStr(footFits([UITabBar new])),
                       @"search bar", DPJStr(footFits([UISearchBar new])), nil));
}
DP_CASE(fw_nav_toolbar, device) {
    foot(c, @[@"two", @"middle", @"fixed", @"one", @"wide", @"words", @"three", @"none", @"table", @"tabs", @"black", @"own"]);
}
DP_CASE(fw_nav_toolbar_then, device) {
    foot(c, @[@"middle.shown", @"middle.slides", @"middle.away", @"middle.others", @"middle.slide", @"middle.set", @"middle.pushed",
              @"middle.hides", @"middle.back"]);
}

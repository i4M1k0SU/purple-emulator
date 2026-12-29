// What a table shows where it has no rows, and what an app's background view
// does to that (device).
//   fw.tableground.<style>.<how>   for a plain and a grouped table: `made` as it
//                                  is made, `view` with a clear view as its
//                                  backgroundView, `gone` with that taken away,
//                                  `clear` with a clear backgroundColor
//   fw.tableground.grouped.<how>   a new one each: `nil` with no background view
//                                  given at once, `named` with the grouped
//                                  colour set and then a clear view, `coloured`
//                                  with red set and then a clear view
//   fw.tableground.of.<controller>   the backgroundColor of the view a controller
//                                  made for itself, once in the window, and the
//                                  pixel at its middle with a clear page in it
// `colour` is its backgroundColor and `seen` the pixel at its middle, over a
// window of green: 0,255,0 is a table that shows what is behind it. `cell` is
// the pixel at the middle of a row with nothing in it.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *groundWindow;
static UITableView *groundTable;

@interface DPGroundRows : NSObject <UITableViewDataSource>
@end
@implementation DPGroundRows
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return 1; }
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)p {
    return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
}
@end

static NSString *groundPixel(CGFloat x, CGFloat y) {
    uint8_t px[4] = {0, 0, 0, 0};
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, 1, 1, 8, 4, rgb, kCGImageAlphaPremultipliedLast);
    CGContextTranslateCTM(ctx, -x, -y);
    [groundWindow.layer renderInContext:ctx];
    CGContextRelease(ctx);
    CGColorSpaceRelease(rgb);
    return [NSString stringWithFormat:@"%d,%d,%d", px[0], px[1], px[2]];
}

static NSString *groundColour(UIColor *colour) {
    if (!colour) return @"none";
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![colour getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat w = 0;
        if (![colour getWhite:&w alpha:&a]) return @"a pattern";
        r = g = b = w;
    }
    return [NSString stringWithFormat:@"%.2f %.2f %.2f %.2f", r, g, b, a];
}

static void groundSay(DPCase *c, const char *style, const char *how) {
    [groundWindow layoutIfNeeded];
    const CGFloat h = groundWindow.bounds.size.height;
    DPReport(c, [NSString stringWithFormat:@"fw.tableground.%s.%s", style, how].UTF8String, YES, nil,
             DPJObject(@"colour", DPJStr(groundColour(groundTable.backgroundColor)), @"seen",
                       DPJStr(groundPixel(160, h - 90)), @"cell",
                       DPJStr(groundPixel(160, CGRectGetMidY([groundTable rectForRowAtIndexPath:[NSIndexPath indexPathForRow:0
                                                                                                    inSection:0]]))), nil));
}

DP_CASE(fw_table_ground, device) {
    groundWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    groundWindow.backgroundColor = [UIColor colorWithRed:0 green:1 blue:0 alpha:1];
    groundWindow.rootViewController = [UIViewController new];
    groundWindow.rootViewController.view.backgroundColor = [UIColor clearColor];
    [groundWindow makeKeyAndVisible];
    static DPGroundRows *rows;
    rows = [DPGroundRows new];
    double at = 0.5;
    for (int style = 0; style < 2; style++) {
        const char *name = style ? "grouped" : "plain";
        DPAfter(c, at, ^{
            [groundTable removeFromSuperview];
            groundTable = [[UITableView alloc] initWithFrame:groundWindow.bounds style:(UITableViewStyle)style];
            groundTable.separatorStyle = UITableViewCellSeparatorStyleNone;
            groundTable.dataSource = rows;
            [groundWindow.rootViewController.view addSubview:groundTable];
        });
        DPAfter(c, at + 0.4, ^{
            groundSay(c, name, "made");
            UIView *clear = [UIView new];
            clear.backgroundColor = [UIColor clearColor];
            groundTable.backgroundView = clear;
            [groundTable reloadData];
        });
        DPAfter(c, at + 0.8, ^{
            groundSay(c, name, "view");
            groundTable.backgroundView = nil;
            [groundTable reloadData];
        });
        DPAfter(c, at + 1.2, ^{
            groundSay(c, name, "gone");
            groundTable.backgroundColor = [UIColor clearColor];
            [groundTable reloadData];
        });
        DPAfter(c, at + 1.6, ^{ groundSay(c, name, "clear"); });
        at += 2;
    }
    NSArray *ways = @[ @"nil", @"named", @"coloured" ];
    for (NSString *how in ways) {
        DPAfter(c, at, ^{
            [groundTable removeFromSuperview];
            groundTable = [[UITableView alloc] initWithFrame:groundWindow.bounds style:UITableViewStyleGrouped];
            groundTable.separatorStyle = UITableViewCellSeparatorStyleNone;
            groundTable.dataSource = rows;
            [groundWindow.rootViewController.view addSubview:groundTable];
            UIView *clear = [UIView new];
            clear.backgroundColor = [UIColor clearColor];
            const NSUInteger way = [ways indexOfObject:how];
            if (way == 1) groundTable.backgroundColor = [UIColor groupTableViewBackgroundColor];
            if (way == 2) groundTable.backgroundColor = [UIColor redColor];
            groundTable.backgroundView = way ? clear : nil;
        });
        DPAfter(c, at + 0.4, ^{ groundSay(c, "grouped", how.UTF8String); });
        at += 0.5;
    }
    UIViewController * (^page)(void) = ^{
        UIViewController *made = [UIViewController new];
        made.view.backgroundColor = [UIColor clearColor];
        return made;
    };
    UITabBarController *tabs = [UITabBarController new];
    tabs.viewControllers = @[ page() ];
    UITabBarController *both = [UITabBarController new];
    both.viewControllers = @[ [[UINavigationController alloc] initWithRootViewController:page()] ];
    NSArray *all = @[
        @[ @"plain", [UIViewController new] ], @[ @"navigation", [[UINavigationController alloc] initWithRootViewController:page()] ],
        @[ @"tabs", tabs ], @[ @"tabs-navigation", both ],
        @[ @"table", [[UITableViewController alloc] initWithStyle:UITableViewStylePlain] ],
        @[ @"page", [[UIPageViewController alloc] initWithTransitionStyle:UIPageViewControllerTransitionStylePageCurl
                                                    navigationOrientation:UIPageViewControllerNavigationOrientationHorizontal
                                                                  options:nil] ],
    ];
    static NSArray *held;
    held = all;
    for (NSArray *one in all) {
        DPAfter(c, at, ^{ groundWindow.rootViewController = one[1]; });
        at += 0.5;
        DPAfter(c, at, ^{
            UIView *view = [one[1] view];
            DPReport(c, [@"fw.tableground.of." stringByAppendingString:one[0]].UTF8String, YES, nil,
                     DPJObject(@"colour", DPJStr(groundColour(view.backgroundColor)), @"seen",
                               DPJStr(groundPixel(160, groundWindow.bounds.size.height / 2)), nil));
        });
        at += 0.1;
    }
    // A page controller with no page raises as the device is turned, in a hidden window too.
    DPAfter(c, at, ^{
        groundWindow.hidden = YES;
        groundWindow.rootViewController = nil;
    });
}

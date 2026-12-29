// What colours a bar is drawn in (device). Before iOS 7 a bar's tintColor was the
// bar's own colour, and its items' text was white; from iOS 7 on it is the items'
// and the bar's own is barTintColor.
//   fw.barcolours.<bar>.<how>   half a second after it is shown
// <bar> is `nav`, a navigation bar, `tool`, a toolbar, or `search`, a search bar,
// each 320x44 over a red view of its own; `held`, a navigation controller's bar.
// <how> is `plain`, `black` style 1, `blackclear` style 2, `clear` translucent,
// `tint` a dark green tintColor, `tintclear` the same and translucent, `tintblack`
// the same and style 1, `tintnone` and `tinthalf` the same at an alpha of 0 and of
// a half, `ground` a dark green backgroundColor, `picture` a dark green background
// picture.
// `top`, `middle` and `foot` are the colour of the bar's window one point below its
// top edge, 8 and one above its foot, at a place no item or title is, as r g b;
// `text` and `button` the brightest and the darkest of what is drawn where the title
// and the item are.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *barColoursWindow;
static UIView *barColoursBar;
static UINavigationController *barColoursNav;

static const CGFloat kBarColoursAt = 100;

static UIImage *barColoursPicture(UIColor *colour) {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(320, 44), YES, 1);
    [colour setFill];
    UIRectFill(CGRectMake(0, 0, 320, 44));
    UIImage *made = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return made;
}

static void barColoursShow(NSString *kind, NSString *how) {
    barColoursWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *page = [UIViewController new];
    page.view.backgroundColor = [UIColor redColor];
    UIColor *green = [UIColor colorWithRed:0 green:0.4 blue:0 alpha:1];
    UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithTitle:@"HHHHHH" style:UIBarButtonItemStyleBordered target:nil action:NULL];
    const CGRect frame = CGRectMake(0, kBarColoursAt, 320, 44);
    barColoursNav = nil;
    if ([kind isEqualToString:@"held"]) {
        page.title = @"HHHHHH";
        page.navigationItem.rightBarButtonItem = item;
        barColoursNav = [[UINavigationController alloc] initWithRootViewController:page];
        barColoursBar = barColoursNav.navigationBar;
    } else if ([kind isEqualToString:@"nav"]) {
        UINavigationBar *bar = [[UINavigationBar alloc] initWithFrame:frame];
        UINavigationItem *title = [[UINavigationItem alloc] initWithTitle:@"HHHHHH"];
        title.rightBarButtonItem = item;
        bar.items = @[ title ];
        barColoursBar = bar;
    } else if ([kind isEqualToString:@"tool"]) {
        UIToolbar *bar = [[UIToolbar alloc] initWithFrame:frame];
        UIBarButtonItem *space = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:NULL];
        bar.items = @[ space, item ];
        barColoursBar = bar;
    } else {
        barColoursBar = [[UISearchBar alloc] initWithFrame:frame];
    }
    UINavigationBar *any = (UINavigationBar *)barColoursBar;
    if ([how isEqualToString:@"black"] || [how isEqualToString:@"tintblack"]) any.barStyle = UIBarStyleBlack;
    if ([how isEqualToString:@"blackclear"]) any.barStyle = UIBarStyleBlackTranslucent;
    if ([how isEqualToString:@"clear"] || [how isEqualToString:@"tintclear"]) any.translucent = YES;
    if ([how hasPrefix:@"tint"]) any.tintColor = green;
    if ([how isEqualToString:@"tintnone"]) any.tintColor = [green colorWithAlphaComponent:0];
    if ([how isEqualToString:@"tinthalf"]) any.tintColor = [green colorWithAlphaComponent:0.5];
    if ([how isEqualToString:@"ground"]) any.backgroundColor = green;
    if ([how isEqualToString:@"picture"]) {
        if ([kind isEqualToString:@"tool"])
            [(UIToolbar *)barColoursBar setBackgroundImage:barColoursPicture(green) forToolbarPosition:UIToolbarPositionAny barMetrics:UIBarMetricsDefault];
        else if ([kind isEqualToString:@"search"])
            [(UISearchBar *)barColoursBar setBackgroundImage:barColoursPicture(green)];
        else
            [any setBackgroundImage:barColoursPicture(green) forBarMetrics:UIBarMetricsDefault];
    }
    if (barColoursNav) {
        barColoursWindow.rootViewController = barColoursNav;
    } else {
        [page.view addSubview:barColoursBar];
        barColoursWindow.rootViewController = page;
    }
    [barColoursWindow makeKeyAndVisible];
}

static NSString *barColoursOf(const uint8_t *p) {
    return [NSString stringWithFormat:@"%d %d %d", p[0], p[1], p[2]];
}

static void barColoursSaid(DPCase *c, NSString *name) {
    [barColoursWindow layoutIfNeeded];
    const CGRect bar = [barColoursBar convertRect:barColoursBar.bounds toView:barColoursWindow];
    const int width = 320, height = (int)bar.size.height;
    uint8_t *pixels = calloc(1, (size_t)(width * height * 4));
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef into = CGBitmapContextCreate(pixels, (size_t)width, (size_t)height, 8, (size_t)width * 4, space, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    CGContextTranslateCTM(into, 0, height);
    CGContextScaleCTM(into, 1, -1);
    CGContextTranslateCTM(into, 0, -bar.origin.y);
    UIGraphicsPushContext(into);
    [barColoursWindow drawViewHierarchyInRect:barColoursWindow.bounds afterScreenUpdates:YES];
    UIGraphicsPopContext();
    const uint8_t *(^at)(int, int) = ^(int x, int y) { return (const uint8_t *)pixels + (y * width + x) * 4; };
    NSString *(^span)(int, int) = ^(int from, int to) {
        const uint8_t *least = at(from, 0), *most = least;
        for (int y = 8; y < height - 8; ++y)
            for (int x = from; x < to; ++x) {
                const uint8_t *p = at(x, y);
                if (p[0] + p[1] + p[2] < least[0] + least[1] + least[2]) least = p;
                if (p[0] + p[1] + p[2] > most[0] + most[1] + most[2]) most = p;
            }
        return [NSString stringWithFormat:@"%@, %@", barColoursOf(most), barColoursOf(least)];
    };
    DPReport(c, name.UTF8String, YES, nil,
             DPJObject(@"top", DPJStr(barColoursOf(at(60, 1))), @"middle", DPJStr(barColoursOf(at(60, height / 2))),
                       @"foot", DPJStr(barColoursOf(at(60, height - 2))), @"text", DPJStr(span(130, 190)),
                       @"button", DPJStr(span(250, 315)), nil));
    CGContextRelease(into);
    free(pixels);
}

DP_CASE(fw_bar_colours, device) {
    double at = 0.3;
    for (NSString *kind in @[ @"held", @"nav", @"tool", @"search" ])
        for (NSString *how in @[ @"plain", @"black", @"blackclear", @"clear", @"tint", @"tintclear", @"tintblack", @"tintnone", @"tinthalf", @"ground", @"picture" ]) {
            DPAfter(c, at, ^{ barColoursShow(kind, how); });
            DPAfter(c, at + 0.5, ^{ barColoursSaid(c, [NSString stringWithFormat:@"fw.barcolours.%@.%@", kind, how]); });
            at += 0.7;
        }
    DPAfter(c, at, ^{ barColoursWindow.hidden = YES; });
}

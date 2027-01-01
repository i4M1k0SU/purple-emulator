// What becomes of a control's parts as an app that walked its views changes them (device).
//   fw.changed.dots.*       a page control's: what each is, its frame, its picture's size and how
//                           much of it is there, as made, on another page, after an app gave one
//                           a picture and a size of its own, and after more pages
//   fw.changed.segments.*   a segmented control's, left to right by the place in the list: whether
//                           it is a control's and answers -isSelected, what -isSelected says, as
//                           made, with another chosen, and once one was given a tint
//   fw.changed.picker.*     a picker's of one, two and three columns: how many, and what kinds
//   fw.changed.progress.*   a progress view's: what is seen at its left and its right as made and
//                           once each of its two was given a picture
//   fw.changed.<bar>.*      a bar's ground hidden, made clear or taken out by the first of the
//                           list: whether the bar's own colour is seen, then and after a push;
//                           whose subview a view of the app's own in an item says it is; what is
//                           touched where nothing of the bar's is, with a view of the app's under
//                           it; and a view put above or below the first or the last of the list

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface ChangedOwn : UIView
@end
@implementation ChangedOwn
@end

static UIWindow *changedWindow;

static void changedStart(void) {
    changedWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    changedWindow.backgroundColor = [UIColor greenColor];
    changedWindow.rootViewController = [UIViewController new];
    [changedWindow makeKeyAndVisible];
}

static NSString *pixel(UIView *of, CGPoint at) {
    unsigned char p[4] = {0, 0, 0, 0};
    UIGraphicsBeginImageContextWithOptions(of.bounds.size, NO, 1);
    [of drawViewHierarchyInRect:of.bounds afterScreenUpdates:YES];
    UIImage *const made = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    CGColorSpaceRef const space = CGColorSpaceCreateDeviceRGB();
    CGContextRef const one = CGBitmapContextCreate(p, 1, 1, 8, 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(one, CGRectMake(-at.x, at.y + 1 - made.size.height, made.size.width, made.size.height), made.CGImage);
    CGContextRelease(one);
    CGColorSpaceRelease(space);
    return [NSString stringWithFormat:@"%d %d %d", p[0], p[1], p[2]];
}

static UIImage *changedPicture(UIColor *colour, CGSize size) {
    UIGraphicsBeginImageContext(size);
    [colour setFill];
    UIRectFill(CGRectMake(0, 0, size.width, size.height));
    UIImage *const made = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return made;
}

static void said(DPCase *c, NSString *name, NSString *what) {
    DPReport(c, [@"fw.changed." stringByAppendingString:name].UTF8String, YES, nil, DPJStr(what));
}

static NSString *dots(UIPageControl *of) {
    NSMutableArray *const all = [NSMutableArray array];
    for (UIView *v in of.subviews) {
        const CGRect f = v.frame;
        UIImage *const picture = [v isKindOfClass:[UIImageView class]] ? ((UIImageView *)v).image : nil;
        [all addObject:[NSString stringWithFormat:@"%@ %g,%g %gx%g picture %gx%g alpha %.2f middle %@", [v isKindOfClass:[UIImageView class]] ? @"UIImageView" : @"UIView",
                                                  f.origin.x, f.origin.y, f.size.width, f.size.height, picture.size.width, picture.size.height, v.alpha,
                                                  pixel(of, CGPointMake(floor(CGRectGetMidX(f)), floor(CGRectGetMidY(f))))]];
    }
    return [all componentsJoinedByString:@"; "];
}

DP_CASE(fw_changed_dots, device) {
    changedStart();
    UIPageControl *const control = [[UIPageControl alloc] initWithFrame:CGRectMake(0, 60, 320, 36)];
    control.backgroundColor = [UIColor blackColor];
    control.numberOfPages = 3;
    [changedWindow addSubview:control];
    said(c, @"dots.before", dots(control));
    DPAfter(c, 0.3, ^{
        said(c, @"dots.made", dots(control));
        control.currentPage = 1;
        said(c, @"dots.next", dots(control));
    });
    DPAfter(c, 0.8, ^{
        said(c, @"dots.next.later", dots(control));
        if (control.subviews.count) {
            UIImageView *const dot = (UIImageView *)control.subviews[0];
            if ([dot isKindOfClass:[UIImageView class]]) dot.image = changedPicture([UIColor redColor], CGSizeMake(12, 12));
            said(c, @"dots.given", dots(control));
            dot.frame = CGRectMake(dot.frame.origin.x, dot.frame.origin.y, 12, 12);
            said(c, @"dots.sized", dots(control));
        }
    });
    DPAfter(c, 1.3, ^{
        said(c, @"dots.given.later", dots(control));
        control.currentPage = 0;
        said(c, @"dots.back", dots(control));
        control.currentPage = 2;
        said(c, @"dots.on", dots(control));
    });
    DPAfter(c, 1.8, ^{
        said(c, @"dots.on.later", dots(control));
        control.numberOfPages = 4;
        said(c, @"dots.more", dots(control));
        control.numberOfPages = 2;
        said(c, @"dots.fewer", dots(control));
        control.numberOfPages = 1;
        control.hidesForSinglePage = YES;
        said(c, @"dots.one", dots(control));
    });
}

static NSString *segments(UISegmentedControl *of) {
    NSMutableArray *const all = [NSMutableArray array];
    for (UIView *v in of.subviews) {
        const BOOL asks = [v respondsToSelector:@selector(isSelected)];
        [all addObject:[NSString stringWithFormat:@"%g %@%@ middle %@", v.frame.origin.x, asks ? @"asks" : @"does not", asks && ((UIControl *)v).isSelected ? @" chosen" : @"",
                                                  pixel(of, CGPointMake(floor(v.frame.origin.x) + 20, 8))]];
    }
    return [all componentsJoinedByString:@"; "];
}

DP_CASE(fw_changed_segments, device) {
    changedStart();
    UISegmentedControl *const control = [[UISegmentedControl alloc] initWithItems:@[ @"A", @"B", @"C" ]];
    control.frame = CGRectMake(10, 60, 300, 30);
    [changedWindow addSubview:control];
    said(c, @"segments.before", segments(control));
    UISegmentedControl *const bar = [[UISegmentedControl alloc] initWithItems:@[ @"A", @"B", @"C" ]];
    bar.frame = CGRectMake(10, 100, 300, 30);
    bar.segmentedControlStyle = UISegmentedControlStyleBar;
    [changedWindow addSubview:bar];
    DPAfter(c, 0.3, ^{
        said(c, @"segments.made", segments(control));
        control.selectedSegmentIndex = 0;
        bar.selectedSegmentIndex = 0;
        said(c, @"segments.first", segments(control));
        control.selectedSegmentIndex = 1;
        bar.selectedSegmentIndex = 1;
        said(c, @"segments.second", segments(control));
    });
    DPAfter(c, 0.8, ^{
        said(c, @"segments.second.later", segments(control));
        for (UISegmentedControl *one in @[ control, bar ])
            for (UIView *v in one.subviews)
                if ([v respondsToSelector:@selector(isSelected)])
                    [v setTintColor:((UIControl *)v).isSelected ? [UIColor redColor] : [UIColor blueColor]];
    });
    DPAfter(c, 1.3, ^{
        said(c, @"segments.tinted", segments(control));
        said(c, @"segments.bar.tinted", segments(bar));
        [control insertSegmentWithTitle:@"D" atIndex:1 animated:NO];
        said(c, @"segments.more", segments(control));
        [control removeSegmentAtIndex:0 animated:NO];
        said(c, @"segments.fewer", segments(control));
    });
}

@interface ChangedColumns : NSObject <UIPickerViewDataSource, UIPickerViewDelegate>
@property(nonatomic) NSInteger columns;
@end
@implementation ChangedColumns
- (NSInteger)numberOfComponentsInPickerView:(UIPickerView *)p { return self.columns; }
- (NSInteger)pickerView:(UIPickerView *)p numberOfRowsInComponent:(NSInteger)c { return 4; }
- (NSString *)pickerView:(UIPickerView *)p titleForRow:(NSInteger)row forComponent:(NSInteger)c { return @"One"; }
@end

DP_CASE(fw_changed_picker, device) {
    changedStart();
    for (int mark = 0; mark < 2; ++mark)
        for (int n = 1; n <= 3; ++n)
            DPAfter(c, 0.1 + 0.5 * (n + 3 * mark), ^{
                ChangedColumns *const rows = [ChangedColumns new];
                rows.columns = n;
                UIPickerView *const picker = [[UIPickerView alloc] initWithFrame:CGRectMake(0, 60, 320, 216)];
                picker.dataSource = rows;
                picker.delegate = rows;
                picker.showsSelectionIndicator = mark;
                NSString *const before = [NSString stringWithFormat:@"%lu before", (unsigned long)picker.subviews.count];
                [changedWindow addSubview:picker];
                [picker layoutIfNeeded];
                NSMutableArray *const all = [NSMutableArray arrayWithObject:before];
                for (UIView *v in picker.subviews)
                    [all addObject:[NSString stringWithFormat:@"%@ %g,%g %gx%g", [v isKindOfClass:[UITableView class]] ? @"table" : [v isKindOfClass:[UIImageView class]] ? @"UIImageView" : @"view",
                                                              v.frame.origin.x, v.frame.origin.y, v.frame.size.width, v.frame.size.height]];
                said(c, [NSString stringWithFormat:@"picker.%d%@", n, mark ? @".marked" : @""], [all componentsJoinedByString:@"; "]);
                [picker removeFromSuperview];
            });
}

DP_CASE(fw_changed_progress, device) {
    changedStart();
    for (int i = 0; i < 4; ++i)
        DPAfter(c, 0.2 + 0.7 * i, ^{
            UIProgressView *const bar = [[UIProgressView alloc] initWithFrame:CGRectMake(10, 60, 300, 9)];
            bar.progress = 0.5;
            [changedWindow addSubview:bar];
            NSArray *const parts = bar.subviews;
            if (i == 1 || i == 2) {
                UIImageView *const one = parts.count > (NSUInteger)(i - 1) ? parts[i - 1] : nil;
                if ([one isKindOfClass:[UIImageView class]]) one.image = changedPicture([UIColor redColor], CGSizeMake(20, 9));
            }
            if (i == 3) for (UIView *v in parts) v.frame = CGRectMake(v.frame.origin.x, 0, v.frame.size.width, 20);
            DPAfter(c, 0.4, ^{
                NSMutableArray *const all = [NSMutableArray array];
                for (UIView *v in bar.subviews)
                    [all addObject:[NSString stringWithFormat:@"%@ %g,%g %gx%g", [v isKindOfClass:[UIImageView class]] ? @"UIImageView" : @"UIView", v.frame.origin.x, v.frame.origin.y,
                                                              v.frame.size.width, v.frame.size.height]];
                said(c, [NSString stringWithFormat:@"progress.%@", @[ @"made", @"first", @"second", @"tall" ][i]],
                     [NSString stringWithFormat:@"%@; left %@; right %@", [all componentsJoinedByString:@"; "], pixel(bar, CGPointMake(60, 1)), pixel(bar, CGPointMake(240, 1))]);
                [bar removeFromSuperview];
            });
        });
}

static UIBarButtonItem *changedItem(NSString *t) { return [[UIBarButtonItem alloc] initWithTitle:t style:UIBarButtonItemStyleBordered target:nil action:nil]; }

static NSString *touchedAt(UIView *bar, UIView *mine) {
    UIView *const v = [bar hitTest:CGPointMake(100, 22) withEvent:nil];
    return v == mine ? @"mine" : v == bar ? @"the bar" : v ? @"another" : @"nothing";
}

static void changedBar(DPCase *c, BOOL low, double from) {
    NSArray *const hows = @[ @"hidden", @"clear", @"taken", @"first.above", @"first.below", @"last.above", @"last.below", @"added", @"under", @"items" ];
    for (NSString *how in hows)
        DPAfter(c, from + 0.9 * [hows indexOfObject:how], ^{
            UIViewController *const page = [UIViewController new];
            page.view.backgroundColor = [UIColor greenColor];
            page.navigationItem.title = @"Title";
            ChangedOwn *const own = [[ChangedOwn alloc] initWithFrame:CGRectMake(0, 0, 40, 30)];
            UIBarButtonItem *const holder = [[UIBarButtonItem alloc] initWithCustomView:own];
            page.navigationItem.leftBarButtonItem = changedItem(@"Left");
            page.navigationItem.rightBarButtonItem = holder;
            UINavigationController *const nav = [[UINavigationController alloc] initWithRootViewController:page];
            if (low) {
                page.navigationItem.rightBarButtonItem = nil;
                nav.toolbarHidden = NO;
                page.toolbarItems = @[ changedItem(@"Left"), [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil], holder ];
            }
            changedWindow.rootViewController = nav;
            [nav.view layoutIfNeeded];
            UIView *const bar = low ? (UIView *)nav.toolbar : (UIView *)nav.navigationBar;
            [bar layoutIfNeeded];
            UIView *const first = bar.subviews.count ? bar.subviews[0] : nil, *const last = bar.subviews.lastObject;
            ChangedOwn *const mine = [[ChangedOwn alloc] initWithFrame:bar.bounds];
            mine.backgroundColor = [UIColor blueColor];
            if ([how isEqualToString:@"hidden"]) first.hidden = YES;
            if ([how isEqualToString:@"clear"]) first.alpha = 0;
            if ([how isEqualToString:@"taken"]) [first removeFromSuperview];
            if ([how isEqualToString:@"first.above"] && first) [bar insertSubview:mine aboveSubview:first];
            if ([how isEqualToString:@"first.below"] && first) [bar insertSubview:mine belowSubview:first];
            if ([how isEqualToString:@"last.above"] && last) [bar insertSubview:mine aboveSubview:last];
            if ([how isEqualToString:@"last.below"] && last) [bar insertSubview:mine belowSubview:last];
            if ([how isEqualToString:@"added"]) [bar addSubview:mine];
            if ([how isEqualToString:@"under"]) [bar insertSubview:mine atIndex:1];
            NSString * (^const now)(void) = ^{
                UIView *const button = [bar hitTest:CGPointMake(25, 22) withEvent:nil];
                return [NSString stringWithFormat:@"%lu, mine at %ld, seen between %@, there touched %@, on the button %@", (unsigned long)bar.subviews.count,
                                                  mine.superview ? (long)[bar.subviews indexOfObjectIdenticalTo:mine] : -1L, pixel(bar, CGPointMake(100, 33)), touchedAt(bar, mine),
                                                  button == mine ? @"mine" : button == bar ? @"the bar" : button ? @"another" : @"nothing"];
            };
            NSString *const name = [NSString stringWithFormat:@"%@.%@", low ? @"tool" : @"nav", how];
            DPAfter(c, 0.3, ^{
                NSString *said1 = now();
                if ([how isEqualToString:@"items"]) {
                    NSMutableArray *const at = [NSMutableArray array];
                    for (UIView *v in bar.subviews) [at addObject:v == own ? @"own" : v.superview == bar ? @"its" : @"of another"];
                    said1 = [NSString stringWithFormat:@"%@; own's superview is %@", [at componentsJoinedByString:@", "], own.superview == bar ? @"the bar" : @"another"];
                }
                said(c, name, said1);
                UIViewController *const next = [UIViewController new];
                next.view.backgroundColor = [UIColor greenColor];
                next.navigationItem.title = @"Next";
                next.navigationItem.leftBarButtonItem = changedItem(@"Left");
                next.toolbarItems = @[ changedItem(@"Left") ];
                [nav pushViewController:next animated:NO];
            });
            DPAfter(c, 0.6, ^{ said(c, [name stringByAppendingString:@".pushed"], now()); });
        });
}

DP_CASE(fw_changed_nav, device) {
    changedStart();
    changedBar(c, NO, 0.2);
}
DP_CASE(fw_changed_tool, device) {
    changedStart();
    changedBar(c, YES, 0.2);
}

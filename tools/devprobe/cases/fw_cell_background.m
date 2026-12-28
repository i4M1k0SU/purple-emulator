// What is behind a table's cell that nobody gave a background.
//
// A program of the era put a picture behind a table, made the table's own
// background clear, drew its labels in white, and left the cells alone.
// Whether the picture or a white row is seen is the system's answer for a
// program linked with that SDK.
//
// Lines fw.cellback.<table>.<cell>, and .then-<what was done>: the colour of the screen's own picture of
// a row's right half, over a blue view and in a table of clear background,
// and what the cell and its content view say of themselves.

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "devprobe.h"
#import "fw_common.h"

enum { kRow = 40, kWide = 200 };

static NSString *FWColour(UIColor *colour) {
    if (!colour) return @"none";
    uint8_t px[4] = {0, 0, 0, 0};
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef one = CGBitmapContextCreate(px, 1, 1, 8, 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextSetFillColorWithColor(one, colour.CGColor);
    CGContextFillRect(one, CGRectMake(0, 0, 1, 1));
    CGContextRelease(one);
    CGColorSpaceRelease(rgb);
    return [NSString stringWithFormat:@"%d %d %d %d", px[0], px[1], px[2], px[3]];
}

@interface FWOwnCell : UITableViewCell
@end
@implementation FWOwnCell
@end

@interface FWRows : NSObject <UITableViewDataSource, UITableViewDelegate>
@property(nonatomic, retain) NSMutableArray *asGiven;
@end

@implementation FWRows
+ (NSArray *)names {
    return [NSArray arrayWithObjects:@"plain", @"subclass", @"a-view-in-its-content", @"with-text",
                                     @"background-nil", @"background-clear", @"background-red",
                                     @"with-a-clear-background-view", @"red-as-it-is-shown",
                                     @"red-and-a-clear-background-view", @"a-clear-background-view-as-it-is-shown",
                                     nil];
}
- (UIView *)clearView {
    UIView *behind = [[UIView alloc] initWithFrame:CGRectZero];
    behind.backgroundColor = [UIColor clearColor];
    return behind;
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return (NSInteger)[FWRows names].count;
}
- (CGFloat)tableView:(UITableView *)t heightForRowAtIndexPath:(NSIndexPath *)p {
    return kRow;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)p {
    Class cls = p.row == 1 ? [FWOwnCell class] : [UITableViewCell class];
    NSString *kind = [NSString stringWithFormat:@"row %d", (int)p.row];
    UITableViewCell *cell = [t dequeueReusableCellWithIdentifier:kind];
    if (cell) return cell;
    cell = [[cls alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:kind];
    if (p.row == 2) {
        UIView *in = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 20, 20)];
        in.backgroundColor = [UIColor greenColor];
        [cell.contentView addSubview:in];
    }
    if (p.row == 3) cell.textLabel.text = @"i";
    if (p.row == 4) cell.backgroundColor = nil;
    if (p.row == 5) cell.backgroundColor = [UIColor clearColor];
    if (p.row == 6 || p.row == 9) cell.backgroundColor = [UIColor redColor];
    if (p.row == 7 || p.row == 9) cell.backgroundView = [self clearView];
    return cell;
}
- (void)tableView:(UITableView *)t willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)p {
    [self.asGiven addObject:FWColour(cell.backgroundColor)];
    if (p.row == 8) cell.backgroundColor = [UIColor redColor];
    if (p.row == 10) cell.backgroundView = [self clearView];
}
@end

// The screen's picture of the view, one colour a point.
static NSArray *FWRowsShown(UIView *view, const CGFloat *ys, int n) {
    const CGSize size = view.bounds.size;
    UIGraphicsBeginImageContextWithOptions(size, YES, 1);
    if ([view respondsToSelector:@selector(drawViewHierarchyInRect:afterScreenUpdates:)])
        [view drawViewHierarchyInRect:view.bounds afterScreenUpdates:YES];
    else
        [view.layer renderInContext:UIGraphicsGetCurrentContext()];
    UIImage *shot = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    NSMutableArray *out = [NSMutableArray array];
    for (int i = 0; i < n; ++i) {
        uint8_t px[4] = {0, 0, 0, 0};
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef one = CGBitmapContextCreate(px, 1, 1, 8, 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGContextDrawImage(one, CGRectMake(-(size.width - 30), ys[i] + 1 - size.height, size.width, size.height),
                           shot.CGImage);
        CGContextRelease(one);
        CGColorSpaceRelease(rgb);
        const int r = px[0] > 128, g = px[1] > 128, b = px[2] > 128;
        static NSString *const names[8] = {@"black", @"blue",    @"green",  @"cyan",
                                           @"red",   @"magenta", @"yellow", @"white"};
        [out addObject:names[r * 4 + g * 2 + b]];
    }
    return out;
}

// One row's colour in numbers.
static NSString *FWShownAt(UIView *view, CGFloat y) {
    const CGSize size = view.bounds.size;
    UIGraphicsBeginImageContextWithOptions(size, YES, 1);
    if ([view respondsToSelector:@selector(drawViewHierarchyInRect:afterScreenUpdates:)])
        [view drawViewHierarchyInRect:view.bounds afterScreenUpdates:YES];
    else
        [view.layer renderInContext:UIGraphicsGetCurrentContext()];
    UIImage *shot = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    uint8_t px[4] = {0, 0, 0, 0};
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef one = CGBitmapContextCreate(px, 1, 1, 8, 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(one, CGRectMake(-(size.width - 30), y + 1 - size.height, size.width, size.height), shot.CGImage);
    CGContextRelease(one);
    CGColorSpaceRelease(rgb);
    return [NSString stringWithFormat:@"%3d %3d %3d", px[0], px[1], px[2]];
}

static void FWTable(DPCase *c, const char *named, UITableViewStyle style, UIColor *background) {
    UIWindow *window = [[UIApplication sharedApplication].delegate window];
    NSArray *names = [FWRows names];
    const int n = (int)names.count;
    UIView *blue = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kWide, kRow * (n + 2))];
    blue.backgroundColor = [UIColor blueColor];
    [window addSubview:blue];
    UITableView *table = [[UITableView alloc] initWithFrame:blue.bounds style:style];
    char line[96];
    snprintf(line, sizeof line, "fw.cellback.%s.the-tables-own", named);
    DPReport(c, line, YES, nil, DPJStr(FWColour(table.backgroundColor)));
    if (background) table.backgroundColor = background;
    if ([table respondsToSelector:@selector(setBackgroundView:)]) table.backgroundView = nil;
    FWRows *rows = [[FWRows alloc] init];
    rows.asGiven = [NSMutableArray array];
    table.dataSource = rows;
    table.delegate = rows;
    [blue addSubview:table];
    [table layoutIfNeeded];
    CGFloat ys[16];
    for (int i = 0; i < n; ++i) {
        const CGRect r = [table rectForRowAtIndexPath:[NSIndexPath indexPathForRow:i inSection:0]];
        ys[i] = floor(CGRectGetMidY([blue convertRect:r fromView:table]));
    }
    NSArray *shown = FWRowsShown(blue, ys, n);
    for (int i = 0; i < n; ++i) {
        UITableViewCell *cell = [table cellForRowAtIndexPath:[NSIndexPath indexPathForRow:i inSection:0]];
        snprintf(line, sizeof line, "fw.cellback.%s.%s", named, [[names objectAtIndex:i] UTF8String]);
        DPReport(c, line, YES, nil,
                 DPJStr([NSString stringWithFormat:@"%@; as given %@, now %@, content %@, opaque %d", [shown objectAtIndex:i],
                                                   i < (int)rows.asGiven.count ? [rows.asGiven objectAtIndex:i] : @"?",
                                                   FWColour(cell.backgroundColor), FWColour(cell.contentView.backgroundColor),
                                                   cell.opaque]));
    }
    // The table's own colour changed under rows that are shown, the rows asked
    // for again, and a table of no colour at all.
    static const char *const steps[3] = {"then-green", "then-reloaded", "then-none-and-reloaded"};
    for (int step = 0; step < 3; ++step) {
        if (step == 0) table.backgroundColor = [UIColor greenColor];
        if (step == 2) table.backgroundColor = nil;
        if (step) [table reloadData];
        [table layoutIfNeeded];
        snprintf(line, sizeof line, "fw.cellback.%s.%s", named, steps[step]);
        DPReport(c, line, YES, nil, DPJStr([FWRowsShown(blue, ys, n) componentsJoinedByString:@" "]));
    }
    // And one row of them chosen, which is shown over whatever is behind it.
    [table selectRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]
                       animated:NO
                 scrollPosition:UITableViewScrollPositionNone];
    snprintf(line, sizeof line, "fw.cellback.%s.then-the-first-chosen", named);
    DPReport(c, line, YES, nil, DPJStr(FWShownAt(blue, ys[0])));
    table.dataSource = nil;
    table.delegate = nil;
    [blue removeFromSuperview];
}

DP_CASE(fw_cell_background, behaviour) {
    UITableViewCell *alone = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    DPReport(c, "fw.cellback.in-no-table", YES, nil,
             DPJStr([NSString stringWithFormat:@"%@, content %@", FWColour(alone.backgroundColor),
                                               FWColour(alone.contentView.backgroundColor)]));
    FWTable(c, "plain", UITableViewStylePlain, [UIColor clearColor]);
    FWTable(c, "plain-red", UITableViewStylePlain, [UIColor redColor]);
    FWTable(c, "plain-untouched", UITableViewStylePlain, nil);
    FWTable(c, "grouped", UITableViewStyleGrouped, [UIColor clearColor]);
}

// What an app's colour for a segmented control colours (device). Each control stands on a page
// of a colour that is in nothing else and is drawn into a picture, which is read: the ground of
// the chosen segment and of another, and the colour of their words, "page" where nothing of the
// control's is.
//   fw.segcolour.plain / .given     none given, and -setTintColor: of a blue
//   ….style.N                       of the styles of before iOS 7
//   ….words                         the words' colours given too
//   ….kinds                         the words' colours given to every control in a view of the kind
//   ….picture                       with a picture for the chosen one's ground
//   ….again                         what -tintColor answers
//   fw.segcolour.says               what -segmentedControlStyle answers, not given and given
//   fw.segcolour.in.*               as the title view of a navigation bar, plain, black, of a
//                                   colour and black with a colour of the control's own, of the
//                                   style for a bar; and in a view with a colour for what is in it
//   fw.segcolour.of.*               of that style, given light colours and black

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSString *segcolour(const UInt8 *p) {
    if (abs(p[0] - 255) < 6 && p[1] < 6 && abs(p[2] - 255) < 6) return @"page";
    return [NSString stringWithFormat:@"%d.%d.%d", (p[0] + 8) / 17 * 17, (p[1] + 8) / 17 * 17, (p[2] + 8) / 17 * 17];
}

@interface FWSegmentKindsPage : UIView
@end
@implementation FWSegmentKindsPage
@end

static Class segpage = Nil;

static NSString *segcoloursIn(UISegmentedControl *seg, UINavigationBar *bar, UIColor *around) {
    enum { kWide = 320, kHigh = 60 };
    UIView *const page = [[segpage ?: [UIView class] alloc] initWithFrame:CGRectMake(0, 0, kWide, kHigh)];
    page.backgroundColor = [UIColor colorWithRed:1 green:0 blue:1 alpha:1];
    if (around && [page respondsToSelector:@selector(setTintColor:)]) page.tintColor = around;
    seg.frame = CGRectMake(0, 15, 300, 30);
    if (bar) {
        bar.frame = CGRectMake(0, 8, kWide, 44);
        UINavigationItem *const item = [[UINavigationItem alloc] initWithTitle:@""];
        item.titleView = seg;
        bar.items = @[ item ];
        [page addSubview:bar];
    } else {
        [page addSubview:seg];
    }
    [[UIApplication sharedApplication].keyWindow addSubview:page];
    [page layoutIfNeeded];
    [CATransaction flush];
    static UInt8 dots[kHigh][kWide][4];
    memset(dots, 0, sizeof dots);
    CGColorSpaceRef const space = CGColorSpaceCreateDeviceRGB();
    CGContextRef const into = CGBitmapContextCreate(dots, kWide, kHigh, 8, kWide * 4, space, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGContextTranslateCTM(into, 0, kHigh);
    CGContextScaleCTM(into, 1, -1);
    [page.layer renderInContext:into];
    CGContextRelease(into);
    CGColorSpaceRelease(space);
    const CGRect at = [seg convertRect:seg.bounds toView:page];
    [page removeFromSuperview];
    if (at.origin.x < 0 || at.origin.y < 0 || CGRectGetMaxX(at) > kWide || CGRectGetMaxY(at) > kHigh)
        return [NSString stringWithFormat:@"at %@", NSStringFromCGRect(at)];
    const int left = (int)at.origin.x, mid = (int)CGRectGetMidY(at), each = (int)at.size.width / 3;
    NSMutableArray *const said = [NSMutableArray array];
    for (int which = 0; which < 2; ++which) {
        // Well inside the segment and beside its word.
        const UInt8 *const ground = dots[mid][left + which * each + 15];
        const UInt8 *word = ground;
        int most = 0;
        for (int y = mid - 10; y < mid + 10; ++y)
            for (int x = left + which * each + 30; x < left + which * each + 70; ++x) {
                const UInt8 *const p = dots[y][x];
                const int off = abs(p[0] - ground[0]) + abs(p[1] - ground[1]) + abs(p[2] - ground[2]);
                if (off > most) most = off, word = p;
            }
        [said addObject:[NSString stringWithFormat:@"%@ %@, its word %@", which ? @"another" : @"chosen", segcolour(ground), most < 60 ? @"not seen" : segcolour(word)]];
    }
    return [said componentsJoinedByString:@"; "];
}

static NSString *segcolours(UISegmentedControl *seg) { return segcoloursIn(seg, nil, nil); }

static UISegmentedControl *segmade(NSInteger style, BOOL given) {
    UISegmentedControl *const seg = [[UISegmentedControl alloc] initWithItems:@[ @"HHHH", @"HHHH", @"HHHH" ]];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (style >= 0) seg.segmentedControlStyle = (UISegmentedControlStyle)style;
#pragma clang diagnostic pop
    if (given) seg.tintColor = [UIColor colorWithRed:0 green:0.2 blue:0.6 alpha:1];
    seg.selectedSegmentIndex = 0;
    return seg;
}

static void segsay(DPCase *c, NSString *name, NSString *said) {
    DPReport(c, name.UTF8String, YES, nil, DPJStr(said));
}

DP_CASE(fw_segment_colour, device) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSMutableArray *const says = [NSMutableArray array];
    for (int style = -1; style < 5; ++style) [says addObject:[NSString stringWithFormat:@"%ld", (long)segmade(style, NO).segmentedControlStyle]];
#pragma clang diagnostic pop
    segsay(c, @"fw.segcolour.says", [says componentsJoinedByString:@" "]);
    for (int kind = 0; kind < 6; ++kind) {
        UINavigationBar *const bar = [[UINavigationBar alloc] init];
        if (kind & 1) bar.barStyle = UIBarStyleBlack;
        if (kind == 2 || kind == 4) bar.tintColor = [UIColor colorWithRed:0.6 green:0 blue:0 alpha:1];
        static const char *const names[] = { "plain", "black", "coloured", "black.own", "coloured.own", "black.chosen.none" };
        UISegmentedControl *const seg = segmade(2, kind == 3 || kind == 4);
        if (kind == 5) seg.selectedSegmentIndex = -1;
        segsay(c, [NSString stringWithFormat:@"fw.segcolour.in.bar.%s", names[kind]], segcoloursIn(seg, bar, nil));
    }
    static const CGFloat lights[][3] = { { 1, 1, 1 }, { 0.8, 0.8, 0.8 }, { 0.9, 0.9, 0.3 }, { 0, 0, 0 } };
    static const char *const called[] = { "white", "grey", "yellow", "black" };
    for (int i = 0; i < 4; ++i) {
        UISegmentedControl *const seg = segmade(2, NO);
        seg.tintColor = [UIColor colorWithRed:lights[i][0] green:lights[i][1] blue:lights[i][2] alpha:1];
        segsay(c, [NSString stringWithFormat:@"fw.segcolour.of.%s", called[i]], segcolours(seg));
    }
    segsay(c, @"fw.segcolour.in.view", segcoloursIn(segmade(2, NO), nil, [UIColor colorWithRed:0.6 green:0 blue:0 alpha:1]));
    for (int given = 0; given < 2; ++given) {
        NSString *const name = given ? @"fw.segcolour.given" : @"fw.segcolour.plain";
        segsay(c, name, segcolours(segmade(-1, given)));
        for (int style = 0; style < 4; ++style)
            segsay(c, [NSString stringWithFormat:@"%@.style.%d", name, style], segcolours(segmade(style, given)));
        UISegmentedControl *const words = segmade(-1, given);
        [words setTitleTextAttributes:@{NSForegroundColorAttributeName : [UIColor yellowColor]} forState:UIControlStateNormal];
        segsay(c, [name stringByAppendingString:@".words"], segcolours(words));
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [[UISegmentedControl appearanceWhenContainedIn:[FWSegmentKindsPage class], nil]
            setTitleTextAttributes:@{NSForegroundColorAttributeName : [UIColor yellowColor]} forState:UIControlStateNormal];
#pragma clang diagnostic pop
        segpage = [FWSegmentKindsPage class];
        segsay(c, [name stringByAppendingString:@".kinds"], segcolours(segmade(2, given)));
        segpage = Nil;
        UISegmentedControl *const picture = segmade(-1, given);
        UIGraphicsBeginImageContext(CGSizeMake(10, 30));
        [[UIColor greenColor] setFill];
        UIRectFill(CGRectMake(0, 0, 10, 30));
        UIImage *const green = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        [picture setBackgroundImage:green forState:UIControlStateSelected barMetrics:UIBarMetricsDefault];
        segsay(c, [name stringByAppendingString:@".picture"], segcolours(picture));
        UISegmentedControl *const late = segmade(-1, NO);
        [late layoutIfNeeded];
        if (given) late.tintColor = [UIColor colorWithRed:0 green:0.2 blue:0.6 alpha:1];
        segsay(c, [name stringByAppendingString:@".again"], [NSString stringWithFormat:@"%@", late.tintColor ? @"a colour" : @"none"]);
    }
}

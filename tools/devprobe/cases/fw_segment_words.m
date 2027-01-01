// Where the words of a segmented control lie, as an app that puts its own over them reads it
// (behaviour).
//   fw.segwords.STYLE.before    what a control made in code has in it before it was laid out: each
//                               of its views with the views in it, a class and a frame each
//   fw.segwords.STYLE.first     the same read by a subclass in its first -layoutSubviews, after the
//                               one of UIKit
//   fw.segwords.STYLE.again     and in the next one, after the selection changed
//   fw.segwords.picture.*       a control with a picture among its words
//   fw.segwords.wide.*          one whose segments have widths of their own

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSString *segwordsIn(UIView *v) {
    NSMutableArray *const said = [NSMutableArray array];
    for (UIView *s in v.subviews) {
        NSMutableArray *const in = [NSMutableArray array];
        for (UIView *w in s.subviews)
            [in addObject:[NSString stringWithFormat:@"%@ %@ %.1f,%.1f %.1fx%.1f%@", NSStringFromClass([w class]),
                                                     [w isKindOfClass:[UILabel class]] ? ((UILabel *)w).text : @"-", w.frame.origin.x,
                                                     w.frame.origin.y, w.frame.size.width, w.frame.size.height, w.hidden ? @" hidden" : @""]];
        [said addObject:[NSString stringWithFormat:@"%@ %.1f,%.1f %.1fx%.1f [%@]", NSStringFromClass([s class]), s.frame.origin.x,
                                                   s.frame.origin.y, s.frame.size.width, s.frame.size.height,
                                                   [in componentsJoinedByString:@"; "]]];
    }
    return [said componentsJoinedByString:@" | "];
}

@interface DPSegWords : UISegmentedControl
@property(nonatomic, strong) NSMutableArray *read;
@end
@implementation DPSegWords
- (void)layoutSubviews {
    [super layoutSubviews];
    [self.read addObject:segwordsIn(self)];
}
@end

static UIImage *segwordsPicture(void) {
    UIGraphicsBeginImageContext(CGSizeMake(20, 20));
    [[UIColor redColor] setFill];
    UIRectFill(CGRectMake(4, 4, 12, 12));
    UIImage *const made = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return made;
}

static void segwords(DPCase *c, const char *name, NSInteger style, NSArray *items, BOOL wide) {
    FWTry(c, name, ^{
        DPSegWords *const seg = [[DPSegWords alloc] initWithItems:items];
        seg.read = [NSMutableArray array];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        if (style >= 0) seg.segmentedControlStyle = (UISegmentedControlStyle)style;
#pragma clang diagnostic pop
        if (wide) {
            [seg setWidth:60 forSegmentAtIndex:0];
            [seg setWidth:110 forSegmentAtIndex:1];
        }
        seg.frame = CGRectMake(10, 60, 243, 30);
        seg.selectedSegmentIndex = 0;
        UIView *const holder = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 200)];
        [holder addSubview:seg];
        NSString *const before = segwordsIn(seg);
        [[UIApplication sharedApplication].keyWindow addSubview:holder];
        [holder layoutIfNeeded];
        [seg layoutIfNeeded];
        seg.selectedSegmentIndex = 1;
        [seg setNeedsLayout];
        [seg layoutIfNeeded];
        [holder removeFromSuperview];
        DPReport(c, name, YES, nil,
                 DPJObject(@"before", DPJStr(before), @"first", DPJStr(seg.read.count ? seg.read[0] : @"no layout"), @"again",
                           DPJStr(seg.read.count ? [seg.read lastObject] : @"no layout"), nil));
    });
}

DP_CASE(fw_segment_words, behaviour) {
    NSArray *const words = @[ @"Slot 1", @"Slot 2", @"A longer word" ];
    for (int style = -1; style < 4; ++style)
        segwords(c, [[NSString stringWithFormat:@"fw.segwords.%d", style] UTF8String], style, words, NO);
    segwords(c, "fw.segwords.picture", 2, @[ @"One", segwordsPicture(), @"Three" ], NO);
    segwords(c, "fw.segwords.wide", 2, words, YES);
}

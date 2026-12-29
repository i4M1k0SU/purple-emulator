// The colour UIKit writes a text field's placeholder in, by what the field lies on
// and what the app gave it (device). An app of iPhone OS 2 has black fields with white
// text, and its placeholder was a grey that could be read there.
//   fw.placeholder.<field>
// <field>: `white`, `black`, `blue`, a plain field on that ground; `clear`, one with no
// ground over black; `rounded`, UIKit's rounded border; `off`, not enabled; `texted`,
// given a text colour of red; `tinted`, given a tint colour of green, where there is one;
// `said`, given an attributed placeholder in red, where there is one; `drawn`, a field
// that draws it itself through -drawPlaceholderInRect: of super. `rgb` is the colour of
// the inside of the letters, and `bar` a search bar's field.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface PlaceholderField : UITextField
@end
@implementation PlaceholderField
- (void)drawPlaceholderInRect:(CGRect)rect {
    [super drawPlaceholderInRect:rect];
}
@end

static UIWindow *placeholderWindow;

// The colour in `view`'s middle band that is furthest from the one in its corner.
static NSString *PlaceholderShown(UIView *view, CGRect in) {
    const int w = (int)in.size.width, h = (int)in.size.height;
    uint8_t *px = calloc((size_t)(w * h), 4);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef cg = CGBitmapContextCreate(px, w, h, 8, (size_t)w * 4, rgb,
                                            (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextTranslateCTM(cg, 0, h);
    CGContextScaleCTM(cg, 1, -1);
    CGContextTranslateCTM(cg, -in.origin.x, -in.origin.y);
    UIGraphicsPushContext(cg);
    if ([view respondsToSelector:@selector(drawViewHierarchyInRect:afterScreenUpdates:)])
        [view drawViewHierarchyInRect:view.bounds afterScreenUpdates:YES];
    else
        [view.layer renderInContext:cg];
    UIGraphicsPopContext();
    const uint8_t *ground = px + 4 * (w * (h / 2) + w - 12);
    int far = -1, at = 0;
    for (int i = 0; i < w * h; i++) {
        const int x = i % w, y = i / w;
        if (x < 12 || x > w - 12 || y < 8 || y > h - 8) continue;
        const int d = abs(px[4 * i] - ground[0]) + abs(px[4 * i + 1] - ground[1]) + abs(px[4 * i + 2] - ground[2]);
        if (d > far) far = d, at = i;
    }
    NSString *said = [NSString stringWithFormat:@"%d %d %d on %d %d %d", px[4 * at], px[4 * at + 1], px[4 * at + 2],
                                                ground[0], ground[1], ground[2]];
    CGContextRelease(cg);
    CGColorSpaceRelease(rgb);
    free(px);
    return said;
}

DP_CASE(fw_placeholder, device) {
    placeholderWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    placeholderWindow.backgroundColor = [UIColor blackColor];
    [placeholderWindow makeKeyAndVisible];
    NSArray *names = @[ @"white", @"black", @"blue", @"clear", @"rounded", @"off", @"texted", @"tinted", @"said", @"drawn" ];
    NSMutableArray *fields = [NSMutableArray array];
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *name = names[i];
        Class cls = [name isEqual:@"drawn"] ? [PlaceholderField class] : [UITextField class];
        UITextField *field = [[cls alloc] initWithFrame:CGRectMake(20, 30 + 48 * (CGFloat)i, 240, 44)];
        field.font = [UIFont boldSystemFontOfSize:34];
        field.placeholder = @"MMHH";
        UIColor *ground = [UIColor blackColor];
        if ([name isEqual:@"white"]) ground = [UIColor whiteColor];
        if ([name isEqual:@"blue"]) ground = [UIColor blueColor];
        if ([name isEqual:@"clear"]) ground = [UIColor clearColor];
        if ([name isEqual:@"rounded"])
            field.borderStyle = UITextBorderStyleRoundedRect;
        else
            field.backgroundColor = ground;
        if ([name isEqual:@"off"]) field.enabled = NO;
        if ([name isEqual:@"texted"]) field.textColor = [UIColor redColor];
        if ([name isEqual:@"tinted"] && [field respondsToSelector:@selector(setTintColor:)])
            field.tintColor = [UIColor greenColor];
        if ([name isEqual:@"said"] && [field respondsToSelector:@selector(setAttributedPlaceholder:)])
            field.attributedPlaceholder =
                [[NSAttributedString alloc] initWithString:@"MMHH"
                                                attributes:@{NSForegroundColorAttributeName : [UIColor redColor]}];
        [placeholderWindow addSubview:field];
        [fields addObject:field];
    }
    UISearchBar *bar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 516, 320, 44)];
    bar.placeholder = @"MMHH";
    [placeholderWindow addSubview:bar];
    [placeholderWindow layoutIfNeeded];
    DPAfter(c, 1.0, ^{
        for (NSUInteger i = 0; i < names.count; i++) {
            NSString *line = [@"fw.placeholder." stringByAppendingString:names[i]];
            FWTry(c, line.UTF8String, ^{
                UITextField *field = fields[i];
                NSAttributedString *said = [field respondsToSelector:@selector(attributedPlaceholder)]
                                               ? field.attributedPlaceholder : nil;
                UIColor *own = said.length ? [said attribute:NSForegroundColorAttributeName atIndex:0
                                              effectiveRange:NULL] : nil;
                DPReport(c, line.UTF8String, NO, nil,
                         DPJObject(@"rgb", DPJStr(PlaceholderShown(placeholderWindow, field.frame)),
                                   @"own", FWJMasked(own.description ?: @"none"), nil));
            });
        }
        FWTry(c, "fw.placeholder.bar", ^{
            DPReport(c, "fw.placeholder.bar", NO, nil,
                     DPJObject(@"rgb", DPJStr(PlaceholderShown(placeholderWindow, CGRectMake(40, 516, 200, 44))), nil));
        });
        placeholderWindow.hidden = YES;
        placeholderWindow = nil;
    });
}

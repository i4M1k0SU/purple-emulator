// What a button of UIKit's own look draws (device): its ground, its title and the
// picture the app gave it. An app of iPhone OS 2 gave a UIButtonTypeRoundedRect the
// whole picture of a button as its image.
//   fw.button.<type>.<what>, fw.button.ground.<state>
// <type>: `rounded`, `custom`, and `kept`, a rounded one archived and read back, as a
// nib's is; `own`, a rounded one of the app's own class under UIButton, and `own-kept`,
// that one archived and read back; `named`, the same read back as the app's class, as
// one a nib names is. <what>: `bare`; `title`; `image`, a picture red on its left half and
// yellow on its right; `drawn`, the same asked for as a template, where that can be;
// `original`, asked for as it is; `ground`, the same as the background, `glass-ground`,
// one whose upper half is clear, and `titled-ground`;
// `titled-image`; `see-through`, a picture whose upper half is clear; `off`, the image
// of a button not enabled; `down`, of one held down; `tinted`, given a tint of magenta;
// `coloured`, given a title and red for it as it stands; `inset`, a title and insets of
// 1, 2, 3 and 4 about the content; `laid`, a title laid out by -sizeToFit.
// `at` is the colour of the corner, of the upper edge's middle, of the left edge's
// middle, of the picture's left half and of its right half, over a ground of green;
// `ink` the colour furthest from the one beside the title; and what the button says.
// The ground alone, twice as large as life: `edge`, how far in from the left the first
// 24 rows begin to be anything but green; `down`, the colour of the middle column at
// every fourth row; `row`, of the middle row's first ten; `views`, the classes under it.

#import <UIKit/UIKit.h>

#import "fw_common.h"

enum { kWide = 120, kHigh = 44, kLine = 48 };

static UIWindow *buttonWindow;

static UIImage *ButtonPicture(CGSize size, BOOL upperHalfClear) {
    UIGraphicsBeginImageContextWithOptions(size, NO, 1);
    const CGFloat top = upperHalfClear ? size.height / 2 : 0;
    [[UIColor redColor] setFill];
    UIRectFill(CGRectMake(0, top, size.width / 2, size.height - top));
    [[UIColor yellowColor] setFill];
    UIRectFill(CGRectMake(size.width / 2, top, size.width / 2, size.height - top));
    UIImage *made = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return made;
}

static NSString *ButtonColour(UIColor *colour) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (!colour) return @"none";
    if (![colour getRed:&r green:&g blue:&b alpha:&a]) {
        if (![colour getWhite:&r alpha:&a]) return @"another space";
        g = b = r;
    }
    return [NSString stringWithFormat:@"%.0f %.0f %.0f %.0f", r * 255, g * 255, b * 255, a * 255];
}

@interface ButtonOfTheApps : UIButton
@end
@implementation ButtonOfTheApps
@end

// `view` as it is on the screen, `in` of it at `scale` pixels a point.
static uint8_t *ButtonPixels(UIView *view, CGRect in, int scale) {
    const int w = (int)in.size.width * scale, h = (int)in.size.height * scale;
    uint8_t *px = calloc((size_t)(w * h), 4);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef cg = CGBitmapContextCreate(px, w, h, 8, (size_t)w * 4, rgb,
                                            (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextTranslateCTM(cg, 0, h);
    CGContextScaleCTM(cg, scale, -scale);
    CGContextTranslateCTM(cg, -in.origin.x, -in.origin.y);
    UIGraphicsPushContext(cg);
    if ([view respondsToSelector:@selector(drawViewHierarchyInRect:afterScreenUpdates:)])
        [view drawViewHierarchyInRect:view.bounds afterScreenUpdates:YES];
    else
        [view.layer renderInContext:cg];
    UIGraphicsPopContext();
    CGContextRelease(cg);
    CGColorSpaceRelease(rgb);
    return px;
}

static NSArray *ButtonNames(void) {
    return @[ @"bare", @"title", @"image", @"drawn", @"original", @"ground", @"glass-ground", @"titled-ground", @"titled-image",
              @"see-through", @"off", @"down", @"tinted", @"coloured", @"inset", @"laid" ];
}

static UIButton *ButtonOf(NSString *type, NSString *what) {
    Class const made = [type hasPrefix:@"own"] ? [ButtonOfTheApps class] : [UIButton class];
    UIButton *b = [made buttonWithType:[type isEqual:@"custom"] ? UIButtonTypeCustom : UIButtonTypeRoundedRect];
    b.frame = CGRectMake(0, 0, kWide, kHigh);
    UIImage *picture = ButtonPicture(CGSizeMake(80, 30), [what isEqual:@"see-through"]);
    if ([picture respondsToSelector:@selector(imageWithRenderingMode:)]) {
        if ([what isEqual:@"drawn"]) picture = [picture imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        if ([what isEqual:@"original"]) picture = [picture imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    }
    if ([what isEqual:@"title"] || [what hasPrefix:@"titled"] ||
        [@[ @"coloured", @"inset", @"laid" ] containsObject:what])
        [b setTitle:@"MMHH" forState:UIControlStateNormal];
    if ([what hasSuffix:@"ground"])
        [b setBackgroundImage:ButtonPicture(CGSizeMake(kWide, kHigh), [what isEqual:@"glass-ground"]) forState:UIControlStateNormal];
    else if (![what isEqual:@"bare"] && !b.currentTitle)
        [b setImage:picture forState:UIControlStateNormal];
    if ([what isEqual:@"tinted"] && [b respondsToSelector:@selector(setTintColor:)]) b.tintColor = [UIColor magentaColor];
    if ([what isEqual:@"titled-image"]) [b setImage:picture forState:UIControlStateNormal];
    if ([what isEqual:@"coloured"]) [b setTitleColor:[UIColor redColor] forState:UIControlStateNormal];
    if ([what isEqual:@"inset"]) b.contentEdgeInsets = UIEdgeInsetsMake(1, 2, 3, 4);
    if ([type isEqual:@"named"]) {
        NSKeyedUnarchiver *reader = [[NSKeyedUnarchiver alloc] initForReadingWithData:[NSKeyedArchiver archivedDataWithRootObject:b]];
        [reader setClass:[ButtonOfTheApps class] forClassName:NSStringFromClass(b.class)];
        b = [reader decodeObjectForKey:NSKeyedArchiveRootObjectKey];
    }
    if ([type hasSuffix:@"kept"])
        b = [NSKeyedUnarchiver unarchiveObjectWithData:[NSKeyedArchiver archivedDataWithRootObject:b]];
    if ([what isEqual:@"off"]) b.enabled = NO;
    if ([what isEqual:@"down"]) b.highlighted = YES;
    return b;
}

static void ButtonLooks(DPCase *c, NSString *type) {
    buttonWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    buttonWindow.backgroundColor = [UIColor greenColor];
    [buttonWindow makeKeyAndVisible];
    NSMutableArray *made = [NSMutableArray array];
    for (NSUInteger i = 0; i < ButtonNames().count; i++) {
        UIButton *b = ButtonOf(type, ButtonNames()[i]);
        b.frame = CGRectMake(20 + 150 * (CGFloat)(i % 2), 30 + kLine * (CGFloat)(i / 2), kWide, kHigh);
        if ([ButtonNames()[i] isEqual:@"laid"]) [b sizeToFit];
        [buttonWindow addSubview:b];
        [made addObject:b];
    }
    [buttonWindow layoutIfNeeded];
    DPAfter(c, 1.0, ^{
        for (NSUInteger i = 0; i < made.count; i++) {
            NSString *line = [NSString stringWithFormat:@"fw.button.%@.%@", type, ButtonNames()[i]];
            UIButton *b = made[i];
            FWTry(c, line.UTF8String, ^{
                uint8_t *px = ButtonPixels(buttonWindow, b.frame, 1);
                NSString *(^at)(int, int) = ^(int x, int y) {
                    const uint8_t *p = px + 4 * (y * kWide + x);
                    return [NSString stringWithFormat:@"%d %d %d", p[0], p[1], p[2]];
                };
                const uint8_t *beside = px + 4 * (kHigh / 2 * kWide + 25);
                int far = -1, ink = 0;
                for (int y = 12; y < kHigh - 12; y++)
                    for (int x = 26; x < 58; x++) {
                        const uint8_t *p = px + 4 * (y * kWide + x);
                        const int d = abs(p[0] - beside[0]) + abs(p[1] - beside[1]) + abs(p[2] - beside[2]);
                        if (d > far) far = d, ink = y * kWide + x;
                    }
                NSArray *points = @[ at(1, 1), at(kWide / 2, 2), at(4, kHigh / 2), at(30, 30), at(90, 30), at(30, 12) ];
                NSString *inked = far > 0 ? at(ink % kWide, ink / kWide) : @"none";
                CGSize fits = [b sizeThatFits:CGSizeZero];
                NSString *own = [b respondsToSelector:@selector(intrinsicContentSize)]
                                    ? NSStringFromCGSize(b.intrinsicContentSize) : @"-";
                DPReport(c, line.UTF8String, NO, nil,
                         DPJObject(@"at", DPJStr([points componentsJoinedByString:@", "]), @"ink", DPJStr(inked),
                                   @"class", DPJStr(NSStringFromClass(b.class)), @"type", DPJStr([@(b.buttonType) stringValue]),
                                   @"title", DPJStr(ButtonColour(b.currentTitleColor)),
                                   @"held", DPJStr(ButtonColour([b titleColorForState:UIControlStateHighlighted])),
                                   @"off", DPJStr(ButtonColour([b titleColorForState:UIControlStateDisabled])),
                                   @"shadow", DPJStr(ButtonColour(b.currentTitleShadowColor)),
                                   @"font", DPJStr(b.currentTitle ? [NSString stringWithFormat:@"%@ %.0f", b.titleLabel.font.fontName, b.titleLabel.font.pointSize] : @"-"),
                                   @"fits", DPJStr(NSStringFromCGSize(fits)), @"own", DPJStr(own),
                                   @"frame", DPJStr(NSStringFromCGRect(b.frame)),
                                   @"words", DPJStr(NSStringFromCGRect(b.currentTitle ? b.titleLabel.frame : CGRectZero)),
                                   @"picture", DPJStr(NSStringFromCGRect(b.currentImage ? b.imageView.frame : CGRectZero)), nil));
                free(px);
            });
        }
        buttonWindow.hidden = YES;
        buttonWindow = nil;
    });
}

DP_CASE(fw_button_rounded, device) { ButtonLooks(c, @"rounded"); }
DP_CASE(fw_button_custom, device) { ButtonLooks(c, @"custom"); }
DP_CASE(fw_button_kept, device) { ButtonLooks(c, @"kept"); }
DP_CASE(fw_button_own, device) { ButtonLooks(c, @"own"); }
DP_CASE(fw_button_own_kept, device) { ButtonLooks(c, @"own-kept"); }
DP_CASE(fw_button_named, device) { ButtonLooks(c, @"named"); }

DP_CASE(fw_button_ground, device) {
    buttonWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    buttonWindow.backgroundColor = [UIColor greenColor];
    [buttonWindow makeKeyAndVisible];
    NSArray *states = @[ @"up", @"down", @"off", @"chosen", @"red", @"clear", @"faint" ];
    NSMutableArray *made = [NSMutableArray array];
    for (NSUInteger i = 0; i < states.count; i++) {
        NSString *state = states[i];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeRoundedRect];
        b.frame = CGRectMake(20, 30 + kLine * (CGFloat)i, kWide, kHigh);
        if ([state isEqual:@"down"]) b.highlighted = YES;
        if ([state isEqual:@"off"]) b.enabled = NO;
        if ([state isEqual:@"chosen"]) b.selected = YES;
        if ([state isEqual:@"red"]) b.backgroundColor = [UIColor redColor];
        if ([state isEqual:@"clear"]) b.backgroundColor = [UIColor clearColor];
        if ([state isEqual:@"faint"]) b.alpha = 0.5;
        [buttonWindow addSubview:b];
        [made addObject:b];
    }
    [buttonWindow layoutIfNeeded];
    DPAfter(c, 1.0, ^{
        for (NSUInteger i = 0; i < made.count; i++) {
            NSString *line = [@"fw.button.ground." stringByAppendingString:states[i]];
            UIButton *b = made[i];
            FWTry(c, line.UTF8String, ^{
                uint8_t *px = ButtonPixels(buttonWindow, b.frame, 2);
                const int w = kWide * 2, h = kHigh * 2;
                NSString *(^at)(int, int) = ^(int x, int y) {
                    const uint8_t *p = px + 4 * (y * w + x);
                    return [NSString stringWithFormat:@"%d %d %d", p[0], p[1], p[2]];
                };
                NSMutableArray *edge = [NSMutableArray array], *down = [NSMutableArray array], *row = [NSMutableArray array];
                for (int y = 0; y < 24; y++) {
                    int x = 0;
                    while (x < w / 2 && [at(x, y) isEqual:@"0 255 0"]) x++;
                    [edge addObject:[@(x) stringValue]];
                }
                for (int y = 0; y < h; y += y < 8 || y >= h - 9 ? 1 : 4) [down addObject:at(w / 2, y)];
                for (int x = 0; x < 10; x++) [row addObject:at(x, h / 2)];
                NSMutableArray *views = [NSMutableArray array];
                for (UIView *v in b.subviews)
                    [views addObject:[NSString stringWithFormat:@"%@ %@", NSStringFromClass(v.class), NSStringFromCGRect(v.frame)]];
                DPReport(c, line.UTF8String, NO, nil,
                         DPJObject(@"edge", DPJStr([edge componentsJoinedByString:@" "]),
                                   @"down", DPJStr([down componentsJoinedByString:@", "]),
                                   @"row", DPJStr([row componentsJoinedByString:@", "]),
                                   @"views", DPJStr([views componentsJoinedByString:@"; "]), nil));
                free(px);
            });
        }
        buttonWindow.hidden = YES;
        buttonWindow = nil;
    });
}

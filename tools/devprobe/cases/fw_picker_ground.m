// What a picker is drawn on: today's is clear, and the one of the systems
// before iOS 7 was a white drum in a frame of its own. Asked of the pixels, so
// that it does not matter which view of UIKit's draws them.
#import <UIKit/UIKit.h>
#import "fw_common.h"

static NSString *At(UIImage *image, CGFloat x, CGFloat y) {
    unsigned char p[4] = {0, 0, 0, 0};
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef one = CGBitmapContextCreate(p, 1, 1, 8, 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(rgb);
    CGContextTranslateCTM(one, -x, y - image.size.height + 1);
    CGContextDrawImage(one, CGRectMake(0, 0, image.size.width, image.size.height), image.CGImage);
    CGContextRelease(one);
    return [NSString stringWithFormat:@"%02x%02x%02x/%02x", p[0], p[1], p[2], p[3]];
}

@interface DPRows : NSObject <UIPickerViewDataSource, UIPickerViewDelegate>
@end
@implementation DPRows
- (NSInteger)numberOfComponentsInPickerView:(UIPickerView *)picker {
    return 1;
}
- (NSInteger)pickerView:(UIPickerView *)picker numberOfRowsInComponent:(NSInteger)component {
    return 1;
}
- (NSString *)pickerView:(UIPickerView *)picker titleForRow:(NSInteger)row forComponent:(NSInteger)component {
    return @"";
}
@end

static void Say(DPCase *c, const char *name, UIView *view) {
    const CGSize size = view.bounds.size;
    UIGraphicsBeginImageContextWithOptions(size, NO, 1);
    [view.layer renderInContext:UIGraphicsGetCurrentContext()];
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    NSString *points = [NSString stringWithFormat:@"%@ %@ %@ %@ %@", At(image, 2, 2), At(image, size.width / 2, 3),
                                                  At(image, 30, 40), At(image, 30, size.height - 40),
                                                  At(image, 2, size.height / 2)];
    UIColor *back = view.backgroundColor;
    CGFloat r = -1, g = -1, b = -1, a = -1;
    if (back && ![back getRed:&r green:&g blue:&b alpha:&a]) r = -2;
    DPReport(c, name, YES, nil,
             DPJObject(@"points", DPJStr(points), @"size", DPJStr(NSStringFromCGSize(size)), @"back",
                       DPJStr(back ? [NSString stringWithFormat:@"%.2f %.2f %.2f %.2f", r, g, b, a] : @"nil"), @"opaque",
                       view.isOpaque ? @"true" : @"false", nil));
}

DP_CASE(fw_picker_ground, device) {
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    DPRows *rows = [DPRows new];
    UIPickerView *picker = [[UIPickerView alloc] initWithFrame:CGRectMake(0, 0, 320, 216)];
    picker.dataSource = rows;
    picker.delegate = rows;
    UIPickerView *cleared = [[UIPickerView alloc] initWithFrame:CGRectMake(0, 0, 320, 216)];
    cleared.dataSource = rows;
    cleared.delegate = rows;
    cleared.backgroundColor = [UIColor clearColor];
    UIPickerView *marked = [[UIPickerView alloc] initWithFrame:CGRectMake(0, 0, 320, 216)];
    marked.dataSource = rows;
    marked.delegate = rows;
    marked.showsSelectionIndicator = YES;
    UIDatePicker *dates = [[UIDatePicker alloc] initWithFrame:CGRectMake(0, 0, 320, 216)];
    for (UIView *each in @[ picker, cleared, marked, dates ]) [window addSubview:each];
    DPAfter(c, 1.5, ^{
        Say(c, "fw.picker.plain", picker);
        Say(c, "fw.picker.cleared", cleared);
        Say(c, "fw.picker.marked", marked);
        Say(c, "fw.picker.dates", dates);
        for (UIView *each in @[ picker, cleared, marked, dates ]) [each removeFromSuperview];
        (void)rows; // what the three ask for their rows, which they do not hold
    });
}

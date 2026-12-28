// What a layer shows of an image over bytes the program goes on writing.
//
// A game of the era that draws its own picture keeps one image over its frame
// buffer, writes the next frame into the buffer, and hands the layer the same
// image or a copy of it. No byte is copied by the program, so what the screen
// shows depends on when the system reads the buffer.
//
// Lines fw.layerbytes.<step>: the colour of the screen's own picture of the
// view after each step -- drawViewHierarchyInRect:afterScreenUpdates:, which
// asks the renderer, not the layer. The buffer is written red, green, blue
// and white in turn.

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "devprobe.h"
#import "fw_common.h"

enum { kSide = 64 };

static void FWFill(uint32_t *bytes, uint32_t colour) {
    for (int i = 0; i < kSide * kSide; ++i) bytes[i] = colour;
}

static CGImageRef FWImageOver(const uint32_t *bytes) {
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, bytes, kSide * kSide * 4, NULL);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGImageRef image = CGImageCreate(kSide, kSide, 8, 32, kSide * 4, rgb,
                                     kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst, provider, NULL, NO,
                                     kCGRenderingIntentDefault);
    CGColorSpaceRelease(rgb);
    CGDataProviderRelease(provider);
    return image;
}

// The colour a bitmap context has where the image was drawn into it.
static NSString *FWDrawn(CGImageRef image) {
    uint8_t px[4] = {0, 0, 0, 0};
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef one = CGBitmapContextCreate(px, 1, 1, 8, 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(one, CGRectMake(-20, -20, kSide, kSide), image);
    CGContextRelease(one);
    CGColorSpaceRelease(rgb);
    const int r = px[0] > 128, g = px[1] > 128, b = px[2] > 128;
    static NSString *const names[8] = {@"black", @"blue", @"green", @"cyan", @"red", @"magenta", @"yellow", @"white"};
    return names[r * 4 + g * 2 + b];
}

static NSString *FWShown(UIView *view) {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(kSide, kSide), YES, 1);
    [view drawViewHierarchyInRect:CGRectMake(0, 0, kSide, kSide) afterScreenUpdates:YES];
    UIImage *shot = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return FWDrawn(shot.CGImage);
}

DP_CASE(fw_layer_bytes, behaviour) {
    if (![UIView instancesRespondToSelector:@selector(drawViewHierarchyInRect:afterScreenUpdates:)]) {
        DPSkip(c, "fw.layerbytes", "no picture of the screen's own before iOS 7");
        return;
    }
    static const uint32_t kRed = 0xffff0000, kGreen = 0xff00ff00, kBlue = 0xff0000ff, kWhite = 0xffffffff;
    uint32_t *bytes = malloc(kSide * kSide * 4);
    UIWindow *window = [[UIApplication sharedApplication].delegate window];
    UIView *view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kSide, kSide)];
    view.layer.actions = [NSDictionary dictionaryWithObject:[NSNull null] forKey:@"contents"];
    [window addSubview:view];
    [CATransaction setDisableActions:YES];

    FWFill(bytes, kRed);
    CGImageRef image = FWImageOver(bytes);
    FWFill(bytes, kGreen);
    view.layer.contents = (__bridge id)image;
    DPReport(c, "fw.layerbytes.written-after-the-image-was-made", YES, nil, DPJStr(FWShown(view)));
    FWFill(bytes, kBlue);
    DPReport(c, "fw.layerbytes.written-and-nothing-set", YES, nil, DPJStr(FWShown(view)));
    view.layer.contents = (__bridge id)image;
    DPReport(c, "fw.layerbytes.the-same-image-set-again", YES, nil, DPJStr(FWShown(view)));
    view.layer.contents = nil;
    view.layer.contents = (__bridge id)image;
    DPReport(c, "fw.layerbytes.the-same-image-after-nil", YES, nil, DPJStr(FWShown(view)));
    FWFill(bytes, kWhite);
    CGImageRef copy = CGImageCreateCopy(image);
    view.layer.contents = (__bridge id)copy;
    DPReport(c, "fw.layerbytes.a-copy-of-it", YES, nil, DPJStr(FWShown(view)));
    DPReport(c, "fw.layerbytes.a-copy-is-another-image", YES, nil, copy != image ? @"true" : @"false");
    CGImageRelease(copy);
    FWFill(bytes, kRed);
    CGImageRef part = CGImageCreateWithImageInRect(image, CGRectMake(0, 0, 32, 32));
    FWFill(bytes, kWhite);
    view.layer.contents = (__bridge id)part;
    DPReport(c, "fw.layerbytes.a-part-of-it", YES, nil, DPJStr(FWShown(view)));
    CGImageRelease(part);
    UIImageView *shown = [[UIImageView alloc] initWithFrame:view.bounds];
    [view addSubview:shown];
    FWFill(bytes, kRed);
    shown.image = [UIImage imageWithCGImage:image];
    DPReport(c, "fw.layerbytes.an-image-view", YES, nil, DPJStr(FWShown(view)));
    FWFill(bytes, kGreen);
    shown.image = [UIImage imageWithCGImage:image];
    DPReport(c, "fw.layerbytes.an-image-view-again", YES, nil, DPJStr(FWShown(view)));
    [shown removeFromSuperview];

    // And drawn into a bitmap: an image of its own over the same bytes.
    FWFill(bytes, kRed);
    CGImageRef drawn = FWImageOver(bytes);
    FWFill(bytes, kGreen);
    DPReport(c, "fw.layerbytes.drawn", YES, nil, DPJStr(FWDrawn(drawn)));
    FWFill(bytes, kBlue);
    DPReport(c, "fw.layerbytes.drawn-again", YES, nil, DPJStr(FWDrawn(drawn)));
    part = CGImageCreateWithImageInRect(drawn, CGRectMake(0, 0, 48, 48));
    FWFill(bytes, kWhite);
    DPReport(c, "fw.layerbytes.a-part-drawn", YES, nil, DPJStr(FWDrawn(part)));
    FWFill(bytes, kRed);
    DPReport(c, "fw.layerbytes.a-part-drawn-again", YES, nil, DPJStr(FWDrawn(part)));
    CGImageRelease(part);
    FWFill(bytes, kGreen);
    UIImage *held = [UIImage imageWithCGImage:drawn];
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(kSide, kSide), YES, 1);
    [held drawInRect:CGRectMake(0, 0, kSide, kSide)];
    CGImageRef out = UIGraphicsGetImageFromCurrentImageContext().CGImage;
    DPReport(c, "fw.layerbytes.a-UIImage-of-it-drawn", YES, nil, DPJStr(FWDrawn(out)));
    UIGraphicsEndImageContext();
    FWFill(bytes, kBlue);
    CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(drawn));
    DPReport(c, "fw.layerbytes.the-provider-copied", YES, nil,
             DPJStr(data && *(const uint32_t *)CFDataGetBytePtr(data) == kBlue ? @"as it is now" : @"as it was"));
    if (data) CFRelease(data);
    CGImageRelease(drawn);
    // Written once more after the layer was given it, in the same turn.
    FWFill(bytes, kRed);
    copy = CGImageCreateCopy(image);
    CGImageRelease(image);
    FWFill(bytes, kGreen);
    view.layer.contents = (__bridge id)copy;
    CGImageRelease(copy);
    FWFill(bytes, kBlue);
    DPAfter(c, 0.5, ^{
        DPReport(c, "fw.layerbytes.written-after-the-set", YES, nil, DPJStr(FWShown(view)));
        FWFill(bytes, kWhite);
        DPAfter(c, 0.5, ^{
            DPReport(c, "fw.layerbytes.written-a-turn-later", YES, nil, DPJStr(FWShown(view)));
            [view removeFromSuperview];
        });
    });
}

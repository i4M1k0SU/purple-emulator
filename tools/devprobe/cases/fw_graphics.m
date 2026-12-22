// CoreGraphics' pixels (behaviour): which bitmap contexts it makes, what a
// fill, a blend, an edge and a conversion between colour spaces leave in
// them, how a PNG or a JPEG decodes -- the bytes the decoder hands out and
// what drawing them leaves -- and what UIKit's encoders write. A game of the
// era made its textures by UIImage, CGContextDrawImage and glTexImage2D, so
// the order of the bytes, the premultiplied alpha and its rounding, and the
// colour management are what its colours and edges are made of.
//
// The images are bytes in fw_images.h, the same on either side. Lines
// fw.graphics.<what>; pixels are said as hex in memory order.

#import <UIKit/UIKit.h>

#import "fw_common.h"
#import "fw_images.h"

static CGColorSpaceRef space(int which) {
    switch (which) {
    case 0: return CGColorSpaceCreateDeviceRGB();
    case 1: return CGColorSpaceCreateDeviceGray();
    case 3: return CGColorSpaceCreateDeviceCMYK();
    default: return NULL;
    }
}

static NSString *alphaName(CGImageAlphaInfo a) {
    static NSString *const names[] = {@"None", @"PremultipliedLast", @"PremultipliedFirst", @"Last", @"First",
                                      @"NoneSkipLast", @"NoneSkipFirst", @"Only"};
    return a < 8 ? names[a] : [NSString stringWithFormat:@"%u", (unsigned)a];
}

static NSString *modelName(CGColorSpaceRef s) {
    if (!s) return @"null";
    static NSString *const names[] = {@"monochrome", @"rgb", @"cmyk", @"lab", @"deviceN", @"indexed", @"pattern"};
    const CGColorSpaceModel m = CGColorSpaceGetModel(s);
    return DPJStr(m >= 0 && m < 7 ? names[m] : [NSString stringWithFormat:@"%d", (int)m]);
}

// A context the size of the image, RGBA premultiplied, the image drawn into
// it 1:1 over nothing: its bytes.
static NSString *rendered(CGImageRef img) {
    const size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    if (w == 0 || h == 0 || w > 64 || h > 64) return @"null";
    NSMutableData *buf = [NSMutableData dataWithLength:w * h * 4];
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef cx = CGBitmapContextCreate(buf.mutableBytes, w, h, 8, w * 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(rgb);
    if (!cx) return @"null";
    CGContextDrawImage(cx, CGRectMake(0, 0, w, h), img);
    CGContextRelease(cx);
    return DPJStr(DPHex(buf.bytes, buf.length));
}

// What an image is and holds: its form, the bytes its provider hands out
// (decoded, in that form), and what drawing it leaves.
static NSString *imageJSON(CGImageRef img) {
    if (!img) return @"null";
    CFDataRef raw = CGDataProviderCopyData(CGImageGetDataProvider(img));
    NSString *bytes = raw ? DPJStr(DPHex(CFDataGetBytePtr(raw), MIN((size_t)CFDataGetLength(raw), (size_t)512))) : @"null";
    const CFIndex rawLength = raw ? CFDataGetLength(raw) : -1;
    if (raw) CFRelease(raw);
    CGColorSpaceRef s = CGImageGetColorSpace(img);
    return DPJObject(@"width", DPJUInt(CGImageGetWidth(img)), @"height", DPJUInt(CGImageGetHeight(img)),
                     @"bitsPerComponent", DPJUInt(CGImageGetBitsPerComponent(img)),
                     @"bitsPerPixel", DPJUInt(CGImageGetBitsPerPixel(img)), @"bytesPerRow", DPJUInt(CGImageGetBytesPerRow(img)),
                     @"bitmapInfo", DPJHex32(CGImageGetBitmapInfo(img)), @"alpha", DPJStr(alphaName(CGImageGetAlphaInfo(img))),
                     @"space", modelName(s), @"components", s ? DPJUInt(CGColorSpaceGetNumberOfComponents(s)) : @"null",
                     @"decode", DPJBool(CGImageGetDecode(img) != NULL), @"interpolate", DPJBool(CGImageGetShouldInterpolate(img)),
                     @"rawLength", DPJInt(rawLength), @"raw", bytes, @"drawn", rendered(img), nil);
}

static CGImageRef imageFromRGBA(const uint8_t *premultiplied, size_t w, size_t h) {
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef cx = CGBitmapContextCreate((void *)premultiplied, w, h, 8, w * 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(rgb);
    CGImageRef img = cx ? CGBitmapContextCreateImage(cx) : NULL;
    if (cx) CGContextRelease(cx);
    return img;
}

// ------------------------------------------------------------------ contexts

typedef struct {
    const char *name;
    size_t bpc, bpp;
    uint32_t info;
    int space; // 0 RGB, 1 grey, 2 none, 3 CMYK
} DPFormat;

static const DPFormat formats[] = {
    {"8.32.PremultipliedLast.rgb", 8, 32, kCGImageAlphaPremultipliedLast, 0},
    {"8.32.PremultipliedFirst.rgb", 8, 32, kCGImageAlphaPremultipliedFirst, 0},
    {"8.32.Last.rgb", 8, 32, kCGImageAlphaLast, 0},
    {"8.32.First.rgb", 8, 32, kCGImageAlphaFirst, 0},
    {"8.32.NoneSkipLast.rgb", 8, 32, kCGImageAlphaNoneSkipLast, 0},
    {"8.32.NoneSkipFirst.rgb", 8, 32, kCGImageAlphaNoneSkipFirst, 0},
    {"8.24.None.rgb", 8, 24, kCGImageAlphaNone, 0},
    {"8.32.PremultipliedFirst|32Little.rgb", 8, 32, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little, 0},
    {"8.32.PremultipliedLast|32Big.rgb", 8, 32, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big, 0},
    {"8.32.PremultipliedLast|32Little.rgb", 8, 32, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Little, 0},
    {"8.32.NoneSkipFirst|32Little.rgb", 8, 32, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, 0},
    {"8.32.NoneSkipLast|32Little.rgb", 8, 32, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Little, 0},
    {"16.64.PremultipliedLast.rgb", 16, 64, kCGImageAlphaPremultipliedLast, 0},
    {"16.64.PremultipliedLast|16Little.rgb", 16, 64, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder16Little, 0},
    {"16.48.None.rgb", 16, 48, kCGImageAlphaNone, 0},
    {"32.128.PremultipliedLast|Float.rgb", 32, 128, kCGImageAlphaPremultipliedLast | kCGBitmapFloatComponents, 0},
    {"32.128.NoneSkipLast|Float.rgb", 32, 128, kCGImageAlphaNoneSkipLast | kCGBitmapFloatComponents, 0},
    {"5.16.NoneSkipFirst.rgb", 5, 16, kCGImageAlphaNoneSkipFirst, 0},
    {"5.16.NoneSkipFirst|16Little.rgb", 5, 16, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder16Little, 0},
    {"5.16.NoneSkipLast.rgb", 5, 16, kCGImageAlphaNoneSkipLast, 0},
    {"8.8.Only.none", 8, 8, kCGImageAlphaOnly, 2},
    {"8.8.None.gray", 8, 8, kCGImageAlphaNone, 1},
    {"8.16.PremultipliedLast.gray", 8, 16, kCGImageAlphaPremultipliedLast, 1},
    {"16.16.None.gray", 16, 16, kCGImageAlphaNone, 1},
    {"32.32.None|Float.gray", 32, 32, kCGImageAlphaNone | kCGBitmapFloatComponents, 1},
    {"8.32.None.cmyk", 8, 32, kCGImageAlphaNone, 3},
    {"8.32.PremultipliedLast.gray", 8, 32, kCGImageAlphaPremultipliedLast, 1},
    {"8.32.PremultipliedLast.none", 8, 32, kCGImageAlphaPremultipliedLast, 2},
    {"4.4.None.gray", 4, 4, kCGImageAlphaNone, 1},
    {"1.1.None.gray", 1, 1, kCGImageAlphaNone, 1},
};

// Which forms CGBitmapContextCreate makes a context of, its own memory and
// the row it chooses; a refusal is a context of NULL.
DP_CASE(fw_bitmap_context_formats, behaviour) {
    for (size_t i = 0; i < sizeof formats / sizeof formats[0]; i++) {
        const DPFormat *f = &formats[i];
        NSString *name = [NSString stringWithFormat:@"fw.graphics.CGBitmapContextCreate.%s", f->name];
        FWTry(c, name.UTF8String, ^{
            CGColorSpaceRef s = space(f->space);
            CGContextRef own = CGBitmapContextCreate(NULL, 3, 2, f->bpc, 0, s, f->info);
            const size_t row = (3 * f->bpp + 7) / 8;
            NSMutableData *buf = [NSMutableData dataWithLength:row * 2 + 16];
            CGContextRef given = CGBitmapContextCreate(buf.mutableBytes, 3, 2, f->bpc, row, s, f->info);
            NSString *ownJSON = own ? DPJObject(@"bytesPerRow", DPJUInt(CGBitmapContextGetBytesPerRow(own)),
                                                @"bitmapInfo", DPJHex32(CGBitmapContextGetBitmapInfo(own)),
                                                @"bitsPerPixel", DPJUInt(CGBitmapContextGetBitsPerPixel(own)),
                                                @"alpha", DPJStr(alphaName(CGBitmapContextGetAlphaInfo(own))), nil)
                                    : @"null";
            DPReport(c, name.UTF8String, own != NULL, nil,
                     DPJObject(@"ownMemory", ownJSON, @"givenMemory", DPJBool(given != NULL), nil));
            if (own) CGContextRelease(own);
            if (given) CGContextRelease(given);
            if (s) CGColorSpaceRelease(s);
        });
    }
    // The row it chooses for a width, and a row given too short, not whole
    // pixels, and longer than it needs.
    FWTry(c, "fw.graphics.CGBitmapContextCreate.rows", ^{
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        NSMutableArray *chosen = [NSMutableArray array];
        for (size_t w = 1; w <= 33; w += 4) {
            CGContextRef cx = CGBitmapContextCreate(NULL, w, 1, 8, 0, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
            [chosen addObject:cx ? DPJUInt(CGBitmapContextGetBytesPerRow(cx)) : @"null"];
            if (cx) CGContextRelease(cx);
        }
        NSMutableArray *given = [NSMutableArray array];
        const size_t rows[] = {15, 16, 17, 18, 20, 64};
        NSMutableData *buf = [NSMutableData dataWithLength:256];
        for (size_t i = 0; i < sizeof rows / sizeof rows[0]; i++) {
            CGContextRef cx = CGBitmapContextCreate(buf.mutableBytes, 4, 2, 8, rows[i], rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
            [given addObject:cx ? DPJUInt(CGBitmapContextGetBytesPerRow(cx)) : @"null"];
            if (cx) CGContextRelease(cx);
        }
        CGColorSpaceRelease(rgb);
        DPReport(c, "fw.graphics.CGBitmapContextCreate.rows", YES, nil,
                 DPJObject(@"own.width1to33by4", DPJArray(chosen), @"given.width4.rows15,16,17,18,20,64", DPJArray(given), nil));
    });
}

// A fill of (1, 128/255, 0) at alpha 128/255, then white with (1, 0, 0) at
// 0.5 over it, in each form that makes a context: the premultiplication and
// its rounding, and where the bytes go.
DP_CASE(fw_bitmap_fill_pixels, behaviour) {
    for (size_t i = 0; i < sizeof formats / sizeof formats[0]; i++) {
        const DPFormat *f = &formats[i];
        NSString *name = [NSString stringWithFormat:@"fw.graphics.fill.%s", f->name];
        CGColorSpaceRef s = space(f->space);
        const size_t row = (2 * f->bpp + 7) / 8;
        NSMutableData *buf = [NSMutableData dataWithLength:row];
        CGContextRef cx = CGBitmapContextCreate(buf.mutableBytes, 2, 1, f->bpc, row, s, f->info);
        if (s) CGColorSpaceRelease(s);
        if (!cx) continue;
        FWTry(c, name.UTF8String, ^{
            memset(buf.mutableBytes, 0xA5, buf.length);
            CGContextSetBlendMode(cx, kCGBlendModeCopy);
            CGContextSetRGBFillColor(cx, 1, 128 / 255.0, 0, 128 / 255.0);
            CGContextFillRect(cx, CGRectMake(0, 0, 1, 1));
            CGContextSetBlendMode(cx, kCGBlendModeNormal);
            CGContextSetRGBFillColor(cx, 1, 1, 1, 1);
            CGContextFillRect(cx, CGRectMake(1, 0, 1, 1));
            CGContextSetRGBFillColor(cx, 1, 0, 0, 0.5);
            CGContextFillRect(cx, CGRectMake(1, 0, 1, 1));
            DPReport(c, name.UTF8String, YES, DPHex(buf.bytes, buf.length), nil);
        });
        CGContextRelease(cx);
    }
    // One colour at six alphas, copied in: each pixel premultiplied.
    FWTry(c, "fw.graphics.fill.alphas", ^{
        const CGFloat alphas[] = {0.1, 0.25, 0.5, 0.75, 1 / 255.0, 254 / 255.0, 0.3, 0.999};
        const size_t n = sizeof alphas / sizeof alphas[0];
        NSMutableData *buf = [NSMutableData dataWithLength:n * 4];
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef cx = CGBitmapContextCreate(buf.mutableBytes, n, 1, 8, n * 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(rgb);
        CGContextSetBlendMode(cx, kCGBlendModeCopy);
        for (size_t i = 0; i < n; i++) {
            CGContextSetRGBFillColor(cx, 0.5, 0.25, 1, alphas[i]);
            CGContextFillRect(cx, CGRectMake(i, 0, 1, 1));
        }
        CGContextRelease(cx);
        DPReport(c, "fw.graphics.fill.alphas", YES, DPHex(buf.bytes, buf.length), nil);
    });
    // Components that are not whole bytes: 0.5, 1/3, 0.1 and 0.9 a channel.
    FWTry(c, "fw.graphics.fill.fractions", ^{
        const CGFloat v[] = {0.5, 1.0 / 3, 0.1, 0.9, 0.501960784, 0.498039216};
        const size_t n = sizeof v / sizeof v[0];
        NSMutableData *buf = [NSMutableData dataWithLength:n * 4];
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef cx = CGBitmapContextCreate(buf.mutableBytes, n, 1, 8, n * 4, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        CGColorSpaceRelease(rgb);
        for (size_t i = 0; i < n; i++) {
            CGContextSetRGBFillColor(cx, v[i], v[i], v[i], 1);
            CGContextFillRect(cx, CGRectMake(i, 0, 1, 1));
        }
        CGContextRelease(cx);
        DPReport(c, "fw.graphics.fill.fractions", YES, DPHex(buf.bytes, buf.length), nil);
    });
}

// Edges: what antialiasing leaves of a diagonal line, a circle, a rectangle
// stroked on whole coordinates, and a glyph, as the alpha of a 16x16 RGBA
// context, a byte a pixel, rows from the top of memory.
static NSString *alphaPlane(void (^draw)(CGContextRef cx)) {
    NSMutableData *buf = [NSMutableData dataWithLength:16 * 16 * 4];
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef cx = CGBitmapContextCreate(buf.mutableBytes, 16, 16, 8, 64, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(rgb);
    if (!cx) return nil;
    CGContextSetRGBFillColor(cx, 0, 0, 0, 1);
    CGContextSetRGBStrokeColor(cx, 0, 0, 0, 1);
    draw(cx);
    CGContextRelease(cx);
    uint8_t alpha[256];
    for (int i = 0; i < 256; i++) alpha[i] = ((const uint8_t *)buf.bytes)[i * 4 + 3];
    return DPHex(alpha, sizeof alpha);
}

DP_CASE(fw_bitmap_antialias, behaviour) {
    NSArray *shapes = @[
        @"line.1,1-15,9.width1", ^(CGContextRef cx) {
            CGContextMoveToPoint(cx, 1, 1);
            CGContextAddLineToPoint(cx, 15, 9);
            CGContextStrokePath(cx);
        },
        @"line.halfPixel.width1", ^(CGContextRef cx) {
            CGContextMoveToPoint(cx, 0, 8.5);
            CGContextAddLineToPoint(cx, 16, 8.5);
            CGContextMoveToPoint(cx, 0, 4);
            CGContextAddLineToPoint(cx, 16, 4);
            CGContextStrokePath(cx);
        },
        @"ellipse.2.5,2.5,11,11", ^(CGContextRef cx) { CGContextFillEllipseInRect(cx, CGRectMake(2.5, 2.5, 11, 11)); },
        @"ellipse.noAntialias", ^(CGContextRef cx) {
            CGContextSetShouldAntialias(cx, false);
            CGContextFillEllipseInRect(cx, CGRectMake(2.5, 2.5, 11, 11));
        },
        @"strokeRect.3,3,10,10", ^(CGContextRef cx) { CGContextStrokeRect(cx, CGRectMake(3, 3, 10, 10)); },
        @"fillRect.0.25,0.25,3.5,3.5", ^(CGContextRef cx) { CGContextFillRect(cx, CGRectMake(0.25, 0.25, 3.5, 3.5)); },
        @"text.Ag.Helvetica12", ^(CGContextRef cx) {
            UIGraphicsPushContext(cx);
            CGContextTranslateCTM(cx, 0, 16);
            CGContextScaleCTM(cx, 1, -1);
            UIFont *font = [UIFont fontWithName:@"Helvetica" size:12];
            if (font) [@"Ag" drawAtPoint:CGPointMake(1, 1) withFont:font];
            UIGraphicsPopContext();
        },
    ];
    for (NSUInteger i = 0; i + 1 < shapes.count; i += 2) {
        NSString *name = [@"fw.graphics.antialias." stringByAppendingString:shapes[i]];
        void (^draw)(CGContextRef) = shapes[i + 1];
        FWTry(c, name.UTF8String, ^{
            NSString *plane = alphaPlane(draw);
            DPReport(c, name.UTF8String, plane != nil, nil, DPJStr(plane));
        });
    }
}

// ------------------------------------------------------------------ colour spaces

static NSString *drawnInto(CGImageRef img, int spaceKind, uint32_t info, size_t bpp) {
    const size_t w = CGImageGetWidth(img), row = w * bpp / 8;
    NSMutableData *buf = [NSMutableData dataWithLength:row];
    CGColorSpaceRef s = space(spaceKind);
    CGContextRef cx = CGBitmapContextCreate(buf.mutableBytes, w, 1, 8, row, s, info);
    if (s) CGColorSpaceRelease(s);
    if (!cx) return @"null";
    CGContextDrawImage(cx, CGRectMake(0, 0, w, 1), img);
    CGContextRelease(cx);
    return DPJStr(DPHex(buf.bytes, buf.length));
}

DP_CASE(fw_colorspace_conversion, behaviour) {
    // Grey values into RGB, and RGB into grey.
    FWTry(c, "fw.graphics.convert.grayIntoRGB", ^{
        const uint8_t grey[4] = {0, 64, 128, 255};
        CGColorSpaceRef g = CGColorSpaceCreateDeviceGray();
        CGContextRef cx = CGBitmapContextCreate((void *)grey, 4, 1, 8, 4, g, (CGBitmapInfo)kCGImageAlphaNone);
        CGImageRef img = CGBitmapContextCreateImage(cx);
        CGContextRelease(cx);
        CGColorSpaceRelease(g);
        DPReport(c, "fw.graphics.convert.grayIntoRGB", img != NULL, nil,
                 drawnInto(img, 0, kCGImageAlphaNoneSkipLast, 32));
        CGImageRelease(img);
    });
    FWTry(c, "fw.graphics.convert.rgbIntoGray", ^{
        const uint8_t rgba[] = {255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 128, 64, 32, 255, 255, 255, 255, 255};
        CGImageRef img = imageFromRGBA(rgba, 5, 1);
        DPReport(c, "fw.graphics.convert.rgbIntoGray", img != NULL, nil, drawnInto(img, 1, kCGImageAlphaNone, 8));
        CGImageRelease(img);
    });
    FWTry(c, "fw.graphics.convert.cmykFill", ^{
        CGColorSpaceRef cmyk = CGColorSpaceCreateDeviceCMYK();
        const CGFloat comps[][5] = {{0, 1, 1, 0, 1}, {0, 0, 0, 1, 1}, {0.5, 0.5, 0.5, 0, 1}, {0, 0, 0, 0, 1}};
        NSMutableData *buf = [NSMutableData dataWithLength:16];
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef cx = CGBitmapContextCreate(buf.mutableBytes, 4, 1, 8, 16, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        CGColorSpaceRelease(rgb);
        for (int i = 0; i < 4; i++) {
            CGColorRef col = CGColorCreate(cmyk, comps[i]);
            CGContextSetFillColorWithColor(cx, col);
            CGContextFillRect(cx, CGRectMake(i, 0, 1, 1));
            CGColorRelease(col);
        }
        CGContextRelease(cx);
        CGColorSpaceRelease(cmyk);
        DPReport(c, "fw.graphics.convert.cmykFill", YES, DPHex(buf.bytes, buf.length), nil);
    });
    // Named spaces: which this system makes, and what a grey of 0.5 in each
    // fills an RGB context of the device's space with.
    NSArray *names = @[ @"kCGColorSpaceSRGB", @"kCGColorSpaceGenericRGB", @"kCGColorSpaceGenericGray",
                        @"kCGColorSpaceGenericCMYK", @"kCGColorSpaceGenericRGBLinear", @"kCGColorSpaceAdobeRGB1998",
                        @"kCGColorSpaceDisplayP3", @"kCGColorSpaceGenericGrayGamma2_2", @"kCGColorSpaceITUR_709" ];
    for (NSString *n in names) {
        NSString *name = [@"fw.graphics.colorSpace." stringByAppendingString:n];
        FWTry(c, name.UTF8String, ^{
            CGColorSpaceRef s = CGColorSpaceCreateWithName((__bridge CFStringRef)n);
            NSString *fill = @"null";
            if (s) {
                const size_t k = CGColorSpaceGetNumberOfComponents(s);
                CGFloat comps[5] = {0.5, 0.5, 0.5, 0.5, 1};
                if (k < 4) comps[k] = 1;
                CGColorRef col = CGColorCreate(s, comps);
                uint8_t px[4] = {0};
                CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
                CGContextRef cx = CGBitmapContextCreate(px, 1, 1, 8, 4, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
                CGColorSpaceRelease(rgb);
                CGContextSetFillColorWithColor(cx, col);
                CGContextFillRect(cx, CGRectMake(0, 0, 1, 1));
                CGContextRelease(cx);
                CGColorRelease(col);
                fill = DPJStr(DPHex(px, 4));
            }
            DPReport(c, name.UTF8String, s != NULL, nil,
                     DPJObject(@"model", modelName(s), @"components", s ? DPJUInt(CGColorSpaceGetNumberOfComponents(s)) : @"null",
                               @"halfIntoDeviceRGB", fill, nil));
            if (s) CGColorSpaceRelease(s);
        });
    }
    FWTry(c, "fw.graphics.UIColor.spaces", ^{
        NSMutableArray *out = [NSMutableArray array];
        NSArray *colors = @[ @"white", [UIColor whiteColor], @"red", [UIColor redColor], @"clear", [UIColor clearColor],
                             @"gray0.5", [UIColor colorWithWhite:0.5 alpha:1], @"rgb", [UIColor colorWithRed:0.1 green:0.2 blue:0.3 alpha:0.4],
                             @"hsb", [UIColor colorWithHue:0.5 saturation:1 brightness:1 alpha:1],
                             @"groupTableViewBackground", [UIColor groupTableViewBackgroundColor],
                             @"lightText", [UIColor lightTextColor] ];
        for (NSUInteger i = 0; i + 1 < colors.count; i += 2) {
            CGColorRef col = [colors[i + 1] CGColor];
            const size_t n = CGColorGetNumberOfComponents(col);
            const CGFloat *k = CGColorGetComponents(col);
            NSMutableArray *comps = [NSMutableArray array];
            for (size_t j = 0; j < n; j++) [comps addObject:DPJDouble(k[j])];
            [out addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(colors[i]),
                                                      DPJObject(@"model", modelName(CGColorGetColorSpace(col)),
                                                                @"components", DPJArray(comps),
                                                                @"pattern", DPJBool(CGColorGetPattern(col) != NULL), nil)]];
        }
        DPReport(c, "fw.graphics.UIColor.spaces", YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
    });
}

// ------------------------------------------------------------------ decoding

typedef struct {
    const char *name;
    const unsigned char *bytes;
    size_t length;
    BOOL jpeg;
} DPEmbedded;

#define DP_IMAGE(n, j) {#n, fw_##n, sizeof fw_##n, j}
static const DPEmbedded embedded[] = {
    DP_IMAGE(png_rgba8, NO),       DP_IMAGE(png_rgb8, NO),          DP_IMAGE(png_gray8, NO),
    DP_IMAGE(png_graya8, NO),      DP_IMAGE(png_palette, NO),       DP_IMAGE(png_rgba16, NO),
    DP_IMAGE(png_rgb8_gamma1, NO), DP_IMAGE(png_rgb8_srgb, NO),     DP_IMAGE(png_rgba8_adam7, NO),
    DP_IMAGE(png_cgbi_rgba8, NO),  DP_IMAGE(jpeg_baseline444, YES), DP_IMAGE(jpeg_baseline420, YES),
    DP_IMAGE(jpeg_progressive, YES), DP_IMAGE(jpeg_gray, YES),
};

// Each image by CoreGraphics' own decoder (CGImageCreateWithPNGDataProvider
// or ...JPEG...) and by UIImage's.
DP_CASE(fw_image_decoding, behaviour) {
    for (size_t i = 0; i < sizeof embedded / sizeof embedded[0]; i++) {
        const DPEmbedded *e = &embedded[i];
        NSData *data = [NSData dataWithBytes:e->bytes length:e->length];
        NSString *cgName = [NSString stringWithFormat:@"fw.graphics.decode.CGImageCreateWith%@DataProvider.%s",
                                                      e->jpeg ? @"JPEG" : @"PNG", e->name];
        FWTry(c, cgName.UTF8String, ^{
            CGDataProviderRef p = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
            CGImageRef img = e->jpeg ? CGImageCreateWithJPEGDataProvider(p, NULL, false, kCGRenderingIntentDefault)
                                     : CGImageCreateWithPNGDataProvider(p, NULL, false, kCGRenderingIntentDefault);
            CGDataProviderRelease(p);
            DPReport(c, cgName.UTF8String, img != NULL, nil, imageJSON(img));
            if (img) CGImageRelease(img);
        });
        NSString *uiName = [NSString stringWithFormat:@"fw.graphics.decode.UIImage.imageWithData.%s", e->name];
        FWTry(c, uiName.UTF8String, ^{
            UIImage *u = [UIImage imageWithData:data];
            DPReport(c, uiName.UTF8String, u != nil, nil,
                     u ? DPJObject(@"size", FWJSize(u.size), @"scale", DPJDouble(u.scale),
                                   @"orientation", DPJInt(u.imageOrientation), @"image", imageJSON(u.CGImage), nil)
                       : @"null");
        });
    }
}

// ------------------------------------------------------------------ encoding

// A PNG's chunks, by type and length, and its IHDR.
static NSString *pngChunks(NSData *d) {
    if (!d) return @"null";
    const uint8_t *p = d.bytes;
    NSMutableArray *chunks = [NSMutableArray array];
    NSString *ihdr = @"null";
    for (size_t at = 8; at + 12 <= d.length;) {
        const uint32_t len = (uint32_t)p[at] << 24 | (uint32_t)p[at + 1] << 16 | (uint32_t)p[at + 2] << 8 | p[at + 3];
        NSString *type = [[NSString alloc] initWithBytes:p + at + 4 length:4 encoding:NSASCIIStringEncoding] ?: @"????";
        [chunks addObject:DPJStr([NSString stringWithFormat:@"%@:%u", type, len])];
        if ([type isEqualToString:@"IHDR"] && len >= 13 && at + 8 + 13 <= d.length) ihdr = DPJStr(DPHex(p + at + 8, 13));
        if ((size_t)len > d.length) break;
        at += 12 + len;
    }
    return DPJObject(@"chunks", DPJArray(chunks), @"IHDR", ihdr, nil);
}

static NSString *jpegMarkers(NSData *d) {
    if (!d) return @"null";
    const uint8_t *p = d.bytes;
    NSMutableArray *markers = [NSMutableArray array];
    for (size_t at = 2; at + 4 <= d.length && p[at] == 0xFF;) {
        const uint8_t m = p[at + 1];
        const size_t len = (size_t)p[at + 2] << 8 | p[at + 3];
        [markers addObject:DPJStr([NSString stringWithFormat:@"%02X:%zu", m, len])];
        if (m == 0xDA) break;
        at += 2 + len;
    }
    return DPJArray(markers);
}

DP_CASE(fw_image_encoding, behaviour) {
    const uint8_t straight[6][4] = {{255, 0, 0, 128}, {0, 255, 0, 255}, {0, 0, 255, 0},
                                    {255, 255, 255, 64}, {200, 100, 50, 200}, {10, 20, 30, 1}};
    uint8_t premultiplied[24];
    for (int i = 0; i < 6; i++) {
        for (int k = 0; k < 3; k++) premultiplied[i * 4 + k] = (uint8_t)((straight[i][k] * straight[i][3] + 127) / 255);
        premultiplied[i * 4 + 3] = straight[i][3];
    }
    const uint8_t *pm = premultiplied;
    FWTry(c, "fw.graphics.encode.PNG.rgba", ^{
        CGImageRef img = imageFromRGBA(pm, 3, 2);
        NSData *png = UIImagePNGRepresentation([UIImage imageWithCGImage:img]);
        CGImageRelease(img);
        CGDataProviderRef p = png ? CGDataProviderCreateWithCFData((__bridge CFDataRef)png) : NULL;
        CGImageRef back = p ? CGImageCreateWithPNGDataProvider(p, NULL, false, kCGRenderingIntentDefault) : NULL;
        if (p) CGDataProviderRelease(p);
        DPReport(c, "fw.graphics.encode.PNG.rgba", png != nil, nil,
                 DPJObject(@"length", DPJUInt(png.length), @"png", pngChunks(png),
                           @"bytes", png ? DPJStr(DPHex(png.bytes, MIN(png.length, (NSUInteger)400))) : @"null",
                           @"decodedBack", imageJSON(back), nil));
        if (back) CGImageRelease(back);
    });
    FWTry(c, "fw.graphics.encode.PNG.opaqueScale2", ^{
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(2, 1), YES, 2);
        [[UIColor colorWithRed:0.2 green:0.4 blue:0.6 alpha:1] setFill];
        UIRectFill(CGRectMake(0, 0, 2, 1));
        UIImage *u = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        NSData *png = UIImagePNGRepresentation(u);
        DPReport(c, "fw.graphics.encode.PNG.opaqueScale2", png != nil, nil,
                 DPJObject(@"length", DPJUInt(png.length), @"png", pngChunks(png), nil));
    });
    FWTry(c, "fw.graphics.encode.JPEG.0.9", ^{
        uint8_t px[8 * 8 * 4];
        for (int y = 0; y < 8; y++)
            for (int x = 0; x < 8; x++) {
                uint8_t *q = px + (y * 8 + x) * 4;
                q[0] = (uint8_t)(x * 32), q[1] = (uint8_t)(y * 32), q[2] = 128, q[3] = 255;
            }
        CGImageRef img = imageFromRGBA(px, 8, 8);
        NSData *jpg = UIImageJPEGRepresentation([UIImage imageWithCGImage:img], 0.9);
        CGImageRelease(img);
        CGDataProviderRef p = jpg ? CGDataProviderCreateWithCFData((__bridge CFDataRef)jpg) : NULL;
        CGImageRef back = p ? CGImageCreateWithJPEGDataProvider(p, NULL, false, kCGRenderingIntentDefault) : NULL;
        if (p) CGDataProviderRelease(p);
        DPReport(c, "fw.graphics.encode.JPEG.0.9", jpg != nil, nil,
                 DPJObject(@"length", DPJUInt(jpg.length), @"markers", jpegMarkers(jpg), @"decodedBack", imageJSON(back), nil));
        if (back) CGImageRelease(back);
    });
}

// ------------------------------------------------------------------ scaling and image contexts

// A 2x2 checker (black, white / white, black) drawn into 8x8 grey at each
// interpolation, and an 8x8 gradient drawn into 2x2.
DP_CASE(fw_image_scaled, behaviour) {
    const uint8_t checker[16] = {0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 0, 0, 0, 255};
    CGImageRef small = imageFromRGBA(checker, 2, 2);
    uint8_t ramp[8 * 8 * 4];
    for (int i = 0; i < 64; i++) ramp[i * 4] = ramp[i * 4 + 1] = ramp[i * 4 + 2] = (uint8_t)(i * 4), ramp[i * 4 + 3] = 255;
    CGImageRef big = imageFromRGBA(ramp, 8, 8);
    const CGInterpolationQuality qualities[] = {kCGInterpolationDefault, kCGInterpolationNone, kCGInterpolationLow,
                                                kCGInterpolationHigh};
    const char *qnames[] = {"Default", "None", "Low", "High"};
    for (int q = 0; q < 4; q++) {
        NSString *name = [NSString stringWithFormat:@"fw.graphics.scaled.%s", qnames[q]];
        const CGInterpolationQuality quality = qualities[q];
        FWTry(c, name.UTF8String, ^{
            uint8_t up[64], down[4];
            CGColorSpaceRef g = CGColorSpaceCreateDeviceGray();
            CGContextRef cx = CGBitmapContextCreate(up, 8, 8, 8, 8, g, (CGBitmapInfo)kCGImageAlphaNone);
            CGContextSetInterpolationQuality(cx, quality);
            CGContextDrawImage(cx, CGRectMake(0, 0, 8, 8), small);
            CGContextRelease(cx);
            cx = CGBitmapContextCreate(down, 2, 2, 8, 2, g, (CGBitmapInfo)kCGImageAlphaNone);
            CGContextSetInterpolationQuality(cx, quality);
            CGContextDrawImage(cx, CGRectMake(0, 0, 2, 2), big);
            CGContextRelease(cx);
            CGColorSpaceRelease(g);
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"up2to8", DPJStr(DPHex(up, sizeof up)), @"down8to2", DPJStr(DPHex(down, sizeof down)), nil));
        });
    }
    CGImageRelease(small);
    CGImageRelease(big);
}

static NSString *imageContextJSON(UIImage *u, CGContextRef cx) {
    CGImageRef img = u.CGImage;
    const CGAffineTransform t = cx ? CGContextGetCTM(cx) : CGAffineTransformIdentity;
    return DPJObject(@"size", FWJSize(u.size), @"scale", DPJDouble(u.scale),
                     @"pixels", FWJSize(CGSizeMake(CGImageGetWidth(img), CGImageGetHeight(img))),
                     @"bitsPerPixel", DPJUInt(CGImageGetBitsPerPixel(img)), @"bytesPerRow", DPJUInt(CGImageGetBytesPerRow(img)),
                     @"bitmapInfo", DPJHex32(CGImageGetBitmapInfo(img)), @"space", modelName(CGImageGetColorSpace(img)),
                     @"contextInfo", cx ? DPJHex32(CGBitmapContextGetBitmapInfo(cx)) : @"null",
                     @"ctm", DPJArray(@[ DPJDouble(t.a), DPJDouble(t.b), DPJDouble(t.c), DPJDouble(t.d), DPJDouble(t.tx), DPJDouble(t.ty) ]),
                     nil);
}

DP_CASE(fw_image_contexts, behaviour) {
    const struct {
        const char *name;
        BOOL opaque;
        CGFloat scale;
        BOOL plain;
    } forms[] = {{"opaqueNO.scale0", NO, 0, NO}, {"opaqueYES.scale0", YES, 0, NO}, {"opaqueNO.scale1", NO, 1, NO},
                 {"opaqueNO.scale3", NO, 3, NO}, {"UIGraphicsBeginImageContext", NO, 1, YES}};
    for (size_t i = 0; i < sizeof forms / sizeof forms[0]; i++) {
        NSString *name = [NSString stringWithFormat:@"fw.graphics.imageContext.%s", forms[i].name];
        if (forms[i].plain) UIGraphicsBeginImageContext(CGSizeMake(10, 10));
        else UIGraphicsBeginImageContextWithOptions(CGSizeMake(10, 10), forms[i].opaque, forms[i].scale);
        FWTry(c, name.UTF8String, ^{
            CGContextRef cx = UIGraphicsGetCurrentContext();
            UIImage *u = UIGraphicsGetImageFromCurrentImageContext();
            DPReport(c, name.UTF8String, u != nil, nil, imageContextJSON(u, cx));
        });
        UIGraphicsEndImageContext();
    }
}

// UIImage's @2x lookup of a file: a one-pixel image and its two-pixel @2x
// written to the app's temporary directory, asked by the plain name, the @2x
// name and no extension, and removed.
DP_CASE(fw_image_files_at_2x, behaviour) {
    NSString *dir = NSTemporaryDirectory();
    NSString *one = [dir stringByAppendingPathComponent:@"devprobe-fw-img.png"];
    NSString *two = [dir stringByAppendingPathComponent:@"devprobe-fw-img@2x.png"];
    const uint8_t px[16] = {255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255};
    CGImageRef a = imageFromRGBA(px, 1, 1), b = imageFromRGBA(px, 2, 2);
    [UIImagePNGRepresentation([UIImage imageWithCGImage:a]) writeToFile:one atomically:YES];
    [UIImagePNGRepresentation([UIImage imageWithCGImage:b]) writeToFile:two atomically:YES];
    CGImageRelease(a);
    CGImageRelease(b);
    NSArray *asks = @[ @"plain", one, @"at2x", two, @"noExtension", [one stringByDeletingPathExtension] ];
    for (NSUInteger i = 0; i + 1 < asks.count; i += 2) {
        NSString *name = [@"fw.graphics.imageWithContentsOfFile." stringByAppendingString:asks[i]];
        FWTry(c, name.UTF8String, ^{
            UIImage *u = [UIImage imageWithContentsOfFile:asks[i + 1]];
            DPReport(c, name.UTF8String, u != nil, nil,
                     u ? DPJObject(@"size", FWJSize(u.size), @"scale", DPJDouble(u.scale),
                                   @"pixels", DPJUInt(CGImageGetWidth(u.CGImage)), nil)
                       : @"null");
        });
    }
    [[NSFileManager defaultManager] removeItemAtPath:one error:NULL];
    [[NSFileManager defaultManager] removeItemAtPath:two error:NULL];
}

// How large a picture is that is asked for by its whole name, @2x and all
// (device). An iPad app of iOS 3.2 doubled the pictures of its phone version
// and named them that way before the ending meant anything to UIKit; whether the
// answer is told in points or in pixels decides how large the app draws them.
//   fw.image.named.2x   what +imageNamed: and a file's path answer for
//                       Default@2x.png (640x960 pixels) of the app's own bundle,
//                       with the ending and without it: size and scale

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSString *pictureSays(UIImage *image) {
    if (!image) return @"none";
    return [NSString stringWithFormat:@"%.0fx%.0f at %.0f, %zux%zu pixels", image.size.width, image.size.height,
                                      image.scale, CGImageGetWidth(image.CGImage), CGImageGetHeight(image.CGImage)];
}

DP_CASE(fw_image_named_2x, device) {
    NSMutableArray *rows = [NSMutableArray array];
    for (NSString *name in @[ @"Default@2x.png", @"Default@2x", @"Default.png", @"Default-568h@2x.png" ])
        [rows addObject:DPJStr([NSString stringWithFormat:@"named %@: %@", name, pictureSays([UIImage imageNamed:name])])];
    NSString *at = [[NSBundle mainBundle] pathForResource:@"Default@2x" ofType:@"png"];
    [rows addObject:DPJStr([NSString stringWithFormat:@"file: %@", pictureSays([UIImage imageWithContentsOfFile:at])])];
    [rows addObject:DPJStr([NSString stringWithFormat:@"init with file: %@",
                                                      pictureSays([[UIImage alloc] initWithContentsOfFile:at])])];
    [rows addObject:DPJStr([NSString stringWithFormat:@"data: %@",
                                                      pictureSays([UIImage imageWithData:[NSData dataWithContentsOfFile:at]])])];
    [rows addObject:DPJStr([NSString stringWithFormat:@"screen: %.0f", [UIScreen mainScreen].scale])];
    DPReport(c, "fw.image.named.2x", YES, nil, DPJArray(rows));
}

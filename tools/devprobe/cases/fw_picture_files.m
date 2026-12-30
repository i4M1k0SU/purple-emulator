// Which of the files of one picture an app is given that asks for it by its
// plain name (device). The bundle has them in the sizes a screen's scale and the
// idiom are spelt with, each of its own size, so that the answer names its file:
// a picture made for a screen the device has not would be a picture of more
// pixels than the app was made for.
//   fw.picture.files.named   what +imageNamed: answers for each name
//   fw.picture.files.file    what a file's path answers, +imageWithContentsOfFile:
//                            and -initWithContentsOfFile: alike

#import <UIKit/UIKit.h>

#import <objc/runtime.h>

#import "fw_common.h"
#import "runner.h"

static NSString *fileSays(UIImage *image) {
    if (!image) return @"none";
    return [NSString stringWithFormat:@"%zu pixels at %.0f", CGImageGetWidth(image.CGImage), image.scale];
}

// The pictures of tools/devprobe/build.py's PICTURES, by what of each there is.
static NSArray *askedFor(void) {
    return @[ @"Pic-123.png", @"Pic-123", @"Pic-123@2x.png", @"Pic-123@3x.png", @"Pic-13.png", @"Pic-23.png", @"Pic-3.png",
              @"Pic-12.png", @"Pic-device.png", @"Pic-pad.png", @"Pic-phone3.png",
              @"Pic-order.png", @"Pic-order~iphone.png", @"Pic-order~ipad.png", @"Pic-catalog" ];
}

static void askForThem(DPCase *c, const char *by_name, const char *by_file) {
    NSMutableArray *named = [NSMutableArray array], *file = [NSMutableArray array];
    for (NSString *name in askedFor()) {
        [named addObject:DPJStr([NSString stringWithFormat:@"%@: %@", name, fileSays([UIImage imageNamed:name])])];
        NSString *at = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:name];
        NSString *one = fileSays([UIImage imageWithContentsOfFile:at]);
        NSString *other = fileSays([[UIImage alloc] initWithContentsOfFile:at]);
        [file addObject:DPJStr([NSString stringWithFormat:@"%@: %@%@", name, one,
                                    [one isEqual:other] ? @"" : [@", made with it " stringByAppendingString:other]])];
    }
    DPReport(c, by_name, YES, nil, DPJArray(named));
    DPReport(c, by_file, YES, nil, DPJArray(file));
}

DP_CASE(fw_picture_files, device) { askForThem(c, "fw.picture.files.named", "fw.picture.files.file"); }

static CGFloat scaleOfOne(__unused id me, __unused SEL cmd) { return 1; }

DP_CASE(fw_picture_files_one, device) {
    if (![DPAskedFor() isEqual:@"fw_picture_files_one"]) {
        DPSkip(c, "fw.picture.one.named", "asked for by name in a launch of its own");
        return;
    }
    method_setImplementation(class_getInstanceMethod([UIScreen class], @selector(scale)), (IMP)scaleOfOne);
    askForThem(c, "fw.picture.one.named", "fw.picture.one.file");
}

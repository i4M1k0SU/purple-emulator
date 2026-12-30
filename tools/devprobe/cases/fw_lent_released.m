// A CFRelease of an object the program was only lent: a file's URL out of
// +[NSURL fileURLWithPath:], given back as if a Create function had made it.
//
// Games of iPhone OS 2 and 3 open each sound that way, with the retain left out
// that the sample they were copied from had. fw_lent_released makes the mistake
// as the program is launched, and so is asked for by name:
// fw.lent.released.held is the URL's count before and after the release,
// fw.lent.released.lived that the program is there a second later. No line of
// the second kind is a program that ended with the pool.
// fw_lent_counts: fw.lent.counts, the counts of a few objects just handed over.

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "devprobe.h"
#import "runner.h"

// Sent by hand, so that ARC neither takes the answer out of its pool nor
// releases it.
static CFTypeRef lent(Class from, SEL how, id with) {
    return ((CFTypeRef(*)(Class, SEL, id))objc_msgSend)(from, how, with);
}

static NSString *aPath(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"a sound of some length.wav"];
}

DP_CASE(fw_lent_counts, device) {
    @autoreleasepool {
        NSMutableDictionary *counts = [NSMutableDictionary dictionary];
        counts[@"file url"] = @(CFGetRetainCount(lent([NSURL class], @selector(fileURLWithPath:), aPath())));
        counts[@"url"] = @(CFGetRetainCount(
            lent([NSURL class], @selector(URLWithString:), @"http://localhost/a/page/of/some/length")));
        counts[@"array"] = @(CFGetRetainCount(lent([NSArray class], @selector(arrayWithObject:), aPath())));
        counts[@"copied string"] =
            @(CFGetRetainCount(lent([NSMutableString class], @selector(stringWithString:), aPath())));
        NSMutableArray *said = [NSMutableArray array];
        for (NSString *name in [counts.allKeys sortedArrayUsingSelector:@selector(compare:)])
            [said addObject:DPJStr([NSString stringWithFormat:@"%@ %@", name, counts[name]])];
        DPReport(c, "fw.lent.counts", YES, nil, DPJArray(said));
    }
}

static NSString *s_held;

// In no pool but the one the launch is made in, where such a game loads its
// sounds: a case has a pool of its own around it.
static void launched(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object,
                     CFDictionaryRef info) {
    if (![DPAskedFor() isEqual:@"fw_lent_released"]) return;
    CFTypeRef url = lent([NSURL class], @selector(fileURLWithPath:), aPath());
    const long before = CFGetRetainCount(CFRetain(url));
    CFRelease(url);
    s_held = [NSString stringWithFormat:@"%ld, %ld", before, (long)CFGetRetainCount(url)];
    CFRelease(url);
}
__attribute__((constructor)) static void listen(void) {
    CFNotificationCenterAddObserver(CFNotificationCenterGetLocalCenter(), &s_held, launched,
                                    (__bridge CFStringRef)UIApplicationDidFinishLaunchingNotification, NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}

DP_CASE(fw_lent_released, device) {
    if (![DPAskedFor() isEqual:@"fw_lent_released"]) {
        DPSkip(c, "fw.lent.released", "asked for by name in a launch of its own");
        return;
    }
    DPReport(c, "fw.lent.released.held", YES, nil, DPJStr(s_held ?: @"not made"));
    DPAfter(c, 1, ^{
        DPReport(c, "fw.lent.released.lived", YES, nil, DPJBool(YES));
    });
}

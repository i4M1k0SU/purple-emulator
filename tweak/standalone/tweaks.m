#import "tweaks.h"

#import "slices.h"

#include <mach-o/dyld.h>
#include <string.h>
#include <strings.h>

// What a filter names under a key: a list, or one name alone.
static NSArray *namedBy(NSDictionary *filter, NSString *key) {
    id value = filter[key];
    if (!value) return nil;
    return [value isKindOfClass:NSArray.class] ? (NSArray *)value : @[ value ];
}

// The systems it is for, by CoreFoundation's version: from the first, and to
// before the second when there is one. The app is told the system's own.
static BOOL fitsSystem(NSArray *versions) {
    for (id version in versions)
        if (![version respondsToSelector:@selector(doubleValue)]) return NO;
    if (versions.count > 0 && kCFCoreFoundationVersionNumber < [versions[0] doubleValue]) return NO;
    return versions.count < 2 || kCFCoreFoundationVersionNumber < [versions[1] doubleValue];
}

// Whether the framework with this identifier is in the process: an image X in
// X.framework, for an identifier that ends in X, as every framework's of the era
// does, whatever its case.
//
// Not CFBundleGetBundleWithIdentifier: for an identifier it has not met it makes
// a bundle of every image in the process first, 0.13 s on an iPad and three
// times that where their pages had not been read -- at every launch, for a tweak
// that is for some other app.
static BOOL isInTheProcess(NSString *identifier) {
    const char *name = identifier.pathExtension.UTF8String;
    if (!name || !*name) return NO;
    for (uint32_t i = 0, count = _dyld_image_count(); i < count; ++i) {
        const char *image = _dyld_get_image_name(i);
        const char *last = image ? strrchr(image, '/') : NULL;
        const char *in = last && strcasecmp(last + 1, name) == 0 ? strstr(image, ".framework/") : NULL;
        if (!in) continue;
        NSString *framework = [[NSString alloc] initWithBytes:image
                                                       length:(NSUInteger)(in - image) + strlen(".framework")
                                                     encoding:NSUTF8StringEncoding];
        const BOOL it = [[NSBundle bundleWithPath:framework].bundleIdentifier isEqualToString:identifier];
#if !__has_feature(objc_arc)
        [framework release];
#endif
        if (it) return YES;
    }
    return NO;
}

// Substrate's rules. Under each key one name that fits is enough, every key
// there is has to have one, and with `Mode` "Any" one key does.
static BOOL fits(NSDictionary *filter, NSString *identifier, NSString *executable) {
    if (!fitsSystem(namedBy(filter, @"CoreFoundationVersion"))) return NO;
    NSUInteger keys = 0, fitting = 0;
    for (NSString *key in @[ @"Bundles", @"Executables", @"Classes" ]) {
        NSArray *names = namedBy(filter, key);
        if (!names) continue;
        ++keys;
        for (id name in names) {
            if (![name isKindOfClass:NSString.class]) continue;
            // A bundle is the app's own or a framework's in the process: a
            // tweak for every app with a screen names com.apple.UIKit.
            const BOOL one = [key isEqualToString:@"Bundles"]
                                 ? [name isEqualToString:identifier] || isInTheProcess(name)
                             : [key isEqualToString:@"Executables"] ? [name isEqualToString:executable]
                                                                    : NSClassFromString(name) != nil;
            if (!one) continue;
            ++fitting;
            break;
        }
    }
    const id mode = filter[@"Mode"];
    return [mode isEqual:@"Any"] ? fitting > 0 : keys > 0 && fitting == keys;
}

// Whether it is for this app by name, and not only for the frameworks in it.
static BOOL namesTheApp(NSDictionary *filter, NSString *identifier, NSString *executable) {
    return [namedBy(filter, @"Bundles") containsObject:identifier] ||
           [namedBy(filter, @"Executables") containsObject:executable];
}

NSArray<NSString *> *StandaloneTweaks(NSString *directory, NSString *identifier, NSString *executable,
                                      void (^say)(NSString *words)) {
    NSError *why = nil;
    NSArray<NSString *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:&why];
    if (!files) {
        say([NSString stringWithFormat:@"none can be read: %@", why.localizedDescription]);
        return @[];
    }
    NSMutableArray<NSString *> *ours = [NSMutableArray array];
    NSUInteger all = 0;
    for (NSString *file in [files sortedArrayUsingSelector:@selector(compare:)]) {
        if (![file.pathExtension isEqualToString:@"dylib"]) continue;
        ++all;
        NSString *path = [directory stringByAppendingPathComponent:file];
        NSDictionary *about = [NSDictionary
            dictionaryWithContentsOfFile:[path.stringByDeletingPathExtension stringByAppendingPathExtension:@"plist"]];
        NSDictionary *filter = about[@"Filter"];
        if (![filter isKindOfClass:NSDictionary.class] || !fits(filter, identifier, executable)) continue;
        const StandaloneCode code = StandaloneCodeOf(path);
        if (!(code & StandaloneCodeThirtyTwoBit))
            say([NSString stringWithFormat:@"%@ is for this app and has no 32-bit code", file]);
        else if ((code & StandaloneCodeSixtyFourBit) && !namesTheApp(filter, identifier, executable))
            // One for every app: the jailbreak's loader has put its other half
            // into the host, whose UIKit is the guest's too.
            say([NSString stringWithFormat:@"%@ is for every app, and is in the host already", file]);
        else
            [ours addObject:path];
    }
    say([NSString stringWithFormat:@"%lu installed, %lu for this app", (unsigned long)all, (unsigned long)ours.count]);
    return ours;
}

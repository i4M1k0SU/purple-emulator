// What a bundle's URLs are relative to: for each call of CFBundle and of
// NSBundle that answers a URL of the app's own bundle, the URL's own string,
// its base's, the path CFURLGetFileSystemRepresentation gives of it alone and
// against its base, and whether a buffer of 64 bytes held the first of them.
//
// An app of these years listed its sounds with CFBundleCopyResourceURLsOfType
// and kept the unresolved path of each as the sound's name. The app's own
// directory is said as <app>, the place it lives in being this install's.
//
// The same lists of a bundle that has a directory and a localisation in it,
// which this app has not: devprobe-bundle/T.bundle in the app's own temporary
// directory, removed first if a run that died left it and removed when the
// case is over; it is said as <app> too. A line is fw.bundle-url.<call>.

#import <Foundation/Foundation.h>

#import "devprobe.h"

static NSString *s_app;  // what <app> stands for

static NSString *said(NSString *s) {
    if (!s) return @"nil";
    NSString *app = s_app;
    NSString *bare = [app hasPrefix:@"/private"] ? [app substringFromIndex:8] : app;
    NSString *in_private = [@"/private" stringByAppendingString:bare];
    s = [s stringByReplacingOccurrencesOfString:in_private withString:@"<private app>"];
    s = [s stringByReplacingOccurrencesOfString:bare withString:@"<app>"];
    // As a relative path says it: the directory's own name.
    return [s stringByReplacingOccurrencesOfString:[bare lastPathComponent] withString:@"<name>"];
}

static NSString *path(CFURLRef url, Boolean against_base, CFIndex room) {
    UInt8 bytes[1024] = "";
    if (!CFURLGetFileSystemRepresentation(url, against_base, bytes, room)) return @"no room";
    return said([NSString stringWithUTF8String:(const char *)bytes]);
}

static void url(DPCase *c, const char *call, CFURLRef u) {
    char name[128];
    snprintf(name, sizeof name, "fw.bundle-url.%s", call);
    if (!u) {
        DPReport(c, name, YES, nil, DPJStr(@"none"));
        return;
    }
    CFURLRef base = CFURLGetBaseURL(u);
    NSString *line = [NSString
        stringWithFormat:@"string %@, base %@, path %@, resolved %@, in 64 bytes: %@", said((__bridge NSString *)CFURLGetString(u)),
                         base ? said((__bridge NSString *)CFURLGetString(base)) : @"nil", path(u, false, 1024),
                         path(u, true, 1024), path(u, false, 64)];
    DPReport(c, name, YES, nil, DPJStr(line));
}

static void owned(DPCase *c, const char *call, CFURLRef u) {
    url(c, call, u);
    if (u) CFRelease(u);
}

static void first(DPCase *c, const char *call, CFArrayRef urls) {
    // The one called Default.png, so that the order is not asked about.
    CFURLRef found = NULL;
    for (CFIndex i = 0; urls && i < CFArrayGetCount(urls); i++) {
        CFURLRef one = (CFURLRef)CFArrayGetValueAtIndex(urls, i);
        if ([[(__bridge NSURL *)one lastPathComponent] isEqualToString:@"Default.png"]) found = one;
    }
    url(c, call, found);
}

static void ofBundle(DPCase *c, const char *whose, CFBundleRef b) {
    char call[96];
#define CALL(n) (snprintf(call, sizeof call, "%s:%s", whose, n), call)
    owned(c, CALL("CopyBundleURL"), CFBundleCopyBundleURL(b));
    owned(c, CALL("CopyResourcesDirectoryURL"), CFBundleCopyResourcesDirectoryURL(b));
    owned(c, CALL("CopySupportFilesDirectoryURL"), CFBundleCopySupportFilesDirectoryURL(b));
    owned(c, CALL("CopyPrivateFrameworksURL"), CFBundleCopyPrivateFrameworksURL(b));
    owned(c, CALL("CopySharedFrameworksURL"), CFBundleCopySharedFrameworksURL(b));
    owned(c, CALL("CopySharedSupportURL"), CFBundleCopySharedSupportURL(b));
    owned(c, CALL("CopyBuiltInPlugInsURL"), CFBundleCopyBuiltInPlugInsURL(b));
    owned(c, CALL("CopyResourceURL"), CFBundleCopyResourceURL(b, CFSTR("Default"), CFSTR("png"), NULL));
    owned(c, CALL("CopyResourceURL:whole-name"), CFBundleCopyResourceURL(b, CFSTR("Default.png"), NULL, NULL));
    owned(c, CALL("CopyResourceURLForLocalization"),
          CFBundleCopyResourceURLForLocalization(b, CFSTR("Default"), CFSTR("png"), NULL, CFSTR("en")));
    CFArrayRef urls = CFBundleCopyResourceURLsOfType(b, CFSTR("png"), NULL);
    first(c, CALL("CopyResourceURLsOfType"), urls);
    if (urls) CFRelease(urls);
    urls = CFBundleCopyResourceURLsOfTypeForLocalization(b, CFSTR("png"), NULL, CFSTR("en"));
    first(c, CALL("CopyResourceURLsOfTypeForLocalization"), urls);
    if (urls) CFRelease(urls);
    // Twice, and after a resource was looked for: the first answer is made
    // and the second may be a kept one.
    owned(c, CALL("CopyExecutableURL"), CFBundleCopyExecutableURL(b));
    owned(c, CALL("CopyExecutableURL:again"), CFBundleCopyExecutableURL(b));
    owned(c, CALL("CopyAuxiliaryExecutableURL"),
          CFBundleCopyAuxiliaryExecutableURL(b, (__bridge CFStringRef)[[[NSBundle mainBundle] executablePath]
                                                    lastPathComponent]));
#undef CALL
}

// Every URL of a list, by the file's own name.
static void every(DPCase *c, const char *call, CFArrayRef urls) {
    char name[96];
    snprintf(name, sizeof name, "fw.bundle-url.%s", call);
    DPReport(c, name, YES, nil, DPJStr([NSString stringWithFormat:@"%ld", urls ? (long)CFArrayGetCount(urls) : -1L]));
    for (CFIndex i = 0; urls && i < CFArrayGetCount(urls); i++) {
        CFURLRef one = (CFURLRef)CFArrayGetValueAtIndex(urls, i);
        snprintf(name, sizeof name, "%s:%s", call, [[(__bridge NSURL *)one lastPathComponent] UTF8String]);
        url(c, name, one);
    }
}

static void withDirectories(DPCase *c) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"devprobe-bundle"];
    [files removeItemAtPath:dir error:NULL];
    NSString *made = [dir stringByAppendingPathComponent:@"T.bundle"];
    for (NSString *in in @[ @"sub", @"en.lproj" ])
        [files createDirectoryAtPath:[made stringByAppendingPathComponent:in]
            withIntermediateDirectories:YES attributes:nil error:NULL];
    for (NSString *file in @[ @"a.png", @"sub/b.png", @"en.lproj/c.png" ])
        [[@"x" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[made stringByAppendingPathComponent:file]
                                                        atomically:NO];
    s_app = made;
    CFBundleRef b = CFBundleCreate(NULL, (__bridge CFURLRef)[NSURL fileURLWithPath:made isDirectory:YES]);
    CFArrayRef urls = CFBundleCopyResourceURLsOfType(b, CFSTR("png"), NULL);
    every(c, "made:CopyResourceURLsOfType", urls);
    if (urls) CFRelease(urls);
    urls = CFBundleCopyResourceURLsOfType(b, CFSTR("png"), CFSTR("sub"));
    every(c, "made:CopyResourceURLsOfType:sub", urls);
    if (urls) CFRelease(urls);
    urls = CFBundleCopyResourceURLsOfTypeForLocalization(b, CFSTR("png"), NULL, CFSTR("en"));
    every(c, "made:CopyResourceURLsOfTypeForLocalization", urls);
    if (urls) CFRelease(urls);
    owned(c, "made:CopyResourceURL:sub", CFBundleCopyResourceURL(b, CFSTR("b"), CFSTR("png"), CFSTR("sub")));
    if (b) CFRelease(b);
    NSBundle *n = [NSBundle bundleWithPath:made];
    every(c, "made:URLsForResources", (__bridge CFArrayRef)[n URLsForResourcesWithExtension:@"png" subdirectory:nil]);
    every(c, "made:URLsForResources:sub",
          (__bridge CFArrayRef)[n URLsForResourcesWithExtension:@"png" subdirectory:@"sub"]);
    [files removeItemAtPath:dir error:NULL];
}

DP_CASE(fw_bundle_urls, behaviour) {
    s_app = [[NSBundle mainBundle] bundlePath];
    ofBundle(c, "main", CFBundleGetMainBundle());
    CFURLRef at = CFURLCreateWithFileSystemPath(NULL, (__bridge CFStringRef)[[NSBundle mainBundle] bundlePath],
                                                kCFURLPOSIXPathStyle, true);
    owned(c, "main:CopyResourceURLInDirectory",
          CFBundleCopyResourceURLInDirectory(at, CFSTR("Default"), CFSTR("png"), NULL));
    CFArrayRef in = CFBundleCopyResourceURLsOfTypeInDirectory(at, CFSTR("png"), NULL);
    first(c, "main:CopyResourceURLsOfTypeInDirectory", in);
    if (in) CFRelease(in);
    CFRelease(at);

    NSBundle *b = [NSBundle mainBundle];
    url(c, "NSBundle:bundleURL", (__bridge CFURLRef)[b bundleURL]);
    url(c, "NSBundle:resourceURL", (__bridge CFURLRef)[b resourceURL]);
    url(c, "NSBundle:executableURL", (__bridge CFURLRef)[b executableURL]);
    url(c, "NSBundle:privateFrameworksURL", (__bridge CFURLRef)[b privateFrameworksURL]);
    url(c, "NSBundle:sharedFrameworksURL", (__bridge CFURLRef)[b sharedFrameworksURL]);
    url(c, "NSBundle:sharedSupportURL", (__bridge CFURLRef)[b sharedSupportURL]);
    url(c, "NSBundle:builtInPlugInsURL", (__bridge CFURLRef)[b builtInPlugInsURL]);
    url(c, "NSBundle:URLForAuxiliaryExecutable",
        (__bridge CFURLRef)[b URLForAuxiliaryExecutable:[[b executablePath] lastPathComponent]]);
    url(c, "NSBundle:URLForResource", (__bridge CFURLRef)[b URLForResource:@"Default" withExtension:@"png"]);
    url(c, "NSBundle:URLForResource:whole-name", (__bridge CFURLRef)[b URLForResource:@"Default.png" withExtension:nil]);
    url(c, "NSBundle:URLForResource:localization",
        (__bridge CFURLRef)[b URLForResource:@"Default" withExtension:@"png" subdirectory:nil localization:@"en"]);
    first(c, "NSBundle:URLsForResources",
          (__bridge CFArrayRef)[b URLsForResourcesWithExtension:@"png" subdirectory:nil]);
    url(c, "NSBundle:+URLForResource:inBundleWithURL",
        (__bridge CFURLRef)[NSBundle URLForResource:@"Default" withExtension:@"png" subdirectory:nil
                                    inBundleWithURL:[b bundleURL]]);
    first(c, "NSBundle:+URLsForResources:inBundleWithURL",
          (__bridge CFArrayRef)[NSBundle URLsForResourcesWithExtension:@"png" subdirectory:nil
                                                       inBundleWithURL:[b bundleURL]]);
    // And the paths, which have no base to be relative to.
#define PATH(n, p) DPReport(c, "fw.bundle-url.NSBundle:" n, YES, nil, DPJStr(said(p)))
    PATH("privateFrameworksPath", [b privateFrameworksPath]);
    PATH("sharedFrameworksPath", [b sharedFrameworksPath]);
    PATH("sharedSupportPath", [b sharedSupportPath]);
    PATH("builtInPlugInsPath", [b builtInPlugInsPath]);
    PATH("pathForAuxiliaryExecutable", [b pathForAuxiliaryExecutable:[[b executablePath] lastPathComponent]]);
#undef PATH
    withDirectories(c);
}

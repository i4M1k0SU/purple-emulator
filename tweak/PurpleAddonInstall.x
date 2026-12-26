// In installd: a 32-bit app is installed as it is, and the system is told of a
// bundle elsewhere.
//
// Whoever installs it -- the App Store, a Mac, a file manager -- hands installd
// the app as it was shipped, and installd checks it, moves it to a container and
// says to LaunchServices what is there. The app goes that way whole, and its
// container has what installd puts there and no more. What cannot be answered of a
// 32-bit app is answered of the bundle docs/standalone.md describes: whether the
// device can run it, who signed it, and, at the end, which bundle the app is. An
// app with a 64-bit slice is nothing of ours and is left alone, as is one whose
// bundle could not be made, which the system then refuses itself.
#import <Foundation/Foundation.h>
#import <rootless.h>
#include <limits.h>
#include <stdlib.h>

#import "standalone/standalone.h"

// What is said here is in the system's log under installd's name.
#define say(format, ...) NSLog(@"PurpleAddon: " format, ##__VA_ARGS__)

@interface MIBundle : NSObject
+ (instancetype)bundleForURL:(NSURL *)url error:(NSError **)error;
- (NSURL *)bundleURL;
- (void)setBundleParentDirectoryURL:(NSURL *)url;
@end

@interface MIExecutableBundle : MIBundle
@property(nonatomic, weak) id bundleContainer;
- (NSURL *)executableURL;
@end

@interface MIInstalledInfoGatherer : NSObject
@property(nonatomic, readonly) MIExecutableBundle *bundle;
@end

#ifndef PURPLE_HOST_APP
#define PURPLE_HOST_APP ROOT_PATH_NS(@"/Library/PurpleAddon/ios32.app")
#endif

// The bundles of the installed apps. Among what is the jailbreak's, and there
// where installd may write. By the link, for bundleAt: ROOT_PATH_NS is where it
// leads.
#ifndef PURPLE_BUNDLES
#define PURPLE_BUNDLES @"/var/jb/var/mobile/Library/PurpleAddon"
#endif
// ...and where the system has the apps.
#ifndef PURPLE_APPS
#define PURPLE_APPS @"/private/var/containers/Bundle/Application"
#endif

@interface MIUninstaller : NSObject
- (BOOL)performUninstallationByRevokingTemporaryReference:(id)reference error:(NSError **)error;
@end

// As the kernel has it, since /var/jb is a link: LaunchServices keeps where an app
// is. The package makes it, and where it is not there no app is given a bundle.
static NSString *installed(void) {
    char real[PATH_MAX];
    return realpath([PURPLE_BUNDLES fileSystemRepresentation], real) ? @(real) : nil;
}

// While an app is being installed: beside it, in the directory it was unpacked to,
// which installd takes away. Not by an app's name, or it would find two there.
static NSString *staged(NSString *app) {
    return [[app.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"PurpleAddon"]
        stringByAppendingPathComponent:app.lastPathComponent];
}

// The bundle made of this one, where this is a 32-bit app that has one. An app is
// asked what it is each time: a package could hold a directory of that name beside
// any app, and what is in it would speak for the app.
static NSString *madeOf(MIBundle *bundle) {
    NSString *app = bundle.bundleURL.path, *made = staged(app);
    if (![NSFileManager.defaultManager fileExistsAtPath:made]) {
        made = installed() ? StandaloneIn(installed(), app) : nil;
        // An update has the identifier of the one that is there, and not its place.
        if (!made || !StandaloneIsOf(made, app)) return nil;
    }
    return StandaloneIsThirtyTwoBitOnly(app) ? made : nil;
}

// The bundle there, as installd has one. It takes a path that begins with /private
// for one of /var or /tmp and looks without that, and what /var/jb is a link to is
// in /private/preboot, where that finds nothing. So it is given the way by the link,
// and told where the bundle really is once it has looked.
static MIExecutableBundle *bundleAt(NSString *made, NSError **error) {
    NSString *way = made, *real = [installed() stringByAppendingString:@"/"];
    if (real && [made hasPrefix:real])
        way = [PURPLE_BUNDLES stringByAppendingPathComponent:[made substringFromIndex:real.length]];
    MIExecutableBundle *bundle =
        [%c(MIExecutableBundle) bundleForURL:[NSURL fileURLWithPath:way isDirectory:YES] error:error];
    [bundle setBundleParentDirectoryURL:[NSURL fileURLWithPath:made.stringByDeletingLastPathComponent
                                                   isDirectory:YES]];
    return bundle;
}

static MIExecutableBundle *known(MIBundle *bundle) {
    NSString *made = madeOf(bundle);
    return made ? bundleAt(made, nil) : nil;
}

%hook MIInstaller

// Every package comes by here, whatever it was packed as: `directory` is the
// one its app is in. The bundle made here is for the checks that follow, and
// goes with the directory.
- (id)_bundleInDirectory:(NSURL *)directory withBundleID:(NSString *)identifier error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSURL *file in [fm contentsOfDirectoryAtURL:directory
                          includingPropertiesForKeys:nil
                                             options:0
                                               error:nil]) {
        NSString *app = file.path;
        if (![app.pathExtension isEqualToString:@"app"] || !StandaloneIsThirtyTwoBitOnly(app))
            continue;
        // Not the package's own, if it came with one.
        NSString *made = staged(app);
        [fm removeItemAtPath:made.stringByDeletingLastPathComponent error:nil];
        NSError *why = nil;
        if (StandaloneMake(app, PURPLE_HOST_APP, made, &why))
            say(@"a 32-bit app is being installed");
        else
            say(@"a 32-bit app is left to the system: %@", why.localizedDescription);
    }
    return %orig;
}

%end

%hook MIExecutableBundle

// What is asked of the file: whether it is for this device, and for which iOS
// it was built. Its FairPlay files are found by the executable's name and not by
// this, so those are the app's own.
- (NSURL *)executableURL {
    MIExecutableBundle *made = known(self);
    return made ? made.executableURL : %orig;
}

%end

%hook MICodeSigningVerifier

// Who the app is to the system comes of its signature, and it is the bundle's
// that the process will have. The app's own is of a kind iOS no longer takes.
+ (id)codeSigningVerifierForBundle:(MIBundle *)bundle {
    return %orig(known(bundle) ?: bundle);
}

%end

%hook MIBundle

// What a late 32-bit app has inside -- extensions, frameworks -- is 32-bit too.
// The system can start none of it, and would refuse the app for it; the
// frameworks are the emulator's to load. Extensions are of two kinds, and every
// list of them is made of these two.
- (NSArray *)pluginKitBundlesPerformingPlatformValidation:(unsigned char)platforms
                                                withError:(NSError **)error {
    return madeOf(self) ? @[] : %orig;
}

- (NSArray *)extensionKitBundlesPerformingPlatformValidation:(unsigned char)platforms
                                                   withError:(NSError **)error {
    return madeOf(self) ? @[] : %orig;
}

- (NSArray *)frameworkBundlesWithError:(NSError **)error {
    return madeOf(self) ? @[] : %orig;
}

- (NSArray *)xpcServiceBundlesWithError:(NSError **)error {
    return madeOf(self) ? @[] : %orig;
}

%end

%hook MIInstalledInfoGatherer

// What LaunchServices is told, of an app that has just been placed and of each
// one when its database is made again. The app is where it stays by now, and
// where that is goes into the bundle, so this is where the bundle of an installed
// app is made.
- (id)bundleRecordWithError:(NSError **)error {
    MIExecutableBundle *app = self.bundle;
    NSString *path = app.bundleURL.path;
    // One of its extensions, or an app the system came with, has no container.
    if ([app isMemberOfClass:%c(MIExecutableBundle)] && app.bundleContainer &&
        StandaloneIsThirtyTwoBitOnly(path)) {
        NSString *bundles = installed(), *out = bundles ? StandaloneIn(bundles, path) : nil;
        NSError *why = nil;
        // The one it has does, where another cannot be made.
        const BOOL there = out && (StandaloneMake(path, PURPLE_HOST_APP, out, &why) || StandaloneIsOf(out, path));
        MIExecutableBundle *made = there ? bundleAt(out, &why) : nil;
        if (made) {
            if (why) say(@"a 32-bit app keeps the bundle it has: %@", why.localizedDescription);
            made.bundleContainer = app.bundleContainer;
            [self setValue:made forKey:@"bundle"];
        } else {
            // One the system is not told of is not to stay: an app is given another as
            // installd starts by there being none.
            if (there)
                [NSFileManager.defaultManager removeItemAtPath:out.stringByDeletingLastPathComponent error:nil];
            say(@"a 32-bit app has no bundle to start: %@",
                why.localizedDescription ?: @"there is no place for one");
        }
    }
    return %orig;
}

%end

%hook MIUninstaller

// The app goes with its container, and its bundle is not there.
- (BOOL)performUninstallationByRevokingTemporaryReference:(id)reference error:(NSError **)error {
    const BOOL done = %orig;
    if (installed()) StandaloneSweep(installed());
    return done;
}

%end

@interface MIAppIdentity : NSObject
- (instancetype)initWithBundleID:(NSString *)identifier;
@end

@interface MILaunchServicesOperationManager : NSObject
+ (id)registerUsingDiscoveredInfoForAppIdentity:(MIAppIdentity *)identity
                                       inDomain:(NSUInteger)domain
                                          error:(NSError **)error;
@end

// While one is held, the system does not end installd for having nothing to do.
extern id os_transaction_create(const char *what) NS_RETURNS_RETAINED;

// The apps and their bundles are in two places, and one can be without the other:
// a jailbreak that is taken away has the bundles with it. An app without one is
// given it as LaunchServices is told of the app again, which installd alone can
// have done.
static void seeToTheApps(void) {
    NS_VALID_UNTIL_END_OF_SCOPE id busy = os_transaction_create("PurpleAddon");
    if (!installed()) return;
    StandaloneSweep(installed());
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *apps = PURPLE_APPS;
    for (NSString *container in [fm contentsOfDirectoryAtPath:apps error:nil]) {
        NSString *directory = [apps stringByAppendingPathComponent:container];
        for (NSString *name in [fm contentsOfDirectoryAtPath:directory error:nil]) {
            if (![name.pathExtension isEqualToString:@"app"]) continue;
            NSString *app = [directory stringByAppendingPathComponent:name];
            if (!StandaloneIsThirtyTwoBitOnly(app)) continue;
            NSString *made = StandaloneIn(installed(), app);
            if (!made || StandaloneIsOf(made, app)) continue;
            NSError *why = nil;
            // 2: the apps every user of the device has, which is where all are.
            if ([%c(MILaunchServicesOperationManager)
                    registerUsingDiscoveredInfoForAppIdentity:
                        [[%c(MIAppIdentity) alloc]
                            initWithBundleID:made.stringByDeletingLastPathComponent.lastPathComponent]
                                                     inDomain:2
                                                        error:&why])
                say(@"a 32-bit app has its bundle again");
            else
                say(@"the system was not told of a 32-bit app: %@", why.localizedDescription);
        }
    }
}

%ctor {
    %init;
    // Once installd is up, which it is not yet.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ seeToTheApps(); });
}

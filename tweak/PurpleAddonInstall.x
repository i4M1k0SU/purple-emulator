// In installd: a 32-bit app is installed as it is, and the system is told of the
// bundle beside it.
//
// Whoever installs it -- the App Store, a Mac, a file manager -- hands installd
// the app as it was shipped, and installd checks it, moves it to a container and
// says to LaunchServices what is there. The app goes that way whole. What cannot
// be answered of a 32-bit app is answered of the bundle docs/standalone.md
// describes, which is made beside it: whether the device can run it, who signed
// it, and, at the end, which bundle the app is. An app with a 64-bit slice is
// nothing of ours and is left alone, as is one whose bundle could not be made,
// which the system then refuses itself.
#import <Foundation/Foundation.h>
#import <rootless.h>

#import "standalone/standalone.h"

// What is said here is in the system's log under installd's name.
#define say(format, ...) NSLog(@"PurpleAddon: " format, ##__VA_ARGS__)

@interface MIBundle : NSObject
+ (instancetype)bundleForURL:(NSURL *)url error:(NSError **)error;
- (NSURL *)bundleURL;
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

// The bundle beside this one, where this is a 32-bit app that has one. An app
// is asked what it is each time: a package could hold a directory of that name
// beside any app, and what is in it would speak for the app.
static NSString *beside(MIBundle *bundle) {
    NSString *app = bundle.bundleURL.path, *made = StandaloneBeside(app);
    return [NSFileManager.defaultManager fileExistsAtPath:made] && StandaloneIsThirtyTwoBitOnly(app)
               ? made
               : nil;
}

static MIExecutableBundle *known(MIBundle *bundle) {
    NSString *made = beside(bundle);
    return made ? [%c(MIExecutableBundle) bundleForURL:[NSURL fileURLWithPath:made isDirectory:YES]
                                                 error:nil]
                : nil;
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
        [fm removeItemAtPath:StandaloneBeside(app).stringByDeletingLastPathComponent error:nil];
        NSError *why = nil;
        if (StandaloneMake(app, PURPLE_HOST_APP, &why))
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
    return beside(self) ? @[] : %orig;
}

- (NSArray *)extensionKitBundlesPerformingPlatformValidation:(unsigned char)platforms
                                                   withError:(NSError **)error {
    return beside(self) ? @[] : %orig;
}

- (NSArray *)frameworkBundlesWithError:(NSError **)error {
    return beside(self) ? @[] : %orig;
}

- (NSArray *)xpcServiceBundlesWithError:(NSError **)error {
    return beside(self) ? @[] : %orig;
}

%end

%hook MIInstalledInfoGatherer

// What LaunchServices is told, of an app that has just been placed and of each
// one when its database is made again. The app is where it stays by now, and
// where that is goes into the bundle's signature, so this is where the bundle
// of an installed app is made.
- (id)bundleRecordWithError:(NSError **)error {
    MIExecutableBundle *app = self.bundle;
    NSString *path = app.bundleURL.path;
    // One of its extensions, or an app the system came with, has no container.
    if ([app isMemberOfClass:%c(MIExecutableBundle)] && app.bundleContainer &&
        StandaloneIsThirtyTwoBitOnly(path)) {
        NSError *why = nil;
        MIExecutableBundle *made =
            StandaloneMake(path, PURPLE_HOST_APP, &why) ? known(app) : nil;
        if (made) {
            made.bundleContainer = app.bundleContainer;
            [self setValue:made forKey:@"bundle"];
        } else {
            say(@"a 32-bit app has no bundle to start: %@", why.localizedDescription);
        }
    }
    return %orig;
}

%end

// MIGRATION: the apps an earlier package installed: the bundle was in the app's
// place, and the app inside it. Each is laid out as this package has it, and
// LaunchServices told, as it is of any app whose place has changed: installd
// alone can, so it is done here, once, as this package is first loaded into it.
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

static void unwrapTheApps(void) {
    NS_VALID_UNTIL_END_OF_SCOPE id busy = os_transaction_create("PurpleAddon");
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *apps = @"/private/var/containers/Bundle/Application";
    for (NSString *container in [fm contentsOfDirectoryAtPath:apps error:nil]) {
        NSString *directory = [apps stringByAppendingPathComponent:container];
        for (NSString *name in [fm contentsOfDirectoryAtPath:directory error:nil]) {
            if (![name.pathExtension isEqualToString:@"app"]) continue;
            NSString *app = [directory stringByAppendingPathComponent:name];
            NSError *why = nil;
            if ([fm fileExistsAtPath:[app stringByAppendingPathComponent:@"Guest"]] &&
                !StandaloneUnwrap(app, &why))
                say(@"an app of an earlier package stays as it is: %@", why.localizedDescription);
            // By what is there, and not by what was just done: an installd that
            // was ended between the two is to tell the next time.
            if (!StandaloneIsThirtyTwoBitOnly(app) || [fm fileExistsAtPath:StandaloneBeside(app)])
                continue;
            NSString *identifier = [NSDictionary
                dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:@"Info.plist"]]
                [@"CFBundleIdentifier"];
            // 2: the apps every user of the device has, which is where all are.
            if ([%c(MILaunchServicesOperationManager)
                    registerUsingDiscoveredInfoForAppIdentity:[[%c(MIAppIdentity) alloc]
                                                                  initWithBundleID:identifier]
                                                     inDomain:2
                                                        error:&why])
                say(@"an app of an earlier package is where the system puts one");
            else
                say(@"the system was not told where an app is: %@", why.localizedDescription);
        }
    }
}

%ctor {
    %init;
    // Once installd is up, which it is not yet.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ unwrapTheApps(); });
}

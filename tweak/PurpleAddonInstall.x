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
//
// Here is where installd is asked and what it asks in turn, by its own classes.
// What is decided and done is in standalone/InstalledApps.swift.
#import <Foundation/Foundation.h>

#import "PurpleAddonInstall-Swift.h"
#import "standalone/rootpath.h"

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

@interface MIUninstaller : NSObject
- (BOOL)performUninstallationByRevokingTemporaryReference:(id)reference error:(NSError **)error;
@end

#ifndef PURPLE_HOST_APP
#define PURPLE_HOST_APP ROOT_PATH_NS(@"/Library/PurpleAddon/ios32.app")
#endif

// The bundles of the installed apps. A rootless jailbreak has a link to its files, and
// ROOT_PATH_NS may answer where that leads: bundleAt needs the way by the link, which is
// what Theos puts before the path of a file in such a package. It puts nothing before one
// of the other schemes, and there the macro's is a way that does.
#ifndef PURPLE_BUNDLES
#define PURPLE_BUNDLES_IN_THE_ROOT "/var/mobile/Library/PurpleAddon"
#define PURPLE_BUNDLES                                                                  \
    (sizeof(THEOS_PACKAGE_INSTALL_PREFIX) > 1                                           \
         ? @THEOS_PACKAGE_INSTALL_PREFIX PURPLE_BUNDLES_IN_THE_ROOT                     \
         : ROOT_PATH_NS(@PURPLE_BUNDLES_IN_THE_ROOT))
#endif
// ...and where the system has the apps.
#ifndef PURPLE_APPS
#define PURPLE_APPS @"/private/var/containers/Bundle/Application"
#endif

static PurpleInstalledApps *apps(void) {
    static PurpleInstalledApps *made;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        made = [[PurpleInstalledApps alloc] initWithHost:PURPLE_HOST_APP bundles:PURPLE_BUNDLES apps:PURPLE_APPS];
    });
    return made;
}

// The bundle there, as installd has one: found by the way it can go, and told where
// the bundle really is (see -[PurpleInstalledApps wayTo:]).
static MIExecutableBundle *bundleAt(NSString *made, NSError **error) {
    MIExecutableBundle *bundle =
        [%c(MIExecutableBundle) bundleForURL:[NSURL fileURLWithPath:[apps() wayTo:made] isDirectory:YES] error:error];
    [bundle setBundleParentDirectoryURL:[NSURL fileURLWithPath:made.stringByDeletingLastPathComponent
                                                   isDirectory:YES]];
    return bundle;
}

static NSString *madeOf(MIBundle *bundle) {
    NSString *app = bundle.bundleURL.path;
    return app ? [apps() bundleOf:app] : nil;
}

static MIExecutableBundle *known(MIBundle *bundle) {
    NSString *made = madeOf(bundle);
    return made ? bundleAt(made, nil) : nil;
}

%hook MIInstaller

// Every package comes by here, whatever it was packed as: `directory` is the
// one its app is in.
- (id)_bundleInDirectory:(NSURL *)directory withBundleID:(NSString *)identifier error:(NSError **)error {
    if (directory.path) [apps() unpackedTo:directory.path];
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
// one when its database is made again.
- (id)bundleRecordWithError:(NSError **)error {
    MIExecutableBundle *app = self.bundle;
    // One of its extensions, or an app the system came with, has no container.
    if ([app isMemberOfClass:%c(MIExecutableBundle)] && app.bundleContainer && app.bundleURL.path) {
        [apps() tellOf:app.bundleURL.path take:^BOOL(NSString *made, NSError **why) {
            MIExecutableBundle *bundle = bundleAt(made, why);
            if (!bundle) return NO;
            bundle.bundleContainer = app.bundleContainer;
            [self setValue:bundle forKey:@"bundle"];
            return YES;
        }];
    }
    return %orig;
}

%end

%hook MIUninstaller

// The app goes with its container, and its bundle is not there.
- (BOOL)performUninstallationByRevokingTemporaryReference:(id)reference error:(NSError **)error {
    const BOOL done = %orig;
    [apps() sweep];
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

static void seeToTheApps(void) {
    NS_VALID_UNTIL_END_OF_SCOPE id busy = os_transaction_create("PurpleAddon");
    [apps() seeToTheAppsBy:^BOOL(NSString *identifier, NSError **why) {
        // 2: the apps every user of the device has, which is where all are.
        return [%c(MILaunchServicesOperationManager)
                   registerUsingDiscoveredInfoForAppIdentity:[[%c(MIAppIdentity) alloc] initWithBundleID:identifier]
                                                    inDomain:2
                                                       error:why] != nil;
    }];
}

%ctor {
    %init;
    // Once installd is up, which it is not yet.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ seeToTheApps(); });
}

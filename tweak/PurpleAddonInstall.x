// In installd: a 32-bit app is installed as a standalone app.
//
// Whoever installs it -- the App Store, a Mac, a file manager -- hands installd
// the app as it was shipped. Unpacked and not looked at yet, it is made into the
// bundle docs/standalone.md describes, and what installd then checks, places and
// registers is that one: a 64-bit app of the same identifier, name and version.
// An app with a 64-bit slice is nothing of ours and is left alone, as is one
// that could not be made into anything, which the system then refuses itself.
#import <Foundation/Foundation.h>
#import <rootless.h>

#import "standalone/standalone.h"

// What is said here is in the system's log under installd's name.
#define say(format, ...) NSLog(@"PurpleAddon: " format, ##__VA_ARGS__)

@interface MIBundle : NSObject
+ (instancetype)bundleForURL:(NSURL *)url error:(NSError **)error;
- (NSURL *)bundleURL;
@end

// Of a bundle with an executable, the files the App Store's encryption goes by:
// SC_Info/<executable>.sinf, which is made for the account and comes beside the
// app, and what goes with it.
@interface MIExecutableBundle : MIBundle
- (BOOL)updateSinfWithData:(NSData *)data error:(NSError **)error;
- (BOOL)replicateRootSinfWithError:(NSError **)error;
- (BOOL)bestEffortRollbackSinfData:(NSData *)data;
- (BOOL)validateSinfWithError:(NSError **)error;
- (id)fairPlaySinfInfoWithError:(NSError **)error;
- (NSURL *)rootSinfURL;
- (NSURL *)rootSuppURL;
- (NSURL *)rootSupfURL;
- (void)removeSinf;
@end

static NSString *host(void) {
    return ROOT_PATH_NS(@"/Library/PurpleAddon/ios32.app");
}

%hook MIInstaller

// Every package comes by here, whatever it was packed as: `directory` is the
// one its app is in.
- (id)_bundleInDirectory:(NSURL *)directory withBundleID:(NSString *)identifier error:(NSError **)error {
    NSArray<NSURL *> *files =
        [NSFileManager.defaultManager contentsOfDirectoryAtURL:directory
                                    includingPropertiesForKeys:nil
                                                       options:0
                                                         error:nil];
    for (NSURL *file in files) {
        NSString *app = file.path;
        if (![app.pathExtension isEqualToString:@"app"] || !StandaloneIsThirtyTwoBitOnly(app))
            continue;
        NSError *why = nil;
        if (StandaloneWrap(app, host(), &why))
            say(@"a 32-bit app is being installed as one of its own");
        else
            say(@"a 32-bit app is left as it is: %@", why.localizedDescription);
    }
    return %orig;
}

%end

// The encryption is the carried app's, and so are its files. The bundle around
// it is encrypted for nobody. These are the methods the class's others ask, so
// whether a bundle needs such a file, and a new one coming with a renewed
// purchase, are answered by the carried app too.
static MIExecutableBundle *carried(MIExecutableBundle *bundle) {
    NSString *guest = StandaloneGuest(bundle.bundleURL.path);
    return guest ? [%c(MIExecutableBundle) bundleForURL:[NSURL fileURLWithPath:guest] error:nil] : nil;
}

%hook MIExecutableBundle

- (BOOL)updateSinfWithData:(NSData *)data error:(NSError **)error {
    MIExecutableBundle *guest = carried(self);
    return guest ? [guest updateSinfWithData:data error:error] : %orig;
}

- (BOOL)replicateRootSinfWithError:(NSError **)error {
    MIExecutableBundle *guest = carried(self);
    return guest ? [guest replicateRootSinfWithError:error] : %orig;
}

- (BOOL)bestEffortRollbackSinfData:(NSData *)data {
    MIExecutableBundle *guest = carried(self);
    return guest ? [guest bestEffortRollbackSinfData:data] : %orig;
}

- (BOOL)validateSinfWithError:(NSError **)error {
    MIExecutableBundle *guest = carried(self);
    return guest ? [guest validateSinfWithError:error] : %orig;
}

- (id)fairPlaySinfInfoWithError:(NSError **)error {
    MIExecutableBundle *guest = carried(self);
    return guest ? [guest fairPlaySinfInfoWithError:error] : %orig;
}

- (NSURL *)rootSinfURL {
    MIExecutableBundle *guest = carried(self);
    return guest ? guest.rootSinfURL : %orig;
}

- (NSURL *)rootSuppURL {
    MIExecutableBundle *guest = carried(self);
    return guest ? guest.rootSuppURL : %orig;
}

- (NSURL *)rootSupfURL {
    MIExecutableBundle *guest = carried(self);
    return guest ? guest.rootSupfURL : %orig;
}

- (void)removeSinf {
    MIExecutableBundle *guest = carried(self);
    if (guest)
        [guest removeSinf];
    else
        %orig;
}

%end

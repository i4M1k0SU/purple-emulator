// Makes a 32-bit app one the system starts, with nothing changed in it, put into
// it or put beside it: a bundle in a directory of the add-on's, which is that app
// to the system and is run by the Purple Emulator the device has. See
// docs/standalone.md.
//
//   <UUID>/X.app/         the app as it was shipped, where the system put it
//   <identifier>/X.app/   what the system reads of the app, and starts:
//     ios32               a small program that loads the host (start.m)
//     Info.plist          the host's, with the app's identity put over it, and
//                         where the app is
//     Icon*.png ...       the app's icons
//     xx.lproj/InfoPlist.strings   the app's name in each language
//     Settings.bundle     the app's page in the Settings app, where it has one
//
// Nothing in the app is changed because two readers look at it that closely:
// the app itself, which is told this directory is its bundle, and iOS, whose
// decryption goes by where in the file a page is and by the SC_Info beside it.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, StandaloneError) {
    StandaloneErrorNotAnApp = 1,      // no readable Info.plist or no identifier
    StandaloneErrorNotThirtyTwoBit = 3,
    StandaloneErrorFiles = 4,
    StandaloneErrorSignature = 5,
};

// Whether the app at `app` is one this is for: its executable has a 32-bit
// ARM slice and no 64-bit one.
BOOL StandaloneIsThirtyTwoBitOnly(NSString *app);

// The Info.plist of the bundle made of `app`'s and `host`'s.
NSDictionary *StandaloneInfo(NSDictionary *app, NSDictionary *host);

// Where in `directory`, which has the bundles of the apps that are installed, the
// one of the app at `app` is, or would be. Nil when its identifier is not one a
// directory can be named for.
NSString *_Nullable StandaloneIn(NSString *directory, NSString *app);

// The app such a bundle is of, by the path the kernel has for it, whether or not
// it is there. Nil when `bundle` is not one.
NSString *_Nullable StandaloneGuest(NSString *bundle);

// Whether `bundle` is the one of the app at `app`, and not of another copy of it.
BOOL StandaloneIsOf(NSString *bundle, NSString *app);

// Makes at `bundle` the bundle of the app at `app` and the host at `host`, signed
// ad hoc for the app's identifier (sign.h) and for where the app is, or brings the
// one that is there up to them: what is as it should be is not written. The
// directory `bundle` is in has nothing else. The app is read and no more. On a
// failure there is no bundle where there was none.
BOOL StandaloneMake(NSString *app, NSString *host, NSString *bundle,
                    NSError *_Nullable *_Nullable error);

// Takes away the bundles in `directory` whose app is there no more, and answers
// how many.
NSUInteger StandaloneSweep(NSString *directory);

// MIGRATION: a bundle of an earlier package was in the app's place and had the
// app inside, in Guest. Puts the app back where the system had put it; the
// bundle goes. NO, and nothing changed, when `bundle` is no such one.
BOOL StandaloneUnwrap(NSString *bundle, NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END

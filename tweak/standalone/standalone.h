// Makes a standalone app of a 32-bit one: a bundle the system starts as that
// app, which carries it as it was shipped and is run by the Purple Emulator the
// device has. See docs/standalone.md.
//
//   Out.app/            what the system reads of the app, and starts:
//     ios32             a small program that loads the host (start.m)
//     Info.plist        the host's, with the app's identity put over it
//     Icon*.png ...     the app's icons
//     xx.lproj/InfoPlist.strings   the app's name in each language
//     Settings.bundle   the app's page in the Settings app, where it has one
//     Guest/X.app/      the app, nothing in it changed
//
// Nothing in the app is changed because two readers look at it that closely:
// the app itself, which is told this directory is its bundle, and iOS, whose
// decryption goes by where in the file a page is and by the SC_Info beside it.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, StandaloneError) {
    StandaloneErrorNotAnApp = 1,      // no readable Info.plist or no identifier
    StandaloneErrorAlready = 2,       // it carries an app already
    StandaloneErrorNotThirtyTwoBit = 3,
    StandaloneErrorFiles = 4,
    StandaloneErrorSignature = 5,
};

// Whether the app at `app` is one this is for: its executable has a 32-bit
// ARM slice and no 64-bit one.
BOOL StandaloneIsThirtyTwoBitOnly(NSString *app);

// The Info.plist of the bundle made of `app`'s and `host`'s.
NSDictionary *StandaloneInfo(NSDictionary *app, NSDictionary *host);

// Makes `out` for the app at `app` and the host at `host`, signed ad hoc for the
// app's identifier (sign.h). The app is moved into it when `move` is set, which
// is a rename and costs no room, and copied otherwise. `out` must not exist; on
// a failure it is taken away again, and the app is where it was.
BOOL StandaloneMake(NSString *app, NSString *host, NSString *out, BOOL move,
                    NSError *_Nullable *_Nullable error);

// Makes one of the app at `app` where it is. On a failure it is the app it was.
BOOL StandaloneWrap(NSString *app, NSString *host, NSError *_Nullable *_Nullable error);

// Brings what a standalone app has of the host's -- its Info.plist, its words
// and its program -- up to the host at `host`, where it is. What it carries, and
// what it keeps, is not touched. One an earlier package made with the whole
// host in it is one with the small program after it.
BOOL StandaloneRefresh(NSString *bundle, NSString *host, NSError *_Nullable *_Nullable error);

// The app `bundle` carries, or nil when it is not a standalone app.
NSString *_Nullable StandaloneGuest(NSString *bundle);

NS_ASSUME_NONNULL_END

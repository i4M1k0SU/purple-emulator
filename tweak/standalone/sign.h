// Signs an executable ad hoc, as `codesign -s -` does, where there is no
// codesign: on the device, as an app is installed. A standalone app has to be
// signed for itself (docs/standalone.md), since the system takes who a process
// is from the entitlements in its signature.
//
// Ad hoc is what it says: no certificate stands behind it, and iOS runs such
// an executable only where a jailbreak has it do so.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// What a standalone app of this identifier is entitled to, whose app is in
// `directory`, a path with no link in it, and which was shipped with `shipped`.
NSDictionary *StandaloneEntitlements(NSString *identifier, NSString *directory,
                                     NSDictionary *shipped);

// What an app has by the signature it was shipped with that is filed under its
// maker's team, for the bundle's signature to have too: its keychain groups, in
// the order the system goes by, since what names none goes to the first; the
// groups of apps whose files it shares; and its key-value store in iCloud. Empty
// for an executable that is not signed for a team.
NSDictionary *StandaloneShipped(NSString *executable);

// A dictionary of entitlements as DER, which iOS 15 and later read beside the
// property list and refuse a signature without. Nil when a value of it is of a
// kind entitlements do not have.
NSData *_Nullable StandaloneEntitlementsDER(NSDictionary *entitlements);

// Puts a signature on the thin arm64 Mach-O at `path`, in place of the one it
// has. The file is replaced by a new one: the kernel keeps what it knows of a
// signature with the file it read it from.
BOOL StandaloneSign(NSString *path, NSString *identifier, NSDictionary *entitlements,
                    NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END

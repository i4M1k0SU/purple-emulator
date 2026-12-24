// The App Store app's script, for a device that can run a 32-bit app.
//
// The store's servers say of an app that has no 64-bit code that it is
// "is32bitOnly", or that it "requires32bit". The script asks for the two by
// those names, in one place each, and an app that has either is left out of
// lists and has its button disabled, with a line that its developer has to
// update it. Asked for by a name nobody sends, neither is ever true. All else
// the script decides stays as it is.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// `script` so changed, or nil when it does not ask for either.
NSString *_Nullable StoreScript(NSString *script);

NS_ASSUME_NONNULL_END

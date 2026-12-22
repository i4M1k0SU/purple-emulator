// A real touch, made inside the process, for the crawler.
//
// The crawler (GuestCrawler.swift) presses what a person would press, and the
// press has to arrive the way a person's does: through -[UIApplication
// sendEvent:], hit testing, the gesture recognisers and the responder chain,
// and only then into the guest's -touchesBegan:withEvent: or its button's
// action. Sending the action directly would skip every one of those, and they
// are where a good half of this emulator's input bugs have lived -- a
// recogniser one level up that takes the touch, a guest view that is not in a
// window, a control that is drawn and deaf.
//
// Nothing public makes such a touch, so this does what KIF has done for years:
// a UITouch and a UIEvent filled in through private setters, carrying an
// IOHIDEvent built with IOKit's digitizer functions. It is a test harness
// facility and nothing else -- only GuestCrawler calls it, and only when
// IOS32_CRAWL is set. Every private piece is asked for before it is used, and
// what is missing is named rather than guessed at, so a system that has moved
// one of them says so in the crawl's first line instead of crashing.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface Ios32CrawlTouch : NSObject

/// What this system lacks for a real touch; empty when one can be made.
+ (NSArray<NSString*>*)missingPieces;

/// A finger down at `point`, in `window`'s own coordinates, and up again after
/// `hold` seconds. Main thread only. NO without doing anything when a piece is
/// missing; otherwise `done` runs once the touch has ended.
+ (BOOL)tapAt:(CGPoint)point
     inWindow:(UIWindow*)window
         hold:(NSTimeInterval)hold
         done:(void (^_Nullable)(void))done NS_SWIFT_NAME(tap(at:in:hold:done:));

@end

NS_ASSUME_NONNULL_END

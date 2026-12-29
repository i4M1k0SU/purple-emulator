// Whether a controller the app made without naming a nib finds one by its class's name,
// and what its view is without (device). An app of iPhone OS 2 can carry such a nib and
// make its view in code all the same.
//   fw.nibnamed.<class>.<made>
// <class>: `named`, one whose nib has the class's own name; `stem`, FWStemViewController,
// whose nib is FWStemView; `none`, one with no nib. <made>: `init`, by -init; `nil`, by
// -initWithNibName:bundle: with nil for both; `asked`, by -init, -nibName read before the
// view. `red` says that the view is the nib's.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface FWNamedController : UIViewController
@end
@implementation FWNamedController
@end
@interface FWStemViewController : UIViewController
@end
@implementation FWStemViewController
@end
@interface FWNoNibController : UIViewController
@end
@implementation FWNoNibController
@end

DP_CASE(fw_nib_named, device) {
    NSArray *classes = @[ [FWNamedController class], [FWStemViewController class], [FWNoNibController class] ];
    NSArray *names = @[ @"named", @"stem", @"none" ];
    for (NSUInteger i = 0; i < classes.count; i++)
        for (NSString *made in @[ @"init", @"nil", @"asked" ]) {
            NSString *line = [NSString stringWithFormat:@"fw.nibnamed.%@.%@", names[i], made];
            FWTry(c, line.UTF8String, ^{
                UIViewController *vc = [made isEqual:@"nil"] ? [[classes[i] alloc] initWithNibName:nil bundle:nil]
                                                             : [[classes[i] alloc] init];
                NSString *before = [made isEqual:@"asked"] ? (vc.nibName ?: @"nil") : @"not read";
                UIView *view = vc.view;
                const CGRect f = view.frame;
                CGFloat r = 0, g = 0, b = 0, a = 0;
                const BOOL red = [view.backgroundColor getRed:&r green:&g blue:&b alpha:&a] && r > 0.9 && g < 0.1;
                DPReport(c, line.UTF8String, NO, nil,
                         DPJObject(@"red", DPJBool(red), @"ground", FWJMasked(view.backgroundColor.description ?: @"nil"),
                                   @"frame", DPJStr([NSString stringWithFormat:@"%g,%g %gx%g", f.origin.x, f.origin.y,
                                                                               f.size.width, f.size.height]),
                                   @"mask", DPJInt(view.autoresizingMask), @"before", DPJStr(before),
                                   @"after", DPJStr(vc.nibName ?: @"nil"), nil));
            });
        }
}

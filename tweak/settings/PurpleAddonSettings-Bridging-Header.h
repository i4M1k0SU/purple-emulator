// What the page is a kind of, in the Settings app's framework.
//
// Not the header Theos has of it: that one declares an initialiser the class has
// not had for a long time, -initForContentSize:. A Swift class overrides each
// initialiser it inherits, so the page answered that it had it, the Settings app
// asks for that one first, and the page stopped the app as it called super's.
#import <UIKit/UIKit.h>

@interface PSViewController : UIViewController
@end

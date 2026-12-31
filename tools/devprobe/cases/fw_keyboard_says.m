// What a keyboard notification says of the keyboard's place (device).
//   fw.keyboardsays.<name>.<key> -- <name> is willShow, didShow, willHide or
// didHide, <key> one of its userInfo without "UIKeyboard" and "UserInfoKey".
//   fw.keyboardsays.<name>.inview -- the frame at its end as the page's own view has
// it by -convertRect:fromView:nil, which is how an app finds what is covered.
//   fw.keyboardsays.window -- the window's bounds, the page's frame and bounds, and
// the status bar's orientation.
// The page is upright, or, made as the app finishes launching, one that takes both
// landscapes alone (fw_keyboard_on_its_side).

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface FWKeyboardPage : UIViewController {
@public
    BOOL wide;
}
@end
@implementation FWKeyboardPage
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)to {
    return UIInterfaceOrientationIsLandscape(to) == wide;
}
- (NSUInteger)supportedInterfaceOrientations {
    return wide ? UIInterfaceOrientationMaskLandscape : UIInterfaceOrientationMaskPortrait;
}
@end

static UIWindow *saysWindow;
static FWKeyboardPage *saysPage;

static NSString *saidRect(CGRect r) {
    return [NSString stringWithFormat:@"%g %g %g %g", (double)r.origin.x, (double)r.origin.y, (double)r.size.width, (double)r.size.height];
}

static void makeTheKeyboardsPage(BOOL wide) {
    saysWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    saysPage = [FWKeyboardPage new];
    saysPage->wide = wide;
    saysWindow.rootViewController = saysPage;
    [saysWindow makeKeyAndVisible];
}

static void saysOfTheKeyboard(DPCase *c) {
    FWKeyboardPage *const page = saysPage;
    UITextField *const field = [[UITextField alloc] initWithFrame:CGRectMake(20, 40, 200, 24)];
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    [page.view addSubview:field];
    NSNotificationCenter *const centre = [NSNotificationCenter defaultCenter];
    NSArray *const names = @[ UIKeyboardWillShowNotification, UIKeyboardDidShowNotification,
                              UIKeyboardWillHideNotification, UIKeyboardDidHideNotification ];
    NSArray *const shorts = @[ @"willShow", @"didShow", @"willHide", @"didHide" ];
    static id heard[4];
    for (NSUInteger i = 0; i < names.count; ++i) {
        __block BOOL said = NO;
        heard[i] = [centre addObserverForName:names[i] object:nil queue:nil usingBlock:^(NSNotification *note) {
            if (said) return;
            said = YES;
            for (NSString *key in [note.userInfo.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                id const value = note.userInfo[key];
                NSString *what = [value description];
                if ([value isKindOfClass:[NSValue class]] && ![value isKindOfClass:[NSNumber class]]) {
                    if (strstr([value objCType], "Rect")) {
                        what = saidRect([value CGRectValue]);
                    } else {
                        const CGPoint p = [value CGPointValue];
                        what = [NSString stringWithFormat:@"%g %g", (double)p.x, (double)p.y];
                    }
                }
                NSString *const kept = [[key stringByReplacingOccurrencesOfString:@"UIKeyboard" withString:@""]
                    stringByReplacingOccurrencesOfString:@"UserInfoKey" withString:@""];
                DPReport(c, [NSString stringWithFormat:@"fw.keyboardsays.%@.%@", shorts[i], kept].UTF8String, YES, nil, DPJStr(what));
            }
            const CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
            DPReport(c, [NSString stringWithFormat:@"fw.keyboardsays.%@.inview", shorts[i]].UTF8String, YES, nil,
                     DPJStr(saidRect([page.view convertRect:end fromView:nil])));
        }];
    }
    DPAfter(c, 1.5, ^{
        DPReport(c, "fw.keyboardsays.window", YES, nil,
                 DPJStr([NSString stringWithFormat:@"%@ | %@ | %@ | %d", saidRect(saysWindow.bounds), saidRect(page.view.frame),
                                                   saidRect(page.view.bounds), (int)[UIApplication sharedApplication].statusBarOrientation]));
        [saysWindow makeKeyWindow];
        [field becomeFirstResponder];
    });
    DPAfter(c, 3, ^{ [field resignFirstResponder]; });
    DPAfter(c, 4.5, ^{});
}

DP_CASE(fw_keyboard_says, device) {
    makeTheKeyboardsPage(NO);
    saysOfTheKeyboard(c);
}
DP_LAUNCH_CASE(fw_keyboard_on_its_side_made, device) { makeTheKeyboardsPage(YES); }
DP_CASE(fw_keyboard_on_its_side, device) { saysOfTheKeyboard(c); }

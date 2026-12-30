// A presenting controller whose view its app puts back into the window under the
// page it has just presented (device). A social library of 2009 kept the ground of
// its pages in the view of the controller it presents them from: UIKit takes that
// view away as the page is up, so the library adds it to the window again on the
// next line and brings [page.view superview] to the front.
//   fw.putback.<how>.at-once  the views above the page's as the presentation
//                             returns, from the nearest
//   fw.putback.<how>.after    a second later: the same, and the window's children,
//                             the lowest first
// <how>: `still` without an animation, `moving` with one.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *putBackWindow;
static UIViewController *putBackGround, *putBackPage;

static NSString *putBackAbove(void) {
    NSMutableArray *names = [NSMutableArray new];
    for (UIView *v = putBackPage.view.superview; v; v = v.superview)
        [names addObject:v == putBackWindow ? @"window" : NSStringFromClass([v class])];
    return names.count ? [names componentsJoinedByString:@" "] : @"nothing";
}

static NSString *putBackChildren(void) {
    NSMutableArray *names = [NSMutableArray new];
    for (UIView *v in putBackWindow.subviews)
        [names addObject:[putBackPage.view isDescendantOfView:v] ? @"page"
                         : v == putBackGround.view               ? @"ground"
                                                                 : NSStringFromClass([v class])];
    return [names componentsJoinedByString:@" "];
}

static void putBackUp(DPCase *c, NSString *how) {
    putBackWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    putBackGround = [UIViewController new];
    putBackPage = [UIViewController new];
    putBackGround.view.backgroundColor = [UIColor whiteColor];
    putBackPage.view.backgroundColor = [UIColor clearColor];
    [putBackWindow addSubview:putBackGround.view];
    [putBackWindow makeKeyAndVisible];
    [putBackGround presentModalViewController:putBackPage animated:[how isEqualToString:@"moving"]];
    DPReport(c, [NSString stringWithFormat:@"fw.putback.%@.at-once", how].UTF8String, YES, nil,
             DPJObject(@"above", DPJStr(putBackAbove()), @"children", DPJStr(putBackChildren()), nil));
    UIView *in = putBackPage.view.superview;
    [putBackGround.view removeFromSuperview];
    [putBackWindow addSubview:putBackGround.view];
    [putBackWindow bringSubviewToFront:in];
}

static void putBackSaid(DPCase *c, NSString *how) {
    DPReport(c, [NSString stringWithFormat:@"fw.putback.%@.after", how].UTF8String, YES, nil,
             DPJObject(@"above", DPJStr(putBackAbove()), @"children", DPJStr(putBackChildren()), nil));
    [putBackGround dismissModalViewControllerAnimated:NO];
}

DP_CASE(fw_presenter_put_back, device) {
    double at = 0.5;
    for (NSString *how in @[ @"still", @"moving" ]) {
        DPAfter(c, at, ^{ putBackUp(c, how); });
        DPAfter(c, at + 1.2, ^{ putBackSaid(c, how); });
        DPAfter(c, at + 2.4, ^{
            putBackWindow.hidden = YES;
            putBackWindow = nil;
            putBackGround = putBackPage = nil;
        });
        at += 2.6;
    }
}

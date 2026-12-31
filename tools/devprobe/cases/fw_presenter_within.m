// A presenting controller whose view lies in another controller's, and what an app
// finds above that view as it dismisses (device). An app keeps a controller of its own
// for choosing a song: its view lies in the menu's, it presents the picker, and as the
// picker is cancelled the app dismisses it and takes [[self view] superview] out.
//   fw.within.<how>.up       what the presenter's view is in while the page is up
//   fw.within.<how>.told     ...and on the line after the dismissal, asked by the page
//   fw.within.<how>.removed  ...and once that view has been taken out
//   fw.within.<how>.after    a second and a half later
// <how>: `still` without an animation, `moving` with one, `kept` with one and nothing
// taken out. `above` names the views above the presenter's, from the nearest; `menu`
// says whether the menu's own view is in the window.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *withinWindow;
static UIViewController *withinMenu, *withinPresenter, *withinPage;

static void withinSaid(DPCase *c, NSString *how, const char *when) {
    NSMutableArray *names = [NSMutableArray new];
    for (UIView *v = withinPresenter.view.superview; v; v = v.superview)
        [names addObject:v == withinWindow ? @"window" : v == withinMenu.view ? @"menu" : NSStringFromClass([v class])];
    DPReport(c, [NSString stringWithFormat:@"fw.within.%@.%s", how, when].UTF8String, YES, nil,
             DPJObject(@"above", DPJStr(names.count ? [names componentsJoinedByString:@" "] : @"nothing"),
                       @"menu", DPJBool(withinMenu.view.window != nil), nil));
}

static void withinUp(BOOL moving) {
    withinWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    withinMenu = [UIViewController new];
    withinMenu.view.backgroundColor = [UIColor blueColor];
    withinPresenter = [UIViewController new];
    withinPresenter.view.backgroundColor = [UIColor clearColor];
    withinPage = [UIViewController new];
    withinPage.view.backgroundColor = [UIColor redColor];
    [withinWindow addSubview:withinMenu.view];
    [withinWindow makeKeyAndVisible];
    [withinMenu.view addSubview:withinPresenter.view];
    [withinPresenter presentModalViewController:withinPage animated:moving];
}

DP_CASE(fw_presenter_within, device) {
    double at = 0.5;
    for (NSString *how in @[ @"still", @"moving", @"kept" ]) {
        const BOOL moving = ![how isEqualToString:@"still"];
        DPAfter(c, at, ^{ withinUp(moving); });
        DPAfter(c, at + 1.5, ^{
            withinSaid(c, how, "up");
            [withinPresenter dismissModalViewControllerAnimated:moving];
            withinSaid(c, how, "told");
            if ([how isEqualToString:@"kept"]) return;
            [withinPresenter.view.superview removeFromSuperview];
            withinSaid(c, how, "removed");
        });
        DPAfter(c, at + 3, ^{
            withinSaid(c, how, "after");
            withinWindow.hidden = YES;
            withinWindow = nil;
            withinMenu = withinPresenter = withinPage = nil;
        });
        at += 3.2;
    }
}

// What becomes of a controller's view that an app put into its window only to
// present another controller on it, and takes out as it dismisses that one
// (device). An app's plug-in of the time does it to show a film or a mail
// sheet over a world it draws with GL.
//   fw.remover.up       where the presenter's view is once the other is up
//   fw.remover.still.*  dismissed without an animation, and the presenter's
//                       view removed in the same turn: `now` in that turn,
//                       `later` 1.5 seconds on
//   fw.remover.moving.* ...dismissed with one
//   fw.remover.first.*  ...removed first, then dismissed without one
//   fw.remover.own.*    the presented one dismisses itself, without one
//   fw.remover.told.*   dismissed without one as an alert's delegate hears that
//                       the alert went, and the presenter's view removed only
//                       where it is in something, as a social SDK does it
// `views` is what the window holds, by name -- "ground", the app's own view,
// "presenter", "other" for a view that is neither -- and `hits` which of them
// a touch in the middle would go to.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *removerWindow;
static UIView *removerGround;
static UIViewController *removerPresenter;

@interface FWAlertsEnd : NSObject <UIAlertViewDelegate>
@property (nonatomic, copy) void (^then)(void);
@end
@implementation FWAlertsEnd
- (void)alertView:(UIAlertView *)alertView didDismissWithButtonIndex:(NSInteger)index { self.then(); }
@end

static NSString *removerNamed(UIView *v) {
    if (!v) return @"none";
    if (v == removerGround) return @"ground";
    if (removerPresenter.isViewLoaded && v == removerPresenter.view) return @"presenter";
    return @"other";
}

static void removerSaid(DPCase *c, NSString *name) {
    NSMutableArray *views = [NSMutableArray new];
    for (UIView *v in removerWindow.subviews) [views addObject:removerNamed(v)];
    UIView *hit = [removerWindow hitTest:CGPointMake(CGRectGetMidX(removerWindow.bounds), CGRectGetMidY(removerWindow.bounds))
                               withEvent:nil];
    while (hit && hit.superview && hit.superview != removerWindow) hit = hit.superview;
    DPReport(c, name.UTF8String, YES, nil,
             DPJObject(@"views", DPJStr([views componentsJoinedByString:@" "]), @"hits", DPJStr(removerNamed(hit)),
                       @"modal", DPJBool(removerPresenter.presentedViewController != nil), nil));
}

static UIViewController *removerUp(void) {
    removerPresenter = [UIViewController new];
    [removerWindow addSubview:removerPresenter.view];
    UIViewController *shown = [UIViewController new];
    shown.view.backgroundColor = [UIColor redColor];
    [removerPresenter presentViewController:shown animated:NO completion:nil];
    return shown;
}

DP_CASE(fw_removed_presenter, device) {
    removerWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    removerGround = [[UIView alloc] initWithFrame:removerWindow.bounds];
    removerGround.backgroundColor = [UIColor blueColor];
    [removerWindow addSubview:removerGround];
    [removerWindow makeKeyAndVisible];
    __block UIViewController *shown;
    DPAfter(c, 0.5, ^{ shown = removerUp(); });
    DPAfter(c, 1.5, ^{
        removerSaid(c, @"fw.remover.up");
        [removerPresenter dismissViewControllerAnimated:NO completion:nil];
        [removerPresenter.view removeFromSuperview];
        removerSaid(c, @"fw.remover.still.now");
    });
    DPAfter(c, 3, ^{
        removerSaid(c, @"fw.remover.still.later");
        [removerPresenter.view removeFromSuperview];
        shown = removerUp();
    });
    DPAfter(c, 4, ^{
        [removerPresenter dismissViewControllerAnimated:YES completion:nil];
        [removerPresenter.view removeFromSuperview];
        removerSaid(c, @"fw.remover.moving.now");
    });
    DPAfter(c, 5.5, ^{
        removerSaid(c, @"fw.remover.moving.later");
        [removerPresenter.view removeFromSuperview];
        shown = removerUp();
    });
    DPAfter(c, 6.5, ^{
        [removerPresenter.view removeFromSuperview];
        [removerPresenter dismissViewControllerAnimated:NO completion:nil];
        removerSaid(c, @"fw.remover.first.now");
    });
    DPAfter(c, 8, ^{
        removerSaid(c, @"fw.remover.first.later");
        [removerPresenter.view removeFromSuperview];
        shown = removerUp();
    });
    DPAfter(c, 9, ^{
        [shown dismissViewControllerAnimated:NO completion:nil];
        [removerPresenter.view removeFromSuperview];
        removerSaid(c, @"fw.remover.own.now");
    });
    DPAfter(c, 10.5, ^{ removerSaid(c, @"fw.remover.own.later"); });
}

DP_CASE(fw_removed_presenter_told, device) {
    removerWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    removerGround = [[UIView alloc] initWithFrame:removerWindow.bounds];
    removerGround.backgroundColor = [UIColor blueColor];
    [removerWindow addSubview:removerGround];
    [removerWindow makeKeyAndVisible];
    static FWAlertsEnd *told;
    told = [FWAlertsEnd new];
    told.then = ^{
        [removerPresenter dismissViewControllerAnimated:NO completion:nil];
        if (removerPresenter.view.superview) [removerPresenter.view removeFromSuperview];
        removerSaid(c, @"fw.remover.told.now");
    };
    __block UIAlertView *alert;
    __block UIViewController *shown;
    DPAfter(c, 0.5, ^{ shown = removerUp(); });
    DPAfter(c, 1.5, ^{
        alert = [[UIAlertView alloc] initWithTitle:@"It failed" message:nil delegate:told cancelButtonTitle:@"OK"
                                 otherButtonTitles:nil];
        [alert show];
    });
    DPAfter(c, 3, ^{ [alert dismissWithClickedButtonIndex:0 animated:YES]; });
    DPAfter(c, 5, ^{
        removerSaid(c, @"fw.remover.told.later");
        removerWindow.hidden = YES;
        removerWindow = nil;
    });
}

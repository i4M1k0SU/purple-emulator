// What a dialogue the app takes down itself tells its delegate, and which of
// it comes before the call that took it down returns.
//
// -dismissWithClickedButtonIndex:animated: is the app's, not a person's
// press: the delegate is told the dialogue will go and that it went, and
// whether it is told of a click is the question. Each case shows a dialogue
// over the runner's window, waits for it to be up, takes it down with index
// 0, and notes what the delegate heard against "returned", noted the moment
// the dismissal call came back.

#import <UIKit/UIKit.h>

#import "devprobe.h"

// A delegate of both kinds that notes what it is told.
@interface DPDialogueListener : NSObject <UIAlertViewDelegate, UIActionSheetDelegate>
- (instancetype)initWithCase:(DPCase *)c;
@end

@implementation DPDialogueListener {
    DPCase *_case;
}

- (instancetype)initWithCase:(DPCase *)c {
    if ((self = [super init])) _case = c;
    return self;
}

- (void)note:(NSString *)what index:(NSInteger)index {
    DPNote(_case, [NSString stringWithFormat:@"%@:%ld", what, (long)index]);
}

- (void)willPresentAlertView:(UIAlertView *)alertView { DPNote(_case, @"willPresent"); }
- (void)didPresentAlertView:(UIAlertView *)alertView { DPNote(_case, @"didPresent"); }
- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)index {
    [self note:@"clicked" index:index];
}
- (void)alertView:(UIAlertView *)alertView willDismissWithButtonIndex:(NSInteger)index {
    [self note:@"willDismiss" index:index];
}
- (void)alertView:(UIAlertView *)alertView didDismissWithButtonIndex:(NSInteger)index {
    [self note:@"didDismiss" index:index];
}
- (void)alertViewCancel:(UIAlertView *)alertView { DPNote(_case, @"cancel"); }

- (void)willPresentActionSheet:(UIActionSheet *)sheet { DPNote(_case, @"willPresent"); }
- (void)didPresentActionSheet:(UIActionSheet *)sheet { DPNote(_case, @"didPresent"); }
- (void)actionSheet:(UIActionSheet *)sheet clickedButtonAtIndex:(NSInteger)index {
    [self note:@"clicked" index:index];
}
- (void)actionSheet:(UIActionSheet *)sheet willDismissWithButtonIndex:(NSInteger)index {
    [self note:@"willDismiss" index:index];
}
- (void)actionSheet:(UIActionSheet *)sheet didDismissWithButtonIndex:(NSInteger)index {
    [self note:@"didDismiss" index:index];
}
- (void)actionSheetCancel:(UIActionSheet *)sheet { DPNote(_case, @"cancel"); }

@end

// The view a sheet is shown in: the runner's window's.
static UIView *shownIn(void) {
    UIWindow *w = [UIApplication sharedApplication].keyWindow ?: [UIApplication sharedApplication].windows.firstObject;
    return w.rootViewController.view ?: w;
}

// Shown, and once it is up taken down by the app with index 0: the events,
// "returned" the moment the dismissal came back, and the dialogue's
// -visible then and a second later. The delegate is kept to the end: the
// dialogue does not keep it.
static void dismissedByTheApp(DPCase *c, const char *name, id dialogue, id delegate,
                              void (^show)(void), BOOL animated) {
    DPNote(c, @"show");
    show();
    DPAfter(c, 1.0, ^{
        DPNote(c, [NSString stringWithFormat:@"visible:%d", [dialogue isVisible]]);
        DPNote(c, @"dismiss");
        [dialogue dismissWithClickedButtonIndex:0 animated:animated];
        DPNote(c, [NSString stringWithFormat:@"returned, visible:%d", [dialogue isVisible]]);
        DPAfter(c, 1.0, ^{
            DPNote(c, [NSString stringWithFormat:@"visible:%d", [dialogue isVisible]]);
            DPReport(c, name, YES, nil, DPJObject(@"events", DPJEvents(c), nil));
            (void)delegate;
        });
    });
}

DP_CASE(alert_dismissed_by_the_app_animated, behaviour) {
    DPDialogueListener *d = [[DPDialogueListener alloc] initWithCase:c];
    UIAlertView *a = [[UIAlertView alloc] initWithTitle:@"devprobe"
                                                message:@"taken down by the app, animated"
                                               delegate:d
                                      cancelButtonTitle:@"Cancel"
                                      otherButtonTitles:@"One", nil];
    dismissedByTheApp(c, "dialogue.UIAlertView.dismissedByTheApp.animated", a, d, ^{
        [a show];
    }, YES);
}

DP_CASE(sheet_dismissed_by_the_app, behaviour) {
    DPDialogueListener *d = [[DPDialogueListener alloc] initWithCase:c];
    UIActionSheet *s = [[UIActionSheet alloc] initWithTitle:@"devprobe"
                                                   delegate:d
                                          cancelButtonTitle:@"Cancel"
                                     destructiveButtonTitle:nil
                                          otherButtonTitles:@"One", nil];
    dismissedByTheApp(c, "dialogue.UIActionSheet.dismissedByTheApp", s, d, ^{
        [s showInView:shownIn()];
    }, NO);
}

DP_CASE(sheet_dismissed_by_the_app_animated, behaviour) {
    DPDialogueListener *d = [[DPDialogueListener alloc] initWithCase:c];
    UIActionSheet *s = [[UIActionSheet alloc] initWithTitle:@"devprobe"
                                                   delegate:d
                                          cancelButtonTitle:@"Cancel"
                                     destructiveButtonTitle:nil
                                          otherButtonTitles:@"One", nil];
    dismissedByTheApp(c, "dialogue.UIActionSheet.dismissedByTheApp.animated", s, d, ^{
        [s showInView:shownIn()];
    }, YES);
}

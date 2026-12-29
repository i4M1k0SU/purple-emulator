// A view an app puts straight in the window beside its controller's, and turns
// itself for the landscape it is in (device): a social SDK's sign-in dialogue
// of 2010 to 2012 goes over a game so. Until iOS 8 the window stays upright, and
// the view is turned by -statusBarOrientation and placed in the upright
// window's points.
//   fw.dialogue.added     its middle at that of -applicationFrame, put in level
//   fw.dialogue.turned    then given the quarter turn, at a thousandth of its
//                         size and at once at the whole
//   fw.dialogue.placed    -center moved 40 down and -frame set to itself less 10
//                         on each side
//   fw.dialogue.turned.first  one given its turn before it is put in
//   fw.dialogue.level     one that is not turned
//   fw.dialogue.whole     one of the landscape screen's size, put in level and
//                         turned there, as another SDK's full page is
//   fw.dialogue.whole.first  that one turned before it is put in
// "shown" is the box it has in the first controller's view, the landscape
// picture, and "top" which side of that its own top is; "frame", "center" and
// "transform" are its own answers. They say something of the era only in a
// bundle linked before iOS 6 whose Info.plist starts it in landscape.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPDialogueController : UIViewController
@end
@implementation DPDialogueController
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == UIInterfaceOrientationLandscapeRight || o == UIInterfaceOrientationLandscapeLeft;
}
@end

static UIWindow *dialogueWindow;
static DPDialogueController *dialogueFirst;

DP_LAUNCH_CASE(fw_turned_dialogue_made, device) {
    dialogueWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    dialogueFirst = [DPDialogueController new];
    [dialogueWindow addSubview:dialogueFirst.view];
    [dialogueWindow makeKeyAndVisible];
}

static NSString *rect(CGRect r) {
    return [NSString stringWithFormat:@"%.0f,%.0f %.0fx%.0f", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

static void say(DPCase *c, const char *name, UIView *v) {
    UIView *picture = dialogueFirst.view;
    const CGRect b = v.bounds;
    const CGPoint middle = [v convertPoint:CGPointMake(b.size.width / 2, b.size.height / 2) toView:picture];
    const CGPoint top = [v convertPoint:CGPointMake(b.size.width / 2, 0) toView:picture];
    const CGFloat x = top.x - middle.x, y = top.y - middle.y;
    const CGAffineTransform t = v.transform;
    DPReport(c, name, YES, nil,
             DPJObject(@"shown", DPJStr(rect([v convertRect:b toView:picture])), @"top",
                       DPJStr(fabs(x) > fabs(y) ? (x > 0 ? @"right" : @"left") : (y > 0 ? @"bottom" : @"top")), @"frame",
                       DPJStr(rect(v.frame)), @"center",
                       DPJStr(([NSString stringWithFormat:@"%.0f,%.0f", v.center.x, v.center.y])), @"transform",
                       DPJStr(([NSString stringWithFormat:@"%.0f %.0f %.0f %.0f", t.a + 0.0, t.b + 0.0, t.c + 0.0, t.d + 0.0])),
                       @"statusBar", @([UIApplication sharedApplication].statusBarOrientation), nil));
}

static UIView *dialogue(void) {
    const CGRect in = [UIScreen mainScreen].applicationFrame;
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 240, 180)];
    v.center = CGPointMake(floor(CGRectGetMidX(in)), floor(CGRectGetMidY(in)));
    v.backgroundColor = [UIColor lightGrayColor];
    return v;
}

static CGAffineTransform itsTurn(void) {
    switch ([UIApplication sharedApplication].statusBarOrientation) {
        case UIInterfaceOrientationLandscapeLeft: return CGAffineTransformMakeRotation(-M_PI_2);
        case UIInterfaceOrientationLandscapeRight: return CGAffineTransformMakeRotation(M_PI_2);
        default: return CGAffineTransformIdentity;
    }
}

DP_CASE(fw_turned_dialogue, device) {
    if (!dialogueWindow) {
        DPSkip(c, "fw.dialogue.added", "asked for alone, at the launch");
        return;
    }
    DPAfter(c, 1, ^{
        UIView *v = dialogue();
        [dialogueWindow addSubview:v];
        say(c, "fw.dialogue.added", v);
        v.transform = CGAffineTransformScale(itsTurn(), 0.001, 0.001);
        v.transform = itsTurn();
        say(c, "fw.dialogue.turned", v);
        v.center = CGPointMake(v.center.x, v.center.y + 40);
        v.frame = CGRectInset(v.frame, 10, 10);
        say(c, "fw.dialogue.placed", v);
        [v removeFromSuperview];
        UIView *first = dialogue();
        first.transform = itsTurn();
        [dialogueWindow addSubview:first];
        say(c, "fw.dialogue.turned.first", first);
        [first removeFromSuperview];
        UIView *level = dialogue();
        [dialogueWindow addSubview:level];
        say(c, "fw.dialogue.level", level);
        [level removeFromSuperview];
        const CGRect screen = [UIScreen mainScreen].bounds;
        for (int before = 0; before < 2; ++before) {
            UIView *whole = [[UIView alloc] initWithFrame:CGRectMake(0, 0, screen.size.height, screen.size.width)];
            whole.center = CGPointMake(CGRectGetMidX(screen), CGRectGetMidY(screen));
            if (before) whole.transform = itsTurn();
            [dialogueWindow addSubview:whole];
            if (!before) whole.transform = itsTurn();
            say(c, before ? "fw.dialogue.whole.first" : "fw.dialogue.whole", whole);
            [whole removeFromSuperview];
        }
        dialogueWindow.hidden = YES;
    });
}

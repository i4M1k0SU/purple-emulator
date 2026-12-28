// Which controllers UIKit tells that their view appears and disappears, when a
// controller's view is put inside another's with -addSubview: and nothing else
// (device). Before iOS 5 there was no containment to say it with: an app told
// the inner controller itself, or left it untold.
//   fw.nested.launch     the outer controller's view goes into a window that is
//                        then shown, the inner one's already in it
//   fw.nested.added      the inner view put into the outer one on screen
//   fw.nested.presented  a controller presented on the outer one, full screen
//   fw.nested.dismissed  ...and dismissed
//   fw.nested.taken.out  the inner view removed
//   fw.nested.straight   a controller's view put straight into the window, over
//                        the first one's
//   fw.nested.straight.taken.out  ...and removed
//   fw.nested.wrapped    a controller's view in a plain view of the window's,
//                        no controller's
//   fw.nested.wrapped.taken.out  ...and removed
//   fw.nested.child      the inner one made a child, then its view added: what
//                        an app since iOS 5 does
//   fw.nested.inner.presents   a controller presented on the inner one
//   fw.nested.inner.dismisses  ...and dismissed
//   fw.nested.bar        a navigation controller's view put into the outer one,
//                        a page of it on top
//   fw.nested.bar.pushed ...a second page pushed
//   fw.nested.bar.popped ...and popped
//   fw.nested.bar.presented  a controller presented on the outer one over them
//   fw.nested.bar.dismissed  ...and dismissed
//   fw.nested.bar.animated   a page pushed with an animation
//   fw.nested.bar.taken.out  ...and the navigation controller's view removed
//   fw.nested.bar.straight          the same navigation controller's view
//   fw.nested.bar.straight.pushed   straight in the window, and a page pushed
// "told" is every message in order, by the controller's name. The answers go
// by the SDK the app is linked against. A `?` after one is said with the view
// in no superview yet, or no longer, and "on:" names the page of the nested
// navigation controller that is in the window at the end.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *nestedTold;

@interface DPNested : UIViewController
@property (nonatomic, copy) NSString *who;
@end
@implementation DPNested
- (void)say:(NSString *)what {
    [nestedTold addObject:[NSString stringWithFormat:@"%@.%@%@", self.who, what, self.view.superview ? @"" : @"?"]];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self say:@"will"];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self say:@"did"];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self say:@"willGo"];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self say:@"gone"];
}
@end

static DPNested *nested(NSString *who) {
    DPNested *vc = [DPNested new];
    vc.who = who;
    return vc;
}

// The pages of the nested navigation controller, to say which is on screen.
static NSArray *nestedPages;

static void told(DPCase *c, const char *name) {
    for (DPNested *page in nestedPages)
        if (page.isViewLoaded && page.view.window) [nestedTold addObject:[@"on:" stringByAppendingString:page.who]];
    DPReport(c, name, YES, nil, DPJObject(@"told", DPJStr([nestedTold componentsJoinedByString:@" "]), nil));
    [nestedTold removeAllObjects];
}

DP_CASE(fw_nested_appearance, device) {
    nestedTold = [NSMutableArray new];
    UIWindow *w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    DPNested *outer = nested(@"outer"), *first = nested(@"first"), *inner = nested(@"inner"),
             *shown = nested(@"shown"), *straight = nested(@"straight"), *child = nested(@"child");
    DPNested *wrapped = nested(@"wrapped");
    UIView *plain = [[UIView alloc] initWithFrame:w.bounds];
    [outer.view addSubview:first.view];
    [w addSubview:outer.view];
    [w makeKeyAndVisible];
    DPAfter(c, 1, ^{
        told(c, "fw.nested.launch");
        [first.view removeFromSuperview];
        [nestedTold removeAllObjects];
        [outer.view addSubview:inner.view];
    });
    DPAfter(c, 2, ^{
        told(c, "fw.nested.added");
        [outer presentViewController:shown animated:NO completion:nil];
    });
    DPAfter(c, 3, ^{
        told(c, "fw.nested.presented");
        [outer dismissViewControllerAnimated:NO completion:nil];
    });
    DPAfter(c, 4, ^{
        told(c, "fw.nested.dismissed");
        [inner.view removeFromSuperview];
    });
    DPAfter(c, 5, ^{
        told(c, "fw.nested.taken.out");
        [w addSubview:straight.view];
    });
    DPAfter(c, 6, ^{
        told(c, "fw.nested.straight");
        [straight.view removeFromSuperview];
    });
    DPAfter(c, 7, ^{
        told(c, "fw.nested.straight.taken.out");
        [w addSubview:plain];
        [plain addSubview:wrapped.view];
    });
    DPAfter(c, 7.5, ^{
        told(c, "fw.nested.wrapped");
        [wrapped.view removeFromSuperview];
    });
    DPAfter(c, 8, ^{
        told(c, "fw.nested.wrapped.taken.out");
        [plain removeFromSuperview];
        [outer addChildViewController:child];
        [outer.view addSubview:child.view];
        [child didMoveToParentViewController:outer];
    });
    DPAfter(c, 9, ^{
        told(c, "fw.nested.child");
        [child.view removeFromSuperview];
        [child removeFromParentViewController];
        [outer.view addSubview:inner.view];
        [nestedTold removeAllObjects];
        [inner presentViewController:shown animated:NO completion:nil];
    });
    DPAfter(c, 10, ^{
        told(c, "fw.nested.inner.presents");
        [inner dismissViewControllerAnimated:NO completion:nil];
    });
    DPNested *page = nested(@"page"), *next = nested(@"next");
    UINavigationController *bar = [[UINavigationController alloc] initWithRootViewController:page];
    DPAfter(c, 11, ^{
        told(c, "fw.nested.inner.dismisses");
        [inner.view removeFromSuperview];
        [nestedTold removeAllObjects];
        [outer.view addSubview:bar.view];
        nestedPages = @[page, next];
    });
    DPAfter(c, 12, ^{
        told(c, "fw.nested.bar");
        [bar pushViewController:next animated:NO];
    });
    DPAfter(c, 13, ^{
        told(c, "fw.nested.bar.pushed");
        __unused UIViewController *popped = [bar popViewControllerAnimated:NO];
    });
    DPAfter(c, 14, ^{
        told(c, "fw.nested.bar.popped");
        [outer presentViewController:shown animated:NO completion:nil];
    });
    DPAfter(c, 15, ^{
        told(c, "fw.nested.bar.presented");
        [outer dismissViewControllerAnimated:NO completion:nil];
    });
    DPAfter(c, 16, ^{
        told(c, "fw.nested.bar.dismissed");
        [bar pushViewController:next animated:YES];
    });
    DPAfter(c, 17, ^{
        told(c, "fw.nested.bar.animated");
        [bar.view removeFromSuperview];
    });
    DPNested *top = nested(@"top");
    UINavigationController *over = [[UINavigationController alloc] initWithRootViewController:top];
    DPAfter(c, 18, ^{
        told(c, "fw.nested.bar.taken.out");
        [w addSubview:over.view];
    });
    DPAfter(c, 19, ^{
        told(c, "fw.nested.bar.straight");
        [over pushViewController:inner animated:NO];
    });
    DPAfter(c, 20, ^{
        told(c, "fw.nested.bar.straight.pushed");
        w.hidden = YES;
        (void)first;
    });
}

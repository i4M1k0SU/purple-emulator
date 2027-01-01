// A navigation controller whose view the app put straight into its window, takes out of it for a
// view of its own, and puts back: what the controller, its page and its delegate hear of it, and
// whether they go on hearing of pages that are pushed and popped afterwards.
//
//   fw.putback.plain        taken out, and put back half a second later
//   fw.putback.at.once      taken out and put back in one turn
//   fw.putback.flip         each in a transition of the window's, for a view that takes its place
//   fw.putback.root         the plain one, in a window that was given the controller as its root
//   fw.putback.page         the plain one with a page pushed on it
// Each answers what was heard, a list a step: shown, taken out, put back, pushed, popped. "W" and
// "D" are will and did; "a" and "d" appear and disappear; "n" the controller, "p" and "q" its first
// and second page; "s" the delegate's willShow and didShow. At the end, whether the bar is hidden,
// which the delegate does at each willShow of the first page and undoes at the second's.
#import <UIKit/UIKit.h>
#import "fw_common.h"
#import "runner.h"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static NSMutableString *backSaid;
static void backSay(NSString *what) { [backSaid appendFormat:@"%@%@", backSaid.length ? @" " : @"", what]; }

@interface FWBackPage : UIViewController
@property (nonatomic, copy) NSString *letter;
@end
@implementation FWBackPage
- (void)viewWillAppear:(BOOL)a { [super viewWillAppear:a]; backSay([@"Wa" stringByAppendingString:self.letter]); }
- (void)viewDidAppear:(BOOL)a { [super viewDidAppear:a]; backSay([@"Da" stringByAppendingString:self.letter]); }
- (void)viewWillDisappear:(BOOL)a { [super viewWillDisappear:a]; backSay([@"Wd" stringByAppendingString:self.letter]); }
- (void)viewDidDisappear:(BOOL)a { [super viewDidDisappear:a]; backSay([@"Dd" stringByAppendingString:self.letter]); }
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)to { return to == UIInterfaceOrientationPortrait; }
@end
@interface FWBackNav : UINavigationController <UINavigationControllerDelegate>
@end
@implementation FWBackNav
- (void)viewWillAppear:(BOOL)a { [super viewWillAppear:a]; backSay(@"Wan"); }
- (void)viewDidAppear:(BOOL)a { [super viewDidAppear:a]; backSay(@"Dan"); }
- (void)viewWillDisappear:(BOOL)a { [super viewWillDisappear:a]; backSay(@"Wdn"); }
- (void)viewDidDisappear:(BOOL)a { [super viewDidDisappear:a]; backSay(@"Ddn"); }
- (void)navigationController:(UINavigationController *)nav willShowViewController:(UIViewController *)page animated:(BOOL)a {
    backSay([@"Ws" stringByAppendingString:((FWBackPage *)page).letter]);
    [self setNavigationBarHidden:[((FWBackPage *)page).letter isEqual:@"p"] animated:a];
}
- (void)navigationController:(UINavigationController *)nav didShowViewController:(UIViewController *)page animated:(BOOL)a {
    backSay([@"Ds" stringByAppendingString:((FWBackPage *)page).letter]);
}
@end

static FWBackPage *backPage(NSString *letter) {
    FWBackPage *const p = [FWBackPage new];
    p.letter = letter;
    p.title = letter;
    return p;
}

static void backRun(DPCase *c, NSString *how) {
    UIWindow *const probes = [UIApplication sharedApplication].keyWindow;
    UIWindow *const w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    FWBackNav *const nav = [[FWBackNav alloc] initWithRootViewController:backPage(@"p")];
    nav.delegate = nav;
    UIView *const other = [[UIView alloc] initWithFrame:w.bounds];
    other.backgroundColor = [UIColor blueColor];
    BOOL const flip = [how isEqual:@"flip"], once = [how isEqual:@"at.once"];
    NSMutableArray *const heard = [NSMutableArray array];
    void (^const heardSo)(NSString *) = ^(NSString *step) {
        [heard addObject:[NSString stringWithFormat:@"%@: %@", step, backSaid]];
        backSaid = [NSMutableString string];
    };
    void (^const change)(UIView *, UIView *) = ^(UIView *out, UIView *in) {
        if (flip) {
            [UIView beginAnimations:nil context:NULL];
            [UIView setAnimationDuration:0.3];
            [UIView setAnimationTransition:UIViewAnimationTransitionFlipFromLeft forView:w cache:YES];
        }
        [out removeFromSuperview];
        if (in) [w addSubview:in];
        if (flip) [UIView commitAnimations];
    };
    backSaid = [NSMutableString string];
    if ([how isEqual:@"root"]) w.rootViewController = nav;
    else [w addSubview:nav.view];
    [w makeKeyAndVisible];
    DPAfter(c, 0.5, ^{
        heardSo(@"shown");
        if ([how isEqual:@"page"]) [nav pushViewController:backPage(@"q") animated:NO];
        DPAfter(c, 0.3, ^{
            if ([how isEqual:@"page"]) heardSo(@"pushed before");
            change(nav.view, other);
            if (once) change(other, nav.view);
            DPAfter(c, 0.6, ^{
                heardSo(once ? @"out and back" : @"taken out");
                if (!once) change(other, nav.view);
                DPAfter(c, 0.6, ^{
                    if (!once) heardSo(@"put back");
                    if (![how isEqual:@"page"]) [nav pushViewController:backPage(@"q") animated:YES];
                    DPAfter(c, 0.9, ^{
                        if (![how isEqual:@"page"]) heardSo(@"pushed");
                        [[nav popViewControllerAnimated:YES] class];
                        DPAfter(c, 0.9, ^{
                            heardSo(@"popped");
                            [heard addObject:nav.navigationBarHidden ? @"the bar is hidden" : @"the bar is there"];
                            DPReport(c, [@"fw.putback." stringByAppendingString:how].UTF8String, YES, nil,
                                     DPJStr([heard componentsJoinedByString:@"; "]));
                            w.hidden = YES;
                            [probes makeKeyAndVisible];
                        });
                    });
                });
            });
        });
    });
}
DP_CASE(fw_putback_plain, device) { backRun(c, @"plain"); }
DP_CASE(fw_putback_once, device) { backRun(c, @"at.once"); }
DP_CASE(fw_putback_flip, device) { backRun(c, @"flip"); }
DP_CASE(fw_putback_root, device) { backRun(c, @"root"); }
DP_CASE(fw_putback_page, device) { backRun(c, @"page"); }

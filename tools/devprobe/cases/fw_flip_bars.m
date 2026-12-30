// Where the bars of two navigation controllers stand that a controller of the
// app's own shows in turn (device), as the two sides of a utility of 2008 did:
// its view holds the one's, and an info button takes that out, tells both what
// UIKit told a controller then, and puts the other's in under a flip. Neither
// is ever a child of the controller around them.
//   fw.flip.bars   the bar's and the page's rectangle on the window as each
//                  side is shown: the front, the back, the front again and so
//                  on, six times. The same side stands where it stood before.
//   fw.flip.launched   the same in the window the app makes as it launches

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPFlipper : UIViewController {
  @public
    UINavigationController *sides[2];
    int shown;
}
- (void)flip;
@end
@implementation DPFlipper
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == UIInterfaceOrientationPortrait;
}
- (void)loadView {
    UIView *v = [[UIView alloc] initWithFrame:[UIScreen mainScreen].applicationFrame];
    v.backgroundColor = [UIColor grayColor];
    self.view = v;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    sides[0].view.frame = self.view.bounds;
    [self.view addSubview:sides[0].view];
}
- (void)flip {
    UINavigationController *going = sides[shown], *coming = sides[!shown];
    [UIView beginAnimations:nil context:NULL];
    [UIView setAnimationDuration:0.3];
    [UIView setAnimationTransition:shown ? UIViewAnimationTransitionFlipFromLeft
                                         : UIViewAnimationTransitionFlipFromRight
                           forView:self.view
                             cache:YES];
    coming.view.frame = self.view.bounds;
    [coming viewWillAppear:YES];
    [going viewWillDisappear:YES];
    [going.view removeFromSuperview];
    [self.view addSubview:coming.view];
    [going viewDidDisappear:YES];
    [coming viewDidAppear:YES];
    [UIView commitAnimations];
    shown = !shown;
}
@end

static UIWindow *flipWindow;
static DPFlipper *flipper;

static NSString *flipRect(UIView *v) {
    const CGRect r = [v convertRect:v.bounds toView:nil];
    return [NSString stringWithFormat:@"%.0f,%.0f %.0fx%.0f", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

static void flipAgain(DPCase *c, const char *name, NSMutableArray *rows, int left) {
    DPAfter(c, 0.9, ^{
        UINavigationController *n = flipper->sides[flipper->shown];
        // Not by asking for its -view, which is what a flip asks for.
        [n.navigationBar.superview layoutIfNeeded];
        [rows addObject:DPJStr([NSString stringWithFormat:@"%@: bar %@, page %@", flipper->shown ? @"back" : @"front",
                                                          flipRect(n.navigationBar),
                                                          flipRect(n.topViewController.view)])];
        if (left) {
            [flipper flip];
            flipAgain(c, name, rows, left - 1);
            return;
        }
        DPReport(c, name, YES, nil, DPJArray(rows));
        flipWindow.hidden = YES;
        flipWindow = nil;
        flipper = nil;
    });
}

static void makeTheSides(void) {
    flipper = [DPFlipper new];
    for (int i = 0; i < 2; ++i) {
        UIViewController *page = [UIViewController new];
        page.title = i ? @"Back" : @"Front";
        page.view.backgroundColor = i ? [UIColor yellowColor] : [UIColor redColor];
        flipper->sides[i] = [[UINavigationController alloc] initWithRootViewController:page];
    }
    flipWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    [flipWindow addSubview:flipper.view];
    [flipWindow makeKeyAndVisible];
}

DP_CASE(fw_flip_bars, device) {
    makeTheSides();
    flipAgain(c, "fw.flip.bars", [NSMutableArray array], 5);
}

DP_LAUNCH_CASE(fw_flip_launched_made, device) { makeTheSides(); }
DP_CASE(fw_flip_launched, device) {
    if (!flipWindow) {
        DPSkip(c, "fw.flip.launched", "asked for by name in a launch of its own");
        return;
    }
    flipAgain(c, "fw.flip.launched", [NSMutableArray array], 5);
}

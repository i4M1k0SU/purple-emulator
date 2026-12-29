// What an iPad app's split view shows of its two pages, and what it says to
// them and to its delegate (device). The button is put into a bar on the second page.
//   fw.split.phone      made by an app on an iPhone
//   fw.split.made       given its two pages, and its delegate
//   fw.split.loaded     asked for its view
//   fw.split.added      ...which is put into a window 768 by 1024
//   fw.split.launch     a second and a half after that
//   fw.split.pressed    the button the delegate was handed, pressed
//   fw.split.again      ...and pressed again
//   fw.split.presented  the popover it was handed, presented by that button
//   fw.split.dismissed  ...and dismissed by the app
//   fw.split.changed    the second page changed for another
//   fw.split.gone       its view out of the window
//   fw.split.kept       one whose delegate wants the first page kept
//                       (-splitViewController:shouldHideViewController:inOrientation:,
//                       which iOS 5 asks)
//   fw.split.alone      one with no delegate
//   fw.split.tab        one that is a tab's
//   fw.split.own        one of a class of the app's, upright, whose -viewWillAppear:
//                       places both pages itself and is not passed on
//   fw.split.across     one put in, 1024 by 768, with the status bar on its side
//   fw.split.accepts    the orientations one accepts, the first page's being all
//                       four and the second's portrait alone
// "first" and "second" are the pages' frames in the split view, or "out" for one
// that cannot be seen there; "told" what the pages and the delegate hear, in
// order. By the way the app is held: upright the first page is out, and the
// delegate has a button to bring it back in a popover; on its side both are in.
// An iPhone has the class and refuses an app that makes one, going by what
// UIDevice says: the case has it say iPad from there on, inside this app alone,
// and has the class told it is as wide as on one.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#import "fw_common.h"

static NSMutableArray *splitTold, *splitKept;
static UIWindow *splitWindow;

@interface DPSplitPage : UIViewController
@property(nonatomic) BOOL upright;
@end
@implementation DPSplitPage
- (void)say:(NSString *)what { [splitTold addObject:[NSString stringWithFormat:@"%@.%@", self.title, what]]; }
- (void)viewDidLoad { [super viewDidLoad]; [self say:@"loaded"]; }
- (void)viewWillAppear:(BOOL)a { [super viewWillAppear:a]; [self say:@"will"]; }
- (void)viewDidAppear:(BOOL)a { [super viewDidAppear:a]; [self say:@"did"]; }
- (void)viewWillDisappear:(BOOL)a { [super viewWillDisappear:a]; [self say:@"going"]; }
- (void)viewDidDisappear:(BOOL)a { [super viewDidDisappear:a]; [self say:@"gone"]; }
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return !self.upright || o == UIInterfaceOrientationPortrait;
}
@end

@interface DPSplitEar : NSObject <UISplitViewControllerDelegate>
@property(nonatomic, strong) UIBarButtonItem *button;
@property(nonatomic, strong) UIPopoverController *popover;
@property(nonatomic, strong) UIToolbar *bar;
@end
@implementation DPSplitEar
- (void)splitViewController:(UISplitViewController *)split
     willHideViewController:(UIViewController *)page
          withBarButtonItem:(UIBarButtonItem *)button
       forPopoverController:(UIPopoverController *)popover {
    [splitTold addObject:[NSString stringWithFormat:@"hide(%@, button %@, popover %gx%g of %@)", page.title,
                                                    button.title, popover.popoverContentSize.width,
                                                    popover.popoverContentSize.height,
                                                    popover.contentViewController.title]];
    self.button = button;
    self.popover = popover;
    self.bar.items = @[button];
}
- (void)splitViewController:(UISplitViewController *)split
     willShowViewController:(UIViewController *)page
  invalidatingBarButtonItem:(UIBarButtonItem *)button {
    [splitTold addObject:button && button == self.button ? @"show" : @"show, another button"];
    self.button = nil;
    self.popover = nil;
    self.bar.items = nil;
}
- (void)splitViewController:(UISplitViewController *)split
          popoverController:(UIPopoverController *)popover
  willPresentViewController:(UIViewController *)page {
    [splitTold addObject:popover == self.popover ? @"present" : @"present another"];
}
@end

@interface DPSplitKeepingEar : DPSplitEar
@end
@implementation DPSplitKeepingEar
- (BOOL)splitViewController:(UISplitViewController *)split
   shouldHideViewController:(UIViewController *)page
              inOrientation:(UIInterfaceOrientation)orientation {
    [splitTold addObject:[NSString stringWithFormat:@"asked%d", (int)orientation]];
    return NO;
}
@end

@interface DPSplitOwn : UISplitViewController
@end
@implementation DPSplitOwn
- (void)viewWillAppear:(BOOL)a {
    const CGFloat down = self.view.bounds.size.height;
    [self.viewControllers[0] view].frame = CGRectMake(40, 0, 300, down);
    [self.viewControllers[1] view].frame = CGRectMake(400, 0, 368, down);
}
@end

static DPSplitPage *splitPage(NSString *title) {
    DPSplitPage *page = [DPSplitPage new];
    page.title = title;
    [splitKept addObject:page];
    return page;
}

static UISplitViewController *splitOf(DPSplitEar *ear) {
    UISplitViewController *split = [UISplitViewController new];
    split.viewControllers = @[splitPage(@"First"), splitPage(@"Second")];
    split.delegate = ear;
    [splitKept addObject:split];
    return split;
}

static NSString *splitPlace(UISplitViewController *split, NSUInteger n) {
    UIViewController *page = split.viewControllers.count > n ? split.viewControllers[n] : nil;
    if (!page.isViewLoaded || !page.view.window) return @"out";
    const CGRect r = [page.view convertRect:page.view.bounds toView:split.view];
    if (page.view.hidden || !CGRectIntersectsRect(r, split.view.bounds)) return @"out";
    return [NSString stringWithFormat:@"%g,%g %gx%g", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

static void splitSays(DPCase *c, const char *name, UISplitViewController *split, DPSplitEar *ear) {
    const CGSize s = split.isViewLoaded ? split.view.bounds.size : CGSizeZero;
    int in_it = 0;
    for (UIViewController *page in split.viewControllers) in_it += page.splitViewController == split;
    DPReport(c, name, YES, nil,
             DPJObject(@"split", DPJStr([NSString stringWithFormat:@"%gx%g", s.width, s.height]),
                       @"first", DPJStr(splitPlace(split, 0)), @"second", DPJStr(splitPlace(split, 1)),
                       @"knows", DPJInt(in_it), @"popover", DPJInt(ear.popover.popoverVisible),
                       @"told", DPJStr([splitTold componentsJoinedByString:@" "]), nil));
    [splitTold removeAllObjects];
}

static void splitPress(DPSplitEar *ear) {
    if (ear.button)
        [[UIApplication sharedApplication] sendAction:ear.button.action to:ear.button.target from:ear.button forEvent:nil];
}

// The status bar's word is the interface's before iOS 6, and an app sets it.
static void splitBar(UIInterfaceOrientation to) {
    [[UIApplication sharedApplication] setStatusBarOrientation:to animated:NO];
}

DP_CASE(fw_split_view, device) {
    splitTold = [NSMutableArray new];
    splitKept = [NSMutableArray new];
    if ([UIDevice currentDevice].userInterfaceIdiom != UIUserInterfaceIdiomPad) {
        NSString *raised = @"";
        @try {
            [splitKept addObject:[UISplitViewController new]];
        } @catch (NSException *e) {
            raised = [NSString stringWithFormat:@"%@: %@", e.name, e.reason];
        }
        DPReport(c, "fw.split.phone", YES, nil, DPJStr(raised));
        method_setImplementation(class_getInstanceMethod([UIDevice class], @selector(userInterfaceIdiom)),
                                 imp_implementationWithBlock(^NSInteger(id self) { return UIUserInterfaceIdiomPad; }));
        if ([UITraitCollection class]) {
            UITraitCollection *wide = [UITraitCollection traitCollectionWithTraitsFromCollections:@[
                [UITraitCollection traitCollectionWithHorizontalSizeClass:UIUserInterfaceSizeClassRegular],
                [UITraitCollection traitCollectionWithVerticalSizeClass:UIUserInterfaceSizeClassRegular],
                [UITraitCollection traitCollectionWithUserInterfaceIdiom:UIUserInterfaceIdiomPad],
                [UITraitCollection traitCollectionWithDisplayScale:[UIScreen mainScreen].scale]]];
            [splitKept addObject:wide];
            class_replaceMethod([UISplitViewController class], @selector(traitCollection),
                                imp_implementationWithBlock(^UITraitCollection *(id self) { return wide; }), "@@:");
        }
        @try {
            [splitKept addObject:[UISplitViewController new]];
        } @catch (NSException *e) {
            DPSkip(c, "fw.split", "the class goes by something else than UIDevice's word");
            return;
        }
    }
    splitWindow = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 768, 1024)];
    [splitWindow makeKeyAndVisible];
    DPSplitEar *ear = [DPSplitEar new], *keeps = [DPSplitKeepingEar new], *tabs = [DPSplitEar new];
    [splitKept addObjectsFromArray:@[ear, keeps, tabs]];
    UISplitViewController *split = splitOf(ear), *kept, *alone, *tab;
    __block UISplitViewController *across, *own;
    ear.bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 300, 44)];
    splitSays(c, "fw.split.made", split, ear);
    (void)split.view;
    splitSays(c, "fw.split.loaded", split, ear);
    split.view.frame = CGRectMake(0, 0, 768, 1024);
    [splitWindow addSubview:split.view];
    splitSays(c, "fw.split.added", split, ear);
    [[split.viewControllers[1] view] addSubview:ear.bar];
    DPAfter(c, 1.5, ^{
        splitSays(c, "fw.split.launch", split, ear);
        splitPress(ear);
    });
    DPAfter(c, 3, ^{
        splitSays(c, "fw.split.pressed", split, ear);
        splitPress(ear);
    });
    DPAfter(c, 4.5, ^{
        splitSays(c, "fw.split.again", split, ear);
        if (ear.button)
            [ear.popover presentPopoverFromBarButtonItem:ear.button
                                permittedArrowDirections:UIPopoverArrowDirectionAny
                                                animated:YES];
    });
    DPAfter(c, 6, ^{
        splitSays(c, "fw.split.presented", split, ear);
        [ear.popover dismissPopoverAnimated:YES];
    });
    DPAfter(c, 7.5, ^{
        splitSays(c, "fw.split.dismissed", split, ear);
        split.viewControllers = @[split.viewControllers[0], splitPage(@"Other")];
    });
    DPAfter(c, 8.5, ^{
        splitSays(c, "fw.split.changed", split, ear);
        [split.view removeFromSuperview];
    });
    DPAfter(c, 9.5, ^{
        splitSays(c, "fw.split.gone", split, ear);
    });
    kept = splitOf(keeps);
    alone = splitOf(nil);
    tab = splitOf(tabs);
    tab.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Tab" image:nil tag:0];
    UITabBarController *bar = [UITabBarController new];
    [splitKept addObject:bar];
    bar.viewControllers = @[tab];
    [splitTold removeAllObjects];
    DPAfter(c, 10, ^{
        [splitTold removeAllObjects];
        kept.view.frame = CGRectMake(0, 0, 768, 1024);
        [splitWindow addSubview:kept.view];
    });
    DPAfter(c, 11, ^{
        splitSays(c, "fw.split.kept", kept, keeps);
        [kept.view removeFromSuperview];
        [splitTold removeAllObjects];
        alone.view.frame = CGRectMake(0, 0, 768, 1024);
        [splitWindow addSubview:alone.view];
    });
    DPAfter(c, 12, ^{
        splitSays(c, "fw.split.alone", alone, nil);
        [alone.view removeFromSuperview];
        [splitTold removeAllObjects];
        bar.view.frame = CGRectMake(0, 0, 768, 1024);
        [splitWindow addSubview:bar.view];
    });
    DPAfter(c, 13, ^{
        splitSays(c, "fw.split.tab", tab, tabs);
        [bar.view removeFromSuperview];
        [splitTold removeAllObjects];
        own = [DPSplitOwn new];
        own.viewControllers = @[splitPage(@"First"), splitPage(@"Second")];
        own.delegate = tabs;
        own.view.frame = CGRectMake(0, 0, 768, 1024);
        [splitWindow addSubview:own.view];
    });
    DPAfter(c, 14, ^{
        splitSays(c, "fw.split.own", own, tabs);
        [own.view removeFromSuperview];
        splitBar(UIInterfaceOrientationLandscapeRight);
        across = splitOf(ear);
        ear.bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 300, 44)];
        [[across.viewControllers[1] view] addSubview:ear.bar];
        [splitTold removeAllObjects];
        across.view.frame = CGRectMake(0, 0, 1024, 768);
        [splitWindow addSubview:across.view];
    });
    DPAfter(c, 15, ^{
        splitSays(c, "fw.split.across", across, ear);
        [across.view removeFromSuperview];
        splitBar(UIInterfaceOrientationPortrait);
        ((DPSplitPage *)alone.viewControllers[1]).upright = YES;
        NSMutableString *accepts = [NSMutableString string];
        for (int o = 1; o <= 4; o++)
            if ([alone shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o]) [accepts appendFormat:@"%d", o];
        DPReport(c, "fw.split.accepts", YES, nil, DPJStr(accepts));
        splitWindow.hidden = YES;
    });
}

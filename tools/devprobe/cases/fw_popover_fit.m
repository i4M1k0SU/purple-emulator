// How much of what an iPad app puts into a popover can be seen (device, iPad).
//   fw.popover.wide     a page 540 across and 420 down with a mark in each corner
//   fw.popover.tall     ...300 across and 700 down
//   fw.popover.small    ...200 across and 150 down
//   fw.popover.table    a table 320 across and 900 down
//   fw.popover.bar      a clear page 300 across and 300 down under a bar
//   fw.popover.load     a page that names its size, 540 by 420, in -viewDidLoad
//   fw.popover.appear   ...and in -viewWillAppear:
//   fw.popover.asked    ...and, 200 by 200 before, while it is up
//   fw.popover.pushed   ...and is pushed onto a page of 300 by 300 under a bar
//   fw.popover.again    the wide one, dismissed and presented again
// `size` is the bounds of the content's view, `asked` the popover's content size
// as the app reads it back, `marks` how many of the four marks lie wholly inside
// the content's view and the window's screen. An iPhone raises for the class:
// the questions are for an iPad, or an app that is told it is on one.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *fitWindow;
static UIView *fitGround;
static UIPopoverController *fitPopover;
static NSMutableArray *fitMarks;

static UIViewController *fitPage(CGFloat w, CGFloat h) {
    UIViewController *vc = [UIViewController new];
    UIView *page = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    page.backgroundColor = [UIColor whiteColor];
    fitMarks = [NSMutableArray new];
    for (int i = 0; i < 4; i++) {
        UIView *mark = [[UIView alloc] initWithFrame:CGRectMake(i % 2 ? w - 40 : 0, i / 2 ? h - 40 : 0, 40, 40)];
        mark.backgroundColor = i ? [UIColor blueColor] : [UIColor redColor];
        [page addSubview:mark];
        [fitMarks addObject:mark];
    }
    vc.view = page;
    return vc;
}

static void fitShow(UIViewController *content, CGFloat w, CGFloat h) {
    fitPopover = [[UIPopoverController alloc] initWithContentViewController:content];
    if (w > 0) fitPopover.popoverContentSize = CGSizeMake(w, h);
    [fitPopover presentPopoverFromRect:CGRectMake(380, 60, 10, 10)
                                inView:fitGround
              permittedArrowDirections:UIPopoverArrowDirectionAny
                              animated:NO];
}

// A page that names its size itself, once it is loaded or about to appear.
@interface DPPopoverSizedPage : UIViewController
@property(nonatomic) BOOL late;
@end
@implementation DPPopoverSizedPage
- (void)loadView { self.view = fitPage(540, 420).view; }
- (void)viewDidLoad {
    [super viewDidLoad];
    if (!self.late) self.contentSizeForViewInPopover = CGSizeMake(540, 420);
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (self.late) self.contentSizeForViewInPopover = CGSizeMake(540, 420);
}
@end

static void fitSay(DPCase *c, const char *name) {
    UIView *view = fitPopover.contentViewController.view;
    int seen = 0;
    for (UIView *mark in fitMarks) {
        const CGRect at = [mark convertRect:mark.bounds toView:view];
        if (view.window && CGRectContainsRect(CGRectInset(view.bounds, -1, -1), at)) seen++;
    }
    const CGSize size = view.bounds.size, asked = fitPopover.popoverContentSize;
    DPReport(c, name, YES, nil,
             DPJObject(@"size", DPJStr([NSString stringWithFormat:@"%.0fx%.0f", size.width, size.height]),
                       @"asked", DPJStr([NSString stringWithFormat:@"%.0fx%.0f", asked.width, asked.height]),
                       @"marks", DPJStr([NSString stringWithFormat:@"%d", seen]), nil));
}

DP_CASE(fw_popover_fit, device) {
    if ([UIDevice currentDevice].userInterfaceIdiom != UIUserInterfaceIdiomPad) {
        DPSkip(c, "fw.popover.wide", "not told it is an iPad");
        return;
    }
    fitWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *root = [UIViewController new];
    root.view = fitGround = [[UIView alloc] initWithFrame:fitWindow.bounds];
    fitGround.backgroundColor = [UIColor grayColor];
    fitWindow.rootViewController = root;
    [fitWindow makeKeyAndVisible];
    UIViewController *wide = fitPage(540, 420);
    NSMutableArray *wideMarks = fitMarks;
    DPAfter(c, 1, ^{ fitShow(wide, 540, 420); });
    DPAfter(c, 2.5, ^{
        fitSay(c, "fw.popover.wide");
        [fitPopover dismissPopoverAnimated:NO];
    });
    DPAfter(c, 3.5, ^{ fitShow(fitPage(300, 700), 300, 700); });
    DPAfter(c, 5, ^{
        fitSay(c, "fw.popover.tall");
        [fitPopover dismissPopoverAnimated:NO];
    });
    DPAfter(c, 6, ^{ fitShow(fitPage(200, 150), 200, 150); });
    DPAfter(c, 7.5, ^{
        fitSay(c, "fw.popover.small");
        [fitPopover dismissPopoverAnimated:NO];
    });
    DPAfter(c, 8.5, ^{
        fitMarks = nil;
        fitShow([UITableViewController new], 320, 900);
    });
    DPAfter(c, 10, ^{
        fitSay(c, "fw.popover.table");
        [fitPopover dismissPopoverAnimated:NO];
    });
    DPAfter(c, 11, ^{
        UIViewController *page = fitPage(300, 300);
        page.view.backgroundColor = [UIColor clearColor];
        page.title = @"page";
        fitShow([[UINavigationController alloc] initWithRootViewController:page], 300, 344);
    });
    DPAfter(c, 12.5, ^{
        fitSay(c, "fw.popover.bar");
        [fitPopover dismissPopoverAnimated:NO];
    });
    __block UIViewController *top = nil;
    DPAfter(c, 13.5, ^{ fitShow([DPPopoverSizedPage new], 0, 0); });
    DPAfter(c, 15, ^{
        fitSay(c, "fw.popover.load");
        [fitPopover dismissPopoverAnimated:NO];
    });
    DPAfter(c, 16, ^{
        DPPopoverSizedPage *page = [DPPopoverSizedPage new];
        page.late = YES;
        fitShow(page, 0, 0);
    });
    DPAfter(c, 17.5, ^{
        fitSay(c, "fw.popover.appear");
        fitPopover.contentViewController.contentSizeForViewInPopover = CGSizeMake(200, 200);
    });
    DPAfter(c, 19, ^{ fitPopover.contentViewController.contentSizeForViewInPopover = CGSizeMake(540, 420); });
    DPAfter(c, 20.5, ^{
        fitSay(c, "fw.popover.asked");
        [fitPopover dismissPopoverAnimated:NO];
    });
    DPAfter(c, 21.5, ^{
        top = fitPage(300, 300);
        top.contentSizeForViewInPopover = CGSizeMake(300, 300);
        fitShow([[UINavigationController alloc] initWithRootViewController:top], 0, 0);
    });
    DPAfter(c, 23, ^{ [top.navigationController pushViewController:[DPPopoverSizedPage new] animated:NO]; });
    DPAfter(c, 24.5, ^{
        fitSay(c, "fw.popover.pushed");
        [fitPopover dismissPopoverAnimated:NO];
    });
    DPAfter(c, 25.5, ^{
        fitMarks = wideMarks;
        fitShow(wide, 540, 420);
    });
    DPAfter(c, 27, ^{
        fitSay(c, "fw.popover.again");
        [fitPopover dismissPopoverAnimated:NO];
        fitWindow.hidden = YES;
    });
}

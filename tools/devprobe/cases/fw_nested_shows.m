// What a navigation controller says of its pages while its view is in another
// controller's, put there by hand and no child (device). A library that keeps
// such a one in a page of its own places its frame when it is told that a page
// was shown.
//
//   fw.nested.shows.before   the holder's view is put into the window with the
//                            navigation controller's in it already
//   fw.nested.shows.after    ...and is in the window as that one goes in
//   fw.nested.shows.hand     as before, and the app sends the navigation
//                            controller -viewWillAppear: and -viewDidAppear: by
//                            hand first, then gives its view another size
//   fw.nested.shows.later    as before, and one more page is pushed a second later
//   fw.nested.shows.again    as before, and its view is taken out a second later and
//                            put in once more
// Each is what was heard in order: nav.* its own four, page.* its page's, and
// "will show" and "did show" its delegate's, with the size its view had then.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *showsHeard;
static UINavigationController *showsNav;

static void heardShow(NSString *what) {
    const CGSize s = showsNav.view.bounds.size;
    [showsHeard addObject:[NSString stringWithFormat:@"%@ %gx%g", what, s.width, s.height]];
}

@interface FWShowsNav : UINavigationController <UINavigationControllerDelegate>
@end
@implementation FWShowsNav
#define FW_SHOWS(name)                       \
    -(void)name : (BOOL)animated {           \
        [showsHeard addObject:@"nav." #name]; \
        [super name:animated];               \
    }
FW_SHOWS(viewWillAppear)
FW_SHOWS(viewDidAppear)
FW_SHOWS(viewWillDisappear)
FW_SHOWS(viewDidDisappear)
- (void)navigationController:(UINavigationController *)nav
      willShowViewController:(UIViewController *)page
                    animated:(BOOL)animated {
    heardShow([@"will show " stringByAppendingString:page.title]);
}
- (void)navigationController:(UINavigationController *)nav
       didShowViewController:(UIViewController *)page
                    animated:(BOOL)animated {
    heardShow([@"did show " stringByAppendingString:page.title]);
}
@end

@interface FWShowsPage : UIViewController
@end
@implementation FWShowsPage
#undef FW_SHOWS
#define FW_SHOWS(name)                                                                \
    -(void)name : (BOOL)animated {                                                    \
        [showsHeard addObject:[self.title stringByAppendingString:@"." #name]];       \
        [super name:animated];                                                        \
    }
FW_SHOWS(viewWillAppear)
FW_SHOWS(viewDidAppear)
@end

static UIViewController *showsPage(NSString *title) {
    UIViewController *const p = [[FWShowsPage alloc] init];
    p.title = title;
    return p;
}

static void shows(DPCase *c, const char *name, void (^place)(UIViewController *holder, UIWindow *w)) {
    static NSMutableArray *kept;
    if (!kept) kept = [NSMutableArray array];
    showsHeard = [NSMutableArray array];
    FWShowsNav *const nav = [[FWShowsNav alloc] initWithRootViewController:showsPage(@"page")];
    nav.delegate = nav;
    showsNav = nav;
    UIViewController *const holder = [[UIViewController alloc] init];
    UIWindow *const w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    holder.view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    [kept addObjectsFromArray:@[ nav, holder, w ]];
    place(holder, w);
    [showsHeard addObject:@"|"];
    DPAfter(c, 1.5, ^{
        if (!strcmp(name, "fw.nested.shows.later")) {
            [showsHeard addObject:@"|"];
            [nav pushViewController:showsPage(@"next") animated:NO];
        }
        if (!strcmp(name, "fw.nested.shows.again")) {
            [showsHeard addObject:@"|"];
            [nav.view removeFromSuperview];
            [showsHeard addObject:@"out"];
            [holder.view addSubview:nav.view];
        }
        DPAfter(c, 1, ^{
            NSMutableArray *const row = [NSMutableArray array];
            for (NSString *s in showsHeard) [row addObject:DPJStr(s)];
            DPReport(c, name, YES, nil, DPJArray(row));
            w.hidden = YES;
        });
    });
}

DP_CASE(fw_nested_shows_before, device) {
    shows(c, "fw.nested.shows.before", ^(UIViewController *holder, UIWindow *w) {
        showsNav.view.frame = holder.view.bounds;
        [holder.view addSubview:showsNav.view];
        [w addSubview:holder.view];
        w.hidden = NO;
    });
}
DP_CASE(fw_nested_shows_after, device) {
    shows(c, "fw.nested.shows.after", ^(UIViewController *holder, UIWindow *w) {
        [w addSubview:holder.view];
        w.hidden = NO;
        [showsHeard addObject:@"in"];
        [holder.view addSubview:showsNav.view];
    });
}
DP_CASE(fw_nested_shows_hand, device) {
    shows(c, "fw.nested.shows.hand", ^(UIViewController *holder, UIWindow *w) {
        [showsNav viewWillAppear:NO];
        [holder.view addSubview:showsNav.view];
        [showsNav viewDidAppear:NO];
        [showsHeard addObject:@"by hand"];
        showsNav.view.frame = CGRectMake(0, 0, 320, 420);
        [w addSubview:holder.view];
        w.hidden = NO;
        [showsHeard addObject:@"in"];
        showsNav.view.frame = CGRectMake(0, 0, 300, 260);
    });
}
DP_CASE(fw_nested_shows_later, device) {
    shows(c, "fw.nested.shows.later", ^(UIViewController *holder, UIWindow *w) {
        [holder.view addSubview:showsNav.view];
        [w addSubview:holder.view];
        w.hidden = NO;
    });
}
DP_CASE(fw_nested_shows_again, device) {
    shows(c, "fw.nested.shows.again", ^(UIViewController *holder, UIWindow *w) {
        [holder.view addSubview:showsNav.view];
        [w addSubview:holder.view];
        w.hidden = NO;
    });
}

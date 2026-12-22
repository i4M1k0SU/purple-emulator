// Geometry asked before there is any window, in
// -application:didFinishLaunchingWithOptions:, as a game of the era asked it.
//
// A frame is returned through objc_msgSend_stret into a fence: a CGRect is
// sixteen bytes in the guest and thirty-two on the host.

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "devprobe.h"

static void reportRect(DPCase *c, const char *name, id object, SEL selector, NSString *more, NSString *moreValue) {
    DPFence f;
    CGRect *slot = DPFenceArm(&f);
    ((void (*)(CGRect *, id, SEL))objc_msgSend_stret)(slot, object, selector);
    CGRect r = *slot;
    DPReport(c, name, YES, DPFenceHex(&f, sizeof(CGRect)),
             more ? DPJObject(@"rect", DPJRect(r), more, moreValue, nil) : DPJObject(@"rect", DPJRect(r), nil));
}

DP_LAUNCH_CASE(screen_before_any_window, behaviour) {
    UIScreen *s = [UIScreen mainScreen];
    reportRect(c, "UIScreen.mainScreen.bounds", s, @selector(bounds), @"scale", DPJDouble(s.scale));
    reportRect(c, "UIScreen.mainScreen.applicationFrame", s, @selector(applicationFrame), nil, nil);
}

DP_LAUNCH_CASE(table_controller_view_before_any_window, behaviour) {
    UITableViewController *t = [[UITableViewController alloc] initWithStyle:UITableViewStylePlain];
    UIView *v = t.view;
    reportRect(c, "UITableViewController.initWithStyle:plain.view.frame", v, @selector(frame),
               @"autoresizingMask", DPJUInt(v.autoresizingMask));
}

DP_LAUNCH_CASE(controller_view_before_any_window, behaviour) {
    UIViewController *vc = [[UIViewController alloc] init];
    UIView *v = vc.view;
    reportRect(c, "UIViewController.init.view.frame", v, @selector(frame),
               @"autoresizingMask", DPJUInt(v.autoresizingMask));
}

// The same table asked through -tableView, grouped, rather than -view.
DP_LAUNCH_CASE(table_controller_table_before_any_window, behaviour) {
    UITableViewController *t = [[UITableViewController alloc] initWithStyle:UITableViewStyleGrouped];
    UITableView *v = t.tableView;
    reportRect(c, "UITableViewController.initWithStyle:grouped.tableView.frame", v, @selector(frame),
               @"autoresizingMask", DPJUInt(v.autoresizingMask));
}

// A subclass of the app's own with no -loadView, and one whose -loadView
// calls super, beside the framework's own class: whatever the system does
// for the class it made, it does for these through the same -loadView.
@interface DPTableSubclass : UITableViewController
@end

@implementation DPTableSubclass
@end

@interface DPTableSubclassWithItsOwnLoadView : UITableViewController
@end

@implementation DPTableSubclassWithItsOwnLoadView
- (void)loadView {
    [super loadView];
}
@end

DP_LAUNCH_CASE(table_subclass_view_before_any_window, behaviour) {
    UITableViewController *t = [[DPTableSubclass alloc] initWithStyle:UITableViewStylePlain];
    UIView *v = t.view;
    reportRect(c, "UITableViewController.subclass.initWithStyle:plain.view.frame", v, @selector(frame),
               @"autoresizingMask", DPJUInt(v.autoresizingMask));
}

DP_LAUNCH_CASE(table_subclass_with_its_own_loadview_before_any_window, behaviour) {
    UITableViewController *t = [[DPTableSubclassWithItsOwnLoadView alloc] initWithStyle:UITableViewStylePlain];
    UIView *v = t.view;
    reportRect(c, "UITableViewController.subclassWithItsOwnLoadView.initWithStyle:plain.view.frame", v,
               @selector(frame), @"autoresizingMask", DPJUInt(v.autoresizingMask));
}

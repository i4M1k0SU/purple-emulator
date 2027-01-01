// Which classes of UIKit have a method of their own, and which take it from a class above.
//
//   fw.own.<class>          the selectors it has of its own
//
// An app that replaces a method of a framework class asks for it by that class
// (class_getInstanceMethod) and sets its implementation. Where the class takes the method from one
// above, it is that one's that is changed, for every class below it.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "fw_common.h"
#import "runner.h"

static BOOL ownsIt(Class cls, SEL sel) {
    unsigned n = 0;
    BOOL own = NO;
    Method *const list = class_copyMethodList(cls, &n);
    for (unsigned i = 0; i < n && !own; ++i) own = method_getName(list[i]) == sel;
    free(list);
    return own;
}

DP_CASE(fw_own_methods, device) {
    NSArray *const classes = @[
        @"UINavigationBar", @"UIToolbar", @"UITabBar", @"UISearchBar", @"UILabel", @"UIButton", @"UITextField",
        @"UITextView", @"UIImageView", @"UIScrollView", @"UITableView", @"UITableViewCell", @"UIWindow", @"UIControl",
        @"UISlider", @"UISwitch", @"UIProgressView", @"UIPageControl", @"UISegmentedControl", @"UIPickerView",
        @"UIActivityIndicatorView", @"UIWebView", @"UINavigationController", @"UITabBarController",
        @"UITableViewController", @"UIView", @"UIViewController"
    ];
    NSArray *const names = @[
        @"drawRect:", @"layoutSubviews", @"setFrame:", @"setBounds:", @"setNeedsDisplay", @"sizeThatFits:",
        @"hitTest:withEvent:", @"pointInside:withEvent:", @"touchesBegan:withEvent:", @"touchesMoved:withEvent:",
        @"touchesEnded:withEvent:", @"didMoveToSuperview", @"willMoveToWindow:", @"didMoveToWindow", @"addSubview:",
        @"insertSubview:atIndex:", @"sendSubviewToBack:", @"setBackgroundColor:", @"drawLayer:inContext:",
        @"initWithFrame:", @"initWithCoder:", @"viewDidLoad", @"viewWillAppear:", @"viewDidAppear:",
        @"viewWillDisappear:", @"shouldAutorotateToInterfaceOrientation:", @"supportedInterfaceOrientations",
        @"shouldAutorotate", @"presentViewController:animated:completion:", @"presentModalViewController:animated:",
        @"dealloc"
    ];
    for (NSString *name in classes) {
        Class const cls = NSClassFromString(name);
        NSMutableArray *const own = [NSMutableArray array];
        for (NSString *s in names)
            if (cls && ownsIt(cls, NSSelectorFromString(s))) [own addObject:s];
        NSString *const as = [@"fw.own." stringByAppendingString:name];
        DPReport(c, as.UTF8String, YES, nil, FWJStrs(own));
    }
}

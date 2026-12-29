// The two sizes a controller has for a popover, and how one answers for the
// other (device).
//   fw.contentsize.<controller>.<how>   `old` is contentSizeForViewInPopover,
//                                       `new` preferredContentSize: `made` as it
//                                       is made, `old` with the older set to 540
//                                       by 420, `new` with the newer then set to
//                                       200 by 150, `child` with the older of the
//                                       page it holds set to 310 by 270
// `told` counts what the controller's parent, where it has one, was told of.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSString *sizesOf(UIViewController *vc) {
    const CGSize old = vc.contentSizeForViewInPopover, now = vc.preferredContentSize;
    return [NSString stringWithFormat:@"old %.0fx%.0f new %.0fx%.0f", old.width, old.height, now.width, now.height];
}

@interface DPToldOfSizes : UIViewController
@property(nonatomic) int told;
@end
@implementation DPToldOfSizes
- (void)preferredContentSizeDidChangeForChildContentContainer:(id<UIContentContainer>)container {
    self.told++;
    [super preferredContentSizeDidChangeForChildContentContainer:container];
}
@end

static void sizesSay(DPCase *c, NSString *who, NSString *how, UIViewController *vc, DPToldOfSizes *parent) {
    DPReport(c, [NSString stringWithFormat:@"fw.contentsize.%@.%@", who, how].UTF8String, YES, nil,
             DPJStr([NSString stringWithFormat:@"%@ told %d", sizesOf(vc), parent.told]));
    parent.told = 0;
}

DP_CASE(fw_content_size, device) {
    for (int kind = 0; kind < 4; kind++) {
        NSString *who = @[ @"plain", @"navigation", @"tabs", @"table" ][kind];
        UIViewController *page = [UIViewController new], *vc = page;
        if (kind == 1) vc = [[UINavigationController alloc] initWithRootViewController:page];
        if (kind == 2) {
            vc = [UITabBarController new];
            [(UITabBarController *)vc setViewControllers:@[ page ]];
        }
        if (kind == 3) vc = [UITableViewController new];
        DPToldOfSizes *parent = [DPToldOfSizes new];
        [parent addChildViewController:vc];
        [parent.view addSubview:vc.view];
        [vc didMoveToParentViewController:parent];
        parent.told = 0;
        sizesSay(c, who, @"made", vc, parent);
        if (kind == 1 || kind == 2) {
            page.contentSizeForViewInPopover = CGSizeMake(310, 270);
            sizesSay(c, who, @"child", vc, parent);
        }
        vc.contentSizeForViewInPopover = CGSizeMake(540, 420);
        sizesSay(c, who, @"old", vc, parent);
        vc.preferredContentSize = CGSizeMake(200, 150);
        sizesSay(c, who, @"new", vc, parent);
        vc.contentSizeForViewInPopover = CGSizeMake(330, 340);
        sizesSay(c, who, @"old again", vc, parent);
    }
}

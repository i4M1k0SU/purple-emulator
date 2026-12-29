// A controller whose parent the app says itself, by key-value coding, and whose
// view it then puts into another controller's (device). An app of before
// iPhone OS 5 had no -addChildViewController:, and some said the parent this way
// so that -parentViewController and -navigationController answered in the pages
// they laid by hand.
//
//   fw.parentkey.set         what -parentViewController answers once it is set by
//                            its key, and what came of setting it
//   fw.parentkey.<where>     the view put into a view, and what came of that:
//     its         of the controller said to be the parent
//     other       of another controller, whose view is in the window
//     window      the window itself
//     none        of that other controller, with no parent said
//     added       of that other controller, by one that -addChildViewController:
//                 gave another parent (from iOS 5)
//     shown       of that other controller, by one that is presented by another
//     held        ...in a plain view, which is what is put in
//     root        by a controller with that parent, made the window's root
//     deep        of the page of a navigation controller, which is said to be the
//                 parent, before that one's own view goes into the window
//     presented   ...and before that one is presented
//     far         of that other controller, by one whose parent is said to be a
//                 navigation controller elsewhere in the window
//     own         ...by one whose class answers -parentViewController itself with
//                 that navigation controller (a build for an SDK before 6.0 only:
//                 iOS 9 looks for the parent for ever in one of 9.0)
// Each says whether the view is in where it was put, the exception, what the page
// was told by the time the call was back and, after the bar, within a second, and
// then as the view is taken out again. The last two say too which navigation
// controller the page has, what presents and is presented as the page sees it, and
// whether a page that dismisses itself takes the presented one away. `far` and
// `own` say after the first two who presents a controller the page presents, that
// it goes when the page dismisses it, and that the page is in the window still.

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "fw_common.h"

static UIWindow *s_parentkey_window;
static NSMutableString *s_parentkey_told;

@interface FWParentPage : UIViewController
@end
@implementation FWParentPage
#define FW_PARENT_HEARS(message, word)                              \
    -(void)message : (BOOL)animated {                               \
        [super message:animated];                                   \
        [s_parentkey_told appendFormat:@"%@ ", word];               \
    }
FW_PARENT_HEARS(viewWillAppear, @"will")
FW_PARENT_HEARS(viewDidAppear, @"did")
FW_PARENT_HEARS(viewWillDisappear, @"willGo")
FW_PARENT_HEARS(viewDidDisappear, @"gone")
@end

// As an app's page had it that kept its parent itself.
@interface FWOwnParentPage : FWParentPage
@property(nonatomic, assign) UIViewController *kept;
@end
@implementation FWOwnParentPage
- (UIViewController *)parentViewController {
    return self.kept;
}
@end

static NSString *fwRaised(void (^work)(void)) {
    @try {
        work();
    } @catch (NSException *e) {
        NSString *const reason = e.reason ?: @"";
        NSRange at = [reason rangeOfString:@"<"];
        return [NSString stringWithFormat:@"%@: %@", e.name,
                                          at.length ? [reason substringToIndex:at.location] : reason];
    }
    return @"";
}

static NSString *fwParent(UIViewController *c, UIViewController *a, UIViewController *b) {
    UIViewController *const p = c.parentViewController;
    return !p ? @"none" : p == a ? @"the root" : p == b ? @"the other" : NSStringFromClass([p class]);
}

DP_CASE(fw_parent_key, device) {
    s_parentkey_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *const root = [UIViewController new], *const other = [UIViewController new];
    [s_parentkey_window addSubview:root.view];
    [s_parentkey_window makeKeyAndVisible];

    UIViewController *const page = [UIViewController new];
    NSString *raised = fwRaised(^{ [page setValue:other forKey:@"parentViewController"]; });
    DPReport(c, "fw.parentkey.set", YES, nil,
             DPJObject(@"raised", DPJStr(raised), @"parent", DPJStr(fwParent(page, root, other)), nil));

    NSArray *const ways = @[ @"its", @"other", @"window", @"none", @"added", @"held", @"far", @"own", @"deep",
                             @"presented", @"shown", @"root" ];
    [ways enumerateObjectsUsingBlock:^(NSString *where, NSUInteger i, BOOL *stop) {
        if ([where isEqual:@"added"] && ![other respondsToSelector:@selector(addChildViewController:)]) return;
        const BOOL own = [where isEqual:@"own"], far = own || [where isEqual:@"far"];
        uint32_t (*const sdk)(void) = (uint32_t(*)(void))DPSym("dyld_get_program_sdk_version");
        if (own && sdk && sdk() >= 0x60000) return;
        FWParentPage *const p = own ? [FWOwnParentPage new] : [FWParentPage new];
        __block NSString *before = @"", *came = @"";
        __block UIView *into = nil, *put = nil;
        UIViewController *const holder = [UIViewController new];
        UINavigationController *const nav = [[UINavigationController alloc] initWithRootViewController:holder];
        const BOOL in_nav = [where isEqual:@"deep"] || [where isEqual:@"presented"];
        DPAfter(c, 1.5 * i + 0.2, ^{
            s_parentkey_told = [NSMutableString new];
            if ([where isEqual:@"added"]) {
                [other addChildViewController:p];
            } else if ([where isEqual:@"shown"]) {
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(root, @selector(presentModalViewController:animated:), p, NO);
            } else if (own) {
                ((FWOwnParentPage *)p).kept = nav;
            } else if (![where isEqual:@"none"]) {
                before = fwRaised(^{ [p setValue:in_nav || far ? nav : other forKey:@"parentViewController"]; });
            }
            if (far) [s_parentkey_window insertSubview:nav.view atIndex:0];
            [s_parentkey_told setString:@""];
            into = [where isEqual:@"its"] ? other.view
                 : [where isEqual:@"window"] || [where isEqual:@"root"] ? (UIView *)s_parentkey_window : root.view;
            put = p.view;
            if ([where isEqual:@"held"]) {
                put = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 50, 50)];
                [put addSubview:p.view];
            }
            if (in_nav) {
                into = holder.view;
                [into addSubview:put];
            }
            came = fwRaised(^{
                if ([where isEqual:@"deep"]) [root.view addSubview:nav.view];
                else if (in_nav)
                    ((void (*)(id, SEL, id, BOOL))objc_msgSend)(root, @selector(presentModalViewController:animated:), nav, NO);
                else if ([where isEqual:@"root"]) s_parentkey_window.rootViewController = p;
                else [into insertSubview:put atIndex:0];
            });
            [s_parentkey_told appendString:@"| "];
        });
        UIViewController *const over = [UIViewController new];
        NSMutableArray *const sees = [NSMutableArray array];
        if (far) {
            DPAfter(c, 1.5 * i + 0.5, ^{
                if (came.length) return;
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(p, @selector(presentModalViewController:animated:), over, NO);
            });
            DPAfter(c, 1.5 * i + 0.8, ^{
                if (came.length) return;
                UIViewController *const by = over.presentingViewController;
                [sees addObject:DPJStr(!by ? @"none" : by == root ? @"the root" : by == nav ? @"its navigation" : by == p ? @"the page" : @"another")];
                ((void (*)(id, SEL, BOOL))objc_msgSend)(p, @selector(dismissModalViewControllerAnimated:), NO);
            });
        }
        DPAfter(c, 1.5 * i + 1.2, ^{
            const BOOL in = [put isDescendantOfView:into];
            NSString *const parent = p.parentViewController == nav ? @"its navigation" : fwParent(p, root, other);
            if (far && !came.length) {
                [sees insertObject:DPJBool(p.view.window != nil) atIndex:0];
                [sees insertObject:DPJBool(p.navigationController == nav) atIndex:1];
                [sees addObject:DPJBool(!over.presentingViewController && !over.view.window)];
            }
            if (in_nav) {
                [sees addObject:DPJBool(p.view.window != nil)];
                [sees addObject:DPJBool(p.navigationController == nav)];
                for (NSString *key in @[ @"modalViewController", @"presentedViewController", @"presentingViewController" ]) {
                    UIViewController *const o = [p valueForKey:key];
                    [sees addObject:DPJStr(!o ? @"none" : o == root ? @"the root" : o == nav ? @"its navigation" : @"another")];
                }
                ((void (*)(id, SEL, BOOL))objc_msgSend)(p, @selector(dismissModalViewControllerAnimated:), NO);
                [sees addObject:DPJBool(root.presentedViewController == nil)];
            }
            [s_parentkey_told appendString:@"out "];
            if ([where isEqual:@"shown"])
                ((void (*)(id, SEL, BOOL))objc_msgSend)(root, @selector(dismissModalViewControllerAnimated:), NO);
            if ([where isEqual:@"root"]) s_parentkey_window.rootViewController = nil;
            [put removeFromSuperview];
            [nav.view removeFromSuperview];
            if (own) ((FWOwnParentPage *)p).kept = nil;
            if (root.presentedViewController)
                ((void (*)(id, SEL, BOOL))objc_msgSend)(root, @selector(dismissModalViewControllerAnimated:), NO);
            DPReport(c, [[@"fw.parentkey." stringByAppendingString:where] UTF8String], YES, nil,
                     DPJObject(@"set", DPJStr(before), @"raised", DPJStr(came), @"in", DPJBool(in), @"parent",
                               DPJStr(parent), @"told", DPJStr(s_parentkey_told), sees.count ? @"sees" : nil,
                               [NSString stringWithFormat:@"[%@]", [sees componentsJoinedByString:@","]], nil));
        });
    }];
    DPAfter(c, 1.5 * ways.count + 0.4, ^{
        s_parentkey_window.hidden = YES;
        s_parentkey_window = nil;
    });
}

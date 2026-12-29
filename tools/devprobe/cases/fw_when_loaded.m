// When UIKit's containers load their pages' views (device).
//   fw.whenloaded.<container>.<how>
//     container: tabs (a tab bar controller of two pages), tabnav (of two
//                navigation controllers of one page), nav.set and nav.push (a
//                navigation controller given its page either way), navs (a
//                subclass of a navigation controller's, as a tab, that pushes
//                its page in its own -viewDidLoad)
//     how:       unloaded (the container's view was not asked for before it was
//                given its pages), loaded (it was, and is in no window), inview
//                (it is in a view that is in no window), shown (it is in a window)
//     and, for the tabs, .chosen: the second tab is chosen on the next line
//   fw.whenloaded.tabs.<then>, of one tab bar controller of pages a and b
//     twice      given a and b, and then c and d before it was ever on screen
//     others     ...on screen, given c and d
//     among      ...given d and c, c being the chosen one
//     archived   read back from an archive of two pages, unchosen
//     archivedChosen  ...of one whose second page was chosen
//     replaced   given a and b, b chosen, then c and d, all off screen
//     none       on screen, given none, and then a and b again
//   "given" is what was loaded by the time the pages were handed over, "chosen"
//   by the time the second tab was chosen, "added" by the time the container's
//   view had been put in the window, "laid" by the time that had been laid out,
//   and "later" is what came afterwards. A page says its name as its view is
//   loaded, and its name and a "+" as that is about to appear. "which" is the
//   tab the controller calls chosen once it has its pages. The answers go by the
//   SDK the app is linked against.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *whenTold;

@interface DPWhen : UIViewController
@property (nonatomic, copy) NSString *who;
@end
@implementation DPWhen
- (void)viewDidLoad {
    [super viewDidLoad];
    [whenTold addObject:self.who];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [whenTold addObject:[self.who stringByAppendingString:@"+"]];
}
@end

static DPWhen *when(NSString *who);

@interface DPWhen (Archived)
@end
@implementation DPWhen (Archived)
- (void)encodeWithCoder:(NSCoder *)coder {
    [super encodeWithCoder:coder];
    [coder encodeObject:self.who forKey:@"DPWho"];
}
- (id)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) self.who = [coder decodeObjectForKey:@"DPWho"];
    return self;
}
@end

static DPWhen *when(NSString *who) {
    DPWhen *vc = [DPWhen new];
    vc.who = who;
    return vc;
}

@interface DPWhenBar : UINavigationController
@property (nonatomic, copy) NSString *who;
@end
@implementation DPWhenBar
- (void)viewDidLoad {
    [super viewDidLoad];
    [whenTold addObject:self.who];
    [self pushViewController:when([self.who lowercaseString]) animated:NO];
}
@end

static NSString *said(void) {
    NSString *s = [whenTold componentsJoinedByString:@" "];
    [whenTold removeAllObjects];
    return s;
}

static NSArray *whenPages(NSString *container) {
    if ([container isEqualToString:@"tabs"]) return @[when(@"a"), when(@"b")];
    if ([container isEqualToString:@"tabnav"])
        return @[[[UINavigationController alloc] initWithRootViewController:when(@"a")],
                 [[UINavigationController alloc] initWithRootViewController:when(@"b")]];
    if ([container isEqualToString:@"navs"]) {
        DPWhenBar *a = [DPWhenBar new], *b = [DPWhenBar new];
        a.who = @"A";
        b.who = @"B";
        return @[a, b];
    }
    return @[when(@"a")];
}

DP_CASE(fw_when_loaded, device) {
    static UIWindow *w;
    static NSMutableArray *kept;
    whenTold = [NSMutableArray new];
    kept = [NSMutableArray new];
    w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    [w makeKeyAndVisible];
    double at = 0.5;
    for (NSString *what in @[@"tabs", @"tabnav", @"navs", @"tabs.chosen", @"tabnav.chosen", @"navs.chosen", @"nav.set",
                             @"nav.push"])
        for (NSString *how in @[@"unloaded", @"loaded", @"inview", @"shown"]) {
            BOOL const tabbed = ![what hasPrefix:@"nav."], choose = [what hasSuffix:@".chosen"];
            NSString *container = tabbed ? [[what componentsSeparatedByString:@"."] objectAtIndex:0] : what;
            __block NSString *given = nil, *chosen = nil, *added = nil, *laid = nil, *which = nil;
            __block UIViewController *holder = nil;
            DPAfter(c, at, ^{
                holder = tabbed ? [UITabBarController new] : [UINavigationController new];
                [kept addObject:holder];
                UIView *plain = [[UIView alloc] initWithFrame:w.bounds];
                [kept addObject:plain];
                if (![how isEqualToString:@"unloaded"]) holder.view.tag = 1;
                if ([how isEqualToString:@"inview"]) [plain addSubview:holder.view];
                if ([how isEqualToString:@"shown"]) [w addSubview:holder.view];
                [whenTold removeAllObjects];
                NSArray *pages = whenPages(container);
                if (tabbed) [(UITabBarController *)holder setViewControllers:pages];
                else if ([container isEqualToString:@"nav.set"])
                    [(UINavigationController *)holder setViewControllers:pages];
                else [(UINavigationController *)holder pushViewController:pages[0] animated:NO];
                given = said();
                if (tabbed) {
                    UITabBarController *tabs = (UITabBarController *)holder;
                    which = [NSString stringWithFormat:@"%d %d", tabs.selectedIndex == NSNotFound ? -1 : (int)tabs.selectedIndex,
                                                       tabs.selectedViewController == pages[0]];
                    if (choose) tabs.selectedIndex = 1;
                    chosen = said();
                }
                if ([how isEqualToString:@"inview"]) [w addSubview:plain];
                else if (![how isEqualToString:@"shown"]) [w addSubview:holder.view];
                added = said();
                [w layoutIfNeeded];
                laid = said();
            });
            DPAfter(c, at + 0.6, ^{
                NSString *name = [NSString stringWithFormat:@"fw.whenloaded.%@.%@", what, how];
                DPReport(c, [name UTF8String], YES, nil,
                         DPJObject(@"given", DPJStr(given), @"chosen", DPJStr(chosen ?: @"-"), @"added",
                                   DPJStr(added), @"laid", DPJStr(laid), @"later", DPJStr(said()), @"which",
                                   DPJStr(which ?: @"-"), nil));
                for (UIView *v in [w.subviews copy]) [v removeFromSuperview];
                [whenTold removeAllObjects];
            });
            at += 0.8;
        }
    __block UITabBarController *tabs = nil;
    __block NSArray *first = nil, *second = nil;
    __block NSString *given = nil;
    NSString *(^now)(void) = ^{
        return [NSString stringWithFormat:@"%@ [%d]", said(),
                                          tabs.selectedIndex == NSNotFound ? -1 : (int)tabs.selectedIndex];
    };
    void (^tell)(const char *) = ^(const char *name) {
        DPReport(c, name, YES, nil, DPJObject(@"given", DPJStr(given), @"later", DPJStr(now()), nil));
    };
    DPAfter(c, at, ^{
        tabs = [UITabBarController new];
        [kept addObject:tabs];
        first = @[when(@"a"), when(@"b")];
        second = @[when(@"c"), when(@"d")];
        tabs.viewControllers = first;
        NSString *once = now();
        tabs.viewControllers = second;
        given = [NSString stringWithFormat:@"%@, %@", once, now()];
        [w addSubview:tabs.view];
    });
    DPAfter(c, at + 0.6, ^{
        tell("fw.whenloaded.tabs.twice");
        tabs.viewControllers = first;
        given = now();
    });
    DPAfter(c, at + 1.2, ^{
        tell("fw.whenloaded.tabs.others");
        tabs.selectedIndex = 1;
        [whenTold removeAllObjects];
        tabs.viewControllers = @[second[0], first[1]];
        given = now();
    });
    for (int chosen = 0; chosen < 2; ++chosen) {
        DPAfter(c, at + 1.8 + 0.6 * chosen, ^{
            tell(chosen ? "fw.whenloaded.tabs.archived" : "fw.whenloaded.tabs.among");
            [tabs.view removeFromSuperview];
            UITabBarController *made = [UITabBarController new];
            made.viewControllers = @[when(@"a"), when(@"b")];
            if (chosen) made.selectedIndex = 1;
            NSData *data = [NSKeyedArchiver archivedDataWithRootObject:made];
            [whenTold removeAllObjects];
            tabs = [NSKeyedUnarchiver unarchiveObjectWithData:data];
            [kept addObject:tabs];
            given = now();
            [w addSubview:tabs.view];
        });
    }
    DPAfter(c, at + 3, ^{
        tell("fw.whenloaded.tabs.archivedChosen");
        [tabs.view removeFromSuperview];
        tabs = [UITabBarController new];
        [kept addObject:tabs];
        tabs.viewControllers = @[when(@"a"), when(@"b")];
        tabs.selectedIndex = 1;
        NSString *once = now();
        tabs.viewControllers = @[when(@"c"), when(@"d")];
        given = [NSString stringWithFormat:@"%@, %@", once, now()];
        [w addSubview:tabs.view];
    });
    DPAfter(c, at + 3.6, ^{
        tell("fw.whenloaded.tabs.replaced");
        tabs.viewControllers = @[];
        NSString *once = now();
        tabs.viewControllers = @[when(@"e"), when(@"f")];
        given = [NSString stringWithFormat:@"%@, %@", once, now()];
    });
    DPAfter(c, at + 4.2, ^{
        tell("fw.whenloaded.tabs.none");
        w.hidden = YES;
    });
}

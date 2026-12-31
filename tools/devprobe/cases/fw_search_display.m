// What a UISearchDisplayController does as a search begins, as something is typed and as it
// ends (device).
//   fw.search.<where>.<step>
// <where> is the place of the search bar: "header", the header of a table in a navigation
// controller; "plain", the same with no navigation controller; "above", a view of its own
// above the table, in a navigation controller; "bar", the navigation bar
// (displaysSearchBarInNavigationBar, from iOS 7); "own" and "first", "header" with the
// bar's delegate the page's, set after the controller was made and before; "scope", "header"
// with two scope buttons, the second pressed where a "c" is set; "itself", "header" where the
// page's view is the table, scrolled down by 30 points before each search. <step> is
// "before", "touched" (the field made first responder), "typed" (an "a" into it), "none" (the
// "a" taken out), "again" (a "b"), "searched" (the Search key), "ended" (the Cancel button),
// "set" (-setText: with no search on), "begun" (-setActive:YES) and "back" (-setActive:NO), "nothing"
// (a "z", which nothing is found for) and "dimmed" (the dark view touched).
// Each says where everything is, in the window, and what the delegates heard since the last,
// with whether the search was active then and "+" where the results were on the screen.

#import <UIKit/UIKit.h>

#import "fw_common.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static UIWindow *searchWindow;
static NSMutableArray *heard;

static NSString *placed(UIView *v) {
    if (!v) return @"nil";
    if (!v.window) return [NSString stringWithFormat:@"%@ out", NSStringFromCGRect(v.frame)];
    const CGRect r = [v convertRect:v.bounds toView:nil];
    return [NSString stringWithFormat:@"%g,%g %gx%g%@", r.origin.x, r.origin.y, r.size.width, r.size.height,
                                      v.hidden ? @" hidden" : v.alpha < 1 ? [NSString stringWithFormat:@" alpha %.2f", v.alpha] : @""];
}

static UIView *firstIn(UIView *v, Class kind) {
    if ([v isKindOfClass:kind]) return v;
    UIView *f = nil;
    for (UIView *s in v.subviews)
        if ((f = firstIn(s, kind))) return f;
    return nil;
}

static UIView *responderIn(UIView *v) {
    if (v.isFirstResponder) return v;
    UIView *f = nil;
    for (UIView *s in v.subviews)
        if ((f = responderIn(s))) return f;
    return nil;
}

@interface SearchedPage : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate, UISearchDisplayDelegate>
@property(nonatomic, strong) UITableView *table;
@property(nonatomic, strong) UISearchBar *bar;
@property(nonatomic, strong) UISearchDisplayController *search;
@property(nonatomic, copy) NSString *where;
@end

@implementation SearchedPage
- (void)loadView {
    UIView *const v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    self.table = [[UITableView alloc] initWithFrame:v.bounds style:UITableViewStylePlain];
    self.table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.table.dataSource = self;
    self.table.delegate = self;
    self.bar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    self.bar.placeholder = @"Find";
    [v addSubview:self.table];
    if ([self.where isEqualToString:@"above"]) {
        self.table.frame = CGRectMake(0, 44, 320, 436);
        [v addSubview:self.bar];
    } else if (![self.where isEqualToString:@"bar"]) {
        self.table.tableHeaderView = self.bar;
    }
    if ([self.where isEqualToString:@"first"]) self.bar.delegate = self;
    if ([self.where isEqualToString:@"scope"]) self.bar.scopeButtonTitles = @[ @"All", @"One" ];
    self.view = [self.where isEqualToString:@"itself"] ? self.table : v;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Page";
    self.search = [[UISearchDisplayController alloc] initWithSearchBar:self.bar contentsController:self];
    self.search.delegate = self;
    self.search.searchResultsDataSource = self;
    self.search.searchResultsDelegate = self;
    if ([self.where isEqualToString:@"bar"]) self.search.displaysSearchBarInNavigationBar = YES;
    if ([self.where isEqualToString:@"own"]) self.bar.delegate = self;
}
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return table == self.table ? 30 : self.bar.text.length && ![self.bar.text isEqualToString:@"z"] ? 3 : 0;
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *const cell = [table dequeueReusableCellWithIdentifier:@"c"]
                                      ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"c"];
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %d", table == self.table ? @"row" : @"found", (int)path.row];
    return cell;
}
- (void)hear:(NSString *)what { [heard addObject:[what stringByAppendingFormat:@"(%d)", self.search.isActive]]; }
- (void)searchDisplayControllerWillBeginSearch:(UISearchDisplayController *)s { [self hear:@"willBegin"]; }
- (void)searchDisplayControllerDidBeginSearch:(UISearchDisplayController *)s { [self hear:@"didBegin"]; }
- (void)searchDisplayControllerWillEndSearch:(UISearchDisplayController *)s { [self hear:@"willEnd"]; }
- (void)searchDisplayControllerDidEndSearch:(UISearchDisplayController *)s { [self hear:@"didEnd"]; }
- (void)searchDisplayController:(UISearchDisplayController *)s didLoadSearchResultsTableView:(UITableView *)t { [self hear:@"didLoad"]; }
- (void)searchDisplayController:(UISearchDisplayController *)s willUnloadSearchResultsTableView:(UITableView *)t { [self hear:@"willUnload"]; }
- (void)searchDisplayController:(UISearchDisplayController *)s willShowSearchResultsTableView:(UITableView *)t {
    [self hear:[NSString stringWithFormat:@"willShow%@", t.superview ? @"+" : @""]];
}
- (void)searchDisplayController:(UISearchDisplayController *)s didShowSearchResultsTableView:(UITableView *)t {
    [self hear:[NSString stringWithFormat:@"didShow%@", t.superview ? @"+" : @""]];
}
- (void)searchDisplayController:(UISearchDisplayController *)s willHideSearchResultsTableView:(UITableView *)t {
    [self hear:[NSString stringWithFormat:@"willHide%@", t.superview ? @"+" : @""]];
}
- (void)searchDisplayController:(UISearchDisplayController *)s didHideSearchResultsTableView:(UITableView *)t {
    [self hear:[NSString stringWithFormat:@"didHide%@", t.superview ? @"+" : @""]];
}
- (BOOL)searchDisplayController:(UISearchDisplayController *)s shouldReloadTableForSearchString:(NSString *)t {
    [self hear:[NSString stringWithFormat:@"reload '%@'", t]];
    return YES;
}
- (BOOL)searchDisplayController:(UISearchDisplayController *)s shouldReloadTableForSearchScope:(NSInteger)n {
    [self hear:[NSString stringWithFormat:@"scope %d", (int)n]];
    return YES;
}
- (BOOL)searchBarShouldBeginEditing:(UISearchBar *)b { [self hear:@"bar shouldBegin"]; return YES; }
- (void)searchBarTextDidBeginEditing:(UISearchBar *)b { [self hear:@"bar didBegin"]; }
- (BOOL)searchBarShouldEndEditing:(UISearchBar *)b { [self hear:@"bar shouldEnd"]; return YES; }
- (void)searchBarTextDidEndEditing:(UISearchBar *)b { [self hear:@"bar didEnd"]; }
- (BOOL)searchBar:(UISearchBar *)b shouldChangeTextInRange:(NSRange)r replacementText:(NSString *)t {
    [self hear:[NSString stringWithFormat:@"bar shouldChange '%@'", t]];
    return YES;
}
- (void)searchBar:(UISearchBar *)b textDidChange:(NSString *)t { [self hear:[NSString stringWithFormat:@"bar text '%@'", t]]; }
- (void)searchBarSearchButtonClicked:(UISearchBar *)b { [self hear:@"bar search"]; }
- (void)searchBarCancelButtonClicked:(UISearchBar *)b { [self hear:@"bar cancel"]; }
@end

static UIView *named(UIView *v, NSString *part) {
    if ([NSStringFromClass(v.class) rangeOfString:part].location != NSNotFound) return v;
    UIView *f = nil;
    for (UIView *s in v.subviews)
        if ((f = named(s, part))) return f;
    return nil;
}

static void under(UIView *v, UIView *results, UIView *bar, NSMutableArray *over, int deep) {
    CGFloat white = 0, alpha = 0;
    [v.backgroundColor getWhite:&white alpha:&alpha];
    [over addObject:[NSString stringWithFormat:@"%d %@ %@ ground %.2f,%.2f", deep, v == results ? @"the results" : v == bar ? @"the bar" : NSStringFromClass(v.class),
                                               placed(v), white, alpha]];
    if (v == results)
        for (UIView *s in v.subviews)
            if ([s isKindOfClass:[UILabel class]])
                [over addObject:[NSString stringWithFormat:@"%d label '%@' %@ %@ colour %@", deep + 1, [(UILabel *)s text], placed(s),
                                                           [(UILabel *)s font], [(UILabel *)s textColor]]];
    if (v == results || v == bar) return;
    for (UIView *s in v.subviews) under(s, results, bar, over, deep + 1);
}

static void says(DPCase *c, SearchedPage *page, NSString *step) {
    [page.view layoutIfNeeded];
    UINavigationController *const nav = page.navigationController;
    [nav.view layoutIfNeeded];
    UISearchDisplayController *const s = page.search;
    UITableView *const r = s.searchResultsTableView;
    NSMutableArray *const over = [NSMutableArray array];
    UIView *const cover = named(searchWindow, @"SearchDisplayControllerContainer");
    if (cover) {
        [over addObject:[@"in " stringByAppendingString:NSStringFromClass(cover.superview.class)]];
        under(cover, r, page.bar, over, 0);
    }
    UINavigationItem *const own = [s respondsToSelector:@selector(navigationItem)] ? s.navigationItem : nil;
    NSString *const line = DPJObject(
        @"active", DPJBool(s.isActive), @"navHidden", nav ? DPJBool(nav.navigationBarHidden) : @"null",
        @"navBar", DPJStr(placed(nav.navigationBar)), @"view", DPJStr(placed(page.view)), @"table", DPJStr(placed(page.table)),
        @"tableTop", DPJStr([NSString stringWithFormat:@"offset %g inset %g", page.table.contentOffset.y, page.table.contentInset.top]),
        @"bar", DPJStr(placed(page.bar)), @"barIn", DPJStr(NSStringFromClass(page.bar.superview.class) ?: @"nil"),
        @"barsDelegate", DPJStr(!page.bar.delegate ? @"nil" : page.bar.delegate == page ? @"the page" : NSStringFromClass([(id)page.bar.delegate class])),
        @"scope", DPJStr([NSString stringWithFormat:@"%d, %d", page.bar.showsScopeBar, (int)page.bar.selectedScopeButtonIndex]),
        @"pages", DPJBool(page.searchDisplayController == s),
        @"cancel", DPJBool(page.bar.showsCancelButton), @"text", DPJStr(page.bar.text ?: @"nil"),
        @"results", DPJStr(placed(r)), @"resultsIn", DPJStr(NSStringFromClass(r.superview.class) ?: @"nil"),
        @"resultsTop", DPJStr([NSString stringWithFormat:@"offset %g inset %g,%g rows %d of %g", r.contentOffset.y, r.contentInset.top,
                                                         r.contentInset.bottom, (int)[r numberOfRowsInSection:0], r.rowHeight]),
        @"over", FWJStrs(over), @"typing", DPJBool(responderIn(searchWindow) != nil),
        @"item", DPJStr(own ? [NSString stringWithFormat:@"%@, the page's %d, title view %@", NSStringFromClass(own.class),
                                                         own == page.navigationItem, NSStringFromClass(own.titleView.class) ?: @"nil"]
                            : @"nil"),
        @"heard", FWJStrs(heard), nil);
    [heard removeAllObjects];
    DPReport(c, [NSString stringWithFormat:@"fw.search.%@.%@", page.where, step].UTF8String, YES, nil, line);
}

static void press(UIView *bar) {
    // The Cancel button is the bar's only UIButton that is not in the text field.
    __block UIButton *cancel = nil;
    void (^__block look)(UIView *) = nil;
    __unsafe_unretained __block void (^again)(UIView *) = nil;
    look = ^(UIView *v) {
        if ([v isKindOfClass:[UITextField class]]) return;
        if ([v isKindOfClass:[UIButton class]]) cancel = (UIButton *)v;
        for (UIView *s in v.subviews) again(s);
    };
    again = look;
    look(bar);
    [cancel sendActionsForControlEvents:UIControlEventTouchUpInside];
    if (!cancel) [heard addObject:@"no cancel button"];
}

// The dark view over the page: what it is, and what a touch of it does.
static void touchTheDark(void) {
    UIView *const v = named(searchWindow, @"Dimming");
    if (!v) return;
    [heard addObject:[NSString stringWithFormat:@"a %@, %d gestures, events %x", NSStringFromClass(v.superclass), (int)v.gestureRecognizers.count,
                                                [v isKindOfClass:[UIControl class]] ? (int)[(UIControl *)v allControlEvents] : -1]];
    if ([v isKindOfClass:[UIControl class]]) [(UIControl *)v sendActionsForControlEvents:UIControlEventAllTouchEvents];
}

// Whether the page keeps the controller made for it, with nobody else holding it.
static NSString *kept(void) {
    UIViewController *const page = [UIViewController new];
    __weak UISearchDisplayController *made;
    @autoreleasepool {
        UISearchDisplayController *const one = [[UISearchDisplayController alloc] initWithSearchBar:[UISearchBar new] contentsController:page];
        made = one;
    }
    return [NSString stringWithFormat:@"%d, the page's %d", made != nil, page.searchDisplayController != nil];
}

static void runSearch(DPCase *c, NSString *where) {
    if ([where isEqualToString:@"bar"] &&
        ![UISearchDisplayController instancesRespondToSelector:@selector(setDisplaysSearchBarInNavigationBar:)]) {
        DPSkip(c, "fw.search.bar", "before iOS 7");
        return;
    }
    heard = [NSMutableArray array];
    SearchedPage *const page = [SearchedPage new];
    page.where = where;
    UIViewController *const root = [where isEqualToString:@"plain"] ? page : [[UINavigationController alloc] initWithRootViewController:page];
    searchWindow = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    searchWindow.rootViewController = root;
    [searchWindow makeKeyAndVisible];
    void (^const type)(NSString *) = ^(NSString *what) {
        UITextField *const field = (UITextField *)firstIn(page.bar, [UITextField class]);
        if (what) [field insertText:what];
        else [field deleteBackward];
    };
    DPReport(c, [NSString stringWithFormat:@"fw.search.%@.kept", where].UTF8String, YES, nil, DPJStr(kept()));
    void (^const down)(void) = ^{
        if ([where isEqualToString:@"itself"])
            page.table.contentOffset = CGPointMake(0, 30 - page.table.contentInset.top);
    };
    DPAfter(c, 1.0, ^{ says(c, page, @"before"); down(); [page.bar becomeFirstResponder]; });
    DPAfter(c, 2.2, ^{ says(c, page, @"touched"); type(@"a"); });
    DPAfter(c, 3.2, ^{ says(c, page, @"typed"); type(nil); });
    DPAfter(c, 4.2, ^{ says(c, page, @"none"); type(@"b"); });
    DPAfter(c, 5.2, ^{
        says(c, page, @"again");
        UITextField *const field = (UITextField *)firstIn(page.bar, [UITextField class]);
        [field sendActionsForControlEvents:UIControlEventEditingDidEndOnExit];
    });
    DPAfter(c, 6.2, ^{ says(c, page, @"searched"); press(page.bar); });
    DPAfter(c, 7.5, ^{ says(c, page, @"ended"); page.bar.text = @"c"; if ([where isEqualToString:@"scope"]) page.bar.selectedScopeButtonIndex = 1; });
    DPAfter(c, 8.5, ^{ says(c, page, @"set"); down(); [page.search setActive:YES animated:NO]; });
    DPAfter(c, 9.5, ^{ says(c, page, @"begun"); [page.search setActive:NO animated:NO]; });
    DPAfter(c, 10.5, ^{
        says(c, page, @"back");
        [page.bar becomeFirstResponder];
        type(@"z");
    });
    DPAfter(c, 11.7, ^{ says(c, page, @"nothing"); type(nil); touchTheDark(); });
    DPAfter(c, 13.0, ^{
        says(c, page, @"dimmed");
        searchWindow.hidden = YES;
        searchWindow = nil;
    });
}

DP_CASE(fw_search_header, device) { runSearch(c, @"header"); }
DP_CASE(fw_search_plain, device) { runSearch(c, @"plain"); }
DP_CASE(fw_search_above, device) { runSearch(c, @"above"); }
DP_CASE(fw_search_bar, device) { runSearch(c, @"bar"); }
DP_CASE(fw_search_own, device) { runSearch(c, @"own"); }
DP_CASE(fw_search_first, device) { runSearch(c, @"first"); }
DP_CASE(fw_search_scope, device) { runSearch(c, @"scope"); }
DP_CASE(fw_search_itself, device) { runSearch(c, @"itself"); }

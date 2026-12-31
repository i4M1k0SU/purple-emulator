// Part of core/src/bridge/objc_bridge.mm: UISearchDisplayController, the era's search
// screen, rebuilt, because UIKit's refuses to be made.
//
// The class still resolves and +alloc still works. -initWithCoder: raises --
// "UISearchDisplayController is no longer supported when linking against this version of
// iOS" -- and that raise is inside UINibDecoder, so it takes the whole nib with it and then
// the process: nothing between the guest and -[UINib instantiateWithOwner:options:] is in a
// position to catch it.
//
// A nib carries one wired the way every app of the era wired it -- searchBar,
// searchContentsController, delegate, searchResultsDataSource, searchResultsDelegate on the
// controller, and searchDisplayController back on File's Owner -- and opening the screen it
// belongs to ended the host.
//
// So -initWithCoder: is made to hand back one of these instead. An initialiser may return a
// different object than the one it was sent to, and UINibDecoder uses what comes back, so
// the guest's outlet ends up holding this class and every send the guest makes arrives
// here. That is the whole of the surgery on UIKit's class; everything else is ours.
//
// What it does is what an iPhone of iOS 9 did (tools/devprobe, fw_search_display.m;
// docs/uikit.md, "The era's search screen"). As a search begins the navigation bar goes and
// the page under the search bar is dark; the results lie over it once there is something in
// the field; a touch of the dark page, or Cancel, ends it. The guest's own
// -tableView:cellForRowAtIndexPath: is written to tell the two tables apart by pointer,
// which is why the results are a real second table and not the guest's own reloaded.

// The results, and the word for none of them, which stands in a row of its own.
@interface Ios32SearchResults : UITableView {
    UILabel* _nothing;
}
@end

@implementation Ios32SearchResults
- (void)dealloc {
    [_nothing release];
    [super dealloc];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    NSInteger rows = 0;
    for (NSInteger s = self.numberOfSections - 1; s >= 0 && rows == 0; --s) rows += [self numberOfRowsInSection:s];
    if (rows == 0 && !_nothing) {
        _nothing = [[UILabel alloc] initWithFrame:CGRectZero];
        // UIKit's own word, in the language the guest runs in.
        _nothing.text = [[NSBundle bundleForClass:UIView.class] localizedStringForKey:@"No Results"
                                                                               value:@"No Results"
                                                                               table:nil];
        _nothing.font = [UIFont boldSystemFontOfSize:20];
        _nothing.textColor = [UIColor colorWithWhite:0.8 alpha:1];
        _nothing.textAlignment = NSTextAlignmentCenter;
        _nothing.backgroundColor = UIColor.clearColor;
        [self addSubview:_nothing];
    }
    _nothing.hidden = rows != 0;
    const CGFloat row = self.rowHeight > 0 ? self.rowHeight : 44;
    const CGFloat seen = self.bounds.size.height - self.contentInset.top - self.contentInset.bottom;
    _nothing.frame = CGRectMake(0, std::max<CGFloat>(0, std::floor(seen / 2 / row)) * row, self.bounds.size.width, row);
}
@end

@interface Ios32SearchDisplay : NSObject <UISearchBarDelegate> {
    UISearchBar* _bar;
    id _bars_delegate;  // the app's own, named weakly: see Ios32NameDelegate
    BOOL _bars_delegate_kept;
    Ios32SearchResults* _results;
    NSString* _results_title;
    __unsafe_unretained id _contents;  // the guest's controller, which owns this
    __unsafe_unretained id _delegate;
    __unsafe_unretained id _results_source;
    __unsafe_unretained id _results_delegate;
    UITableViewStyle _results_style;
    BOOL _active;
    int _turn;     // how often that has changed: a search that is over has no end to tell of
    BOOL _shows;   // the results, for there is something in the field
    BOOL _ending;  // and what is taken out of the field is no news
    BOOL _in_the_navigation_bar;
    UINavigationItem* _item;
    // Over the page, from the search bar down, while a search is on: the dark view, and the
    // results over it.
    UIView* _cover;
    UIControl* _dark;
    CGFloat _keys;  // how much of the cover the keyboard is over
    UINavigationController* _without_its_bar;
    UIScrollView* _held;  // what the search bar scrolls with, which stays where it is
    CGPoint _held_at;
    BOOL _held_scrolls;
    CGRect _bars_frame;  // before its scope buttons
    BOOL _bars_scope;
}
- (id)ios32BarsDelegate;
- (void)setIos32BarsDelegate:(id)delegate;
- (void)ios32TextIs:(NSString*)text;
@end

// Which of these a search bar belongs to, on the bar and not held.
static char kIos32BarsSearch;
static Ios32SearchDisplay* Ios32SearchOfABar(UISearchBar* bar) {
    return (Ios32SearchDisplay*)objc_getAssociatedObject(bar, &kIos32BarsSearch);
}

@implementation Ios32SearchDisplay

- (instancetype)initWithCoder:(NSCoder*)coder {
    // Nothing in the archive is read. Every value this object needs arrives as
    // an outlet connection afterwards -- which is how the era's nibs wired it,
    // and is why the keys under it were never worth decoding.
    return [self init];
}

- (instancetype)initWithSearchBar:(UISearchBar*)bar
               contentsController:(UIViewController*)controller {
    if (!(self = [self init])) return nil;
    [self setSearchBar:bar];
    _contents = controller;
    // As UIKit's told its page, which reads its -searchDisplayController to know the
    // results' table from its own. A nib has an outlet for it, and comes by the same key.
    if ([controller isKindOfClass:[UIViewController class]])
        [controller setValue:self forKey:@"searchDisplayController"];
    return self;
}

- (instancetype)initWithSearchBar:(UISearchBar*)bar
               contentsController:(UIViewController*)controller
      searchResultsTableViewStyle:(UITableViewStyle)style {
    if (!(self = [self initWithSearchBar:bar contentsController:controller])) return nil;
    _results_style = style;
    return self;
}

- (void)ios32LetGoOfItsOwn {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_dark removeTarget:self action:NULL forControlEvents:UIControlEventAllEvents];
    [_cover removeFromSuperview];
    [self setSearchBar:nil];
    Ios32DropDelegate(&_bars_delegate, &_bars_delegate_kept);
    _results.dataSource = nil;
    _results.delegate = nil;
    for (id* own : {(id*)&_results, (id*)&_dark, (id*)&_cover, (id*)&_results_title, (id*)&_item,
                    (id*)&_without_its_bar, (id*)&_held}) {
        [*own release];
        *own = nil;
    }
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}

- (UISearchBar*)searchBar { return _bar; }

// The bar is the only thing on the screen until a search starts, so it is where every
// event comes from, and this is its delegate. The app's own delegate of it, given to the bar
// before or after, is kept here, answered to who asks, and told all the same
// (installTheSearchBarsDelegate). The controller's delegate is not told of the bar.
- (void)setSearchBar:(UISearchBar*)bar {
    if (_bar == bar) return;
    if (_bar) {
        objc_setAssociatedObject(_bar, &kIos32BarsSearch, nil, OBJC_ASSOCIATION_ASSIGN);
        _bar.delegate = Ios32DelegateNow(&_bars_delegate);
    }
    [_bar release];
    _bar = nil;
    if (!bar) return;
    [Ios32SearchOfABar(bar) setSearchBar:nil];
    Ios32NameDelegate(&_bars_delegate, &_bars_delegate_kept, bar.delegate, false);
    _bar = [bar retain];
    objc_setAssociatedObject(_bar, &kIos32BarsSearch, self, OBJC_ASSOCIATION_ASSIGN);
    _bar.delegate = self;
}

- (id)ios32BarsDelegate { return Ios32DelegateNow(&_bars_delegate); }
- (void)setIos32BarsDelegate:(id)delegate {
    Ios32NameDelegate(&_bars_delegate, &_bars_delegate_kept, delegate, false);
}

- (id)searchContentsController { return _contents; }
- (void)setSearchContentsController:(id)c { _contents = c; }
- (id)delegate { return _delegate; }
- (void)setDelegate:(id)d { _delegate = d; }
- (id)searchResultsDataSource { return _results_source; }
- (void)setSearchResultsDataSource:(id)d {
    _results_source = d;
    if (_results) _results.dataSource = d;
}
- (id)searchResultsDelegate { return _results_delegate; }
- (void)setSearchResultsDelegate:(id)d {
    _results_delegate = d;
    if (_results) _results.delegate = d;
}
- (NSString*)searchResultsTitle { return _results_title; }
- (void)setSearchResultsTitle:(NSString*)t {
    if (t == _results_title) return;
    [_results_title release];
    _results_title = [t copy];
}
- (BOOL)isActive { return _active; }

- (UIView*)ios32ContentsView {
    id c = _contents;
    if ([c isKindOfClass:[UIViewController class]] &&
        [(UIViewController*)c isViewLoaded])
        return [(UIViewController*)c view];
    return nil;
}

- (UITableView*)searchResultsTableView {
    if (_results) return _results;
    _results = [[Ios32SearchResults alloc] initWithFrame:CGRectZero style:_results_style];
    // As one of the guest's own is made: see giveTheEraEstimates.
    _results.estimatedRowHeight = 0;
    _results.estimatedSectionHeaderHeight = 0;
    _results.estimatedSectionFooterHeight = 0;
    if (ios32::guestLinkedSdkTold() < 8.0) _results.rowHeight = 44;
    _results.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _results.backgroundColor = UIColor.whiteColor;
    _results.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _results.hidden = YES;
    _results.dataSource = _results_source;
    _results.delegate = _results_delegate;
    if ([_delegate respondsToSelector:
                       @selector(searchDisplayController:didLoadSearchResultsTableView:)]) {
        [_delegate searchDisplayController:(id)self
             didLoadSearchResultsTableView:_results];
    }
    return _results;
}

- (void)ios32MakeTheCover {
    UITableView* const results = [self searchResultsTableView];
    if (_cover) return;
    const UIViewAutoresizing all = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _cover = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 320)];
    _cover.autoresizingMask = all;
    _cover.clipsToBounds = YES;
    _dark = [[UIControl alloc] initWithFrame:_cover.bounds];
    _dark.autoresizingMask = all;
    _dark.backgroundColor = UIColor.blackColor;
    _dark.alpha = ios32::guestLinkedSdkTold() < 7.0 ? 0.8 : 0.4;
    [_dark addTarget:self action:@selector(ios32DarkTouched) forControlEvents:UIControlEventTouchUpInside];
    results.frame = _cover.bounds;
    [_cover addSubview:_dark];
    [_cover addSubview:results];
}

- (void)ios32DarkTouched { [self setActive:NO animated:YES]; }

// The cover's place, over what is seen of the page below the search bar, or below the
// navigation bar where that has the search bar in it.
- (void)ios32Place {
    UIView* const content = _cover.superview;
    if (!content) return;
    if (_held) {
        const CGFloat top = CGRectGetMinY([_bar convertRect:_bar.bounds toView:_held]) - _held.adjustedContentInset.top;
        if (_held.contentOffset.y != top) _held.contentOffset = CGPointMake(_held.contentOffset.x, top);
    }
    CGRect f = content.bounds;
    UINavigationBar* const over = [(UIViewController*)_contents navigationController].navigationBar;
    UIView* const top = over && [_bar isDescendantOfView:over] ? over : _bar;
    UIView *tops = top, *contents = content;
    while (tops.superview) tops = tops.superview;
    while (contents.superview) contents = contents.superview;
    if (top && tops == contents) {
        const CGFloat under = CGRectGetMaxY([top convertRect:top.bounds toView:content]);
        if (under > CGRectGetMinY(f) && under < CGRectGetMaxY(f)) {
            f.size.height -= under - CGRectGetMinY(f);
            f.origin.y = under;
        }
    }
    _cover.frame = f;
    [content bringSubviewToFront:_cover];
}

- (void)ios32KeysMoved:(NSNotification*)note {
    if (!_cover.window) return;
    const CGRect keys = [_cover convertRect:[note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue]
                        fromCoordinateSpace:_cover.window.screen.coordinateSpace];
    const CGRect over = CGRectIntersection(keys, _cover.bounds);
    const CGFloat now = CGRectIsNull(over) || [note.name isEqualToString:UIKeyboardWillHideNotification]
                            ? 0 : over.size.height;
    UIEdgeInsets in = _results.contentInset;
    in.bottom += now - _keys;
    _keys = now;
    _results.contentInset = in;
    _results.scrollIndicatorInsets = in;
    [_results setNeedsLayout];
}

- (void)setActive:(BOOL)active { [self setActive:active animated:NO]; }

- (void)setActive:(BOOL)active animated:(BOOL)animated {
    if (_active == active) return;
    [self ios32MakeTheCover];
    _active = active;
    ++_turn;
    [[self retain] autorelease];
    if (active) [self ios32Begin:animated];
    else [self ios32End:animated];
}

- (void)ios32Tell:(SEL)what {
    if ([_delegate respondsToSelector:what]) ((void (*)(id, SEL, id))objc_msgSend)(_delegate, what, self);
}

- (void)ios32Tell:(SEL)what of:(UITableView*)table {
    if ([_delegate respondsToSelector:what]) ((void (*)(id, SEL, id, id))objc_msgSend)(_delegate, what, self, table);
}

- (void)ios32Begin:(BOOL)animated {
    [self ios32Tell:@selector(searchDisplayControllerWillBeginSearch:)];
    UIView* const content = [self ios32ContentsView];
    if (!_active || !content) return;
    [_cover.layer removeAllAnimations];
    _cover.alpha = 1;
    _bars_scope = _bar.showsScopeBar;
    _bars_frame = _bar.frame;
    if (!_in_the_navigation_bar) {
        [_bar setShowsCancelButton:YES animated:animated];
        _bar.showsScopeBar = YES;
        if (_bar.scopeButtonTitles.count && !_bars_scope) {
            CGRect f = _bars_frame;
            f.size.height = [_bar sizeThatFits:f.size].height;
            _bar.frame = f;
        }
    }
    for (UIView* v = _bar.superview; v && [v isDescendantOfView:content]; v = v.superview)
        if ([v isKindOfClass:[UIScrollView class]]) {
            _held = [(UIScrollView*)v retain];
            _held_at = _held.contentOffset;
            _held_scrolls = _held.scrollEnabled;
            _held.scrollEnabled = NO;
            break;
        }
    UINavigationController* const nav = [(UIViewController*)_contents navigationController];
    if (nav && !nav.navigationBarHidden && ![_bar isDescendantOfView:nav.navigationBar] && !_in_the_navigation_bar) {
        _without_its_bar = [nav retain];
        [nav setNavigationBarHidden:YES animated:animated];
    }
    [nav.view layoutIfNeeded];
    _dark.hidden = _shows;
    [content addSubview:_cover];
    [self ios32Place];
    for (NSNotificationName name in @[ UIKeyboardWillShowNotification, UIKeyboardWillChangeFrameNotification, UIKeyboardWillHideNotification ])
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(ios32KeysMoved:) name:name object:nil];
    if (!animated) {
        [self ios32Tell:@selector(searchDisplayControllerDidBeginSearch:)];
        return;
    }
    const int turn = _turn;
    _cover.alpha = 0;
    [UIView animateWithDuration:0.25
        delay:0
        options:UIViewAnimationOptionAllowUserInteraction
        animations:^{ _cover.alpha = 1; }
        completion:^(BOOL finished) {
            if (_turn != turn) return;
            [self ios32Place];
            [self ios32Tell:@selector(searchDisplayControllerDidBeginSearch:)];
        }];
}

- (void)ios32End:(BOOL)animated {
    [self ios32Tell:@selector(searchDisplayControllerWillEndSearch:)];
    if (_active) return;
    [_bar resignFirstResponder];
    _ending = YES;
    _bar.text = @"";
    _ending = NO;
    [self ios32Show:NO];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (!_in_the_navigation_bar) [_bar setShowsCancelButton:NO animated:animated];
    if (_bar.showsScopeBar != _bars_scope) {
        _bar.showsScopeBar = _bars_scope;
        CGRect f = _bar.frame;
        f.size.height = _bars_frame.size.height;
        _bar.frame = f;
    }
    [_without_its_bar setNavigationBarHidden:NO animated:animated];
    [_without_its_bar.view layoutIfNeeded];
    [_without_its_bar release];
    _without_its_bar = nil;
    _held.scrollEnabled = _held_scrolls;
    // One of the time before iOS 7 stays at its top.
    if (ios32::guestLinkedSdkTold() >= 7.0) _held.contentOffset = _held_at;
    [_held release];
    _held = nil;
    if (!animated) {
        [_cover removeFromSuperview];
        [self ios32Tell:@selector(searchDisplayControllerDidEndSearch:)];
        return;
    }
    const int turn = _turn;
    [UIView animateWithDuration:0.25
        animations:^{ _cover.alpha = 0; }
        completion:^(BOOL finished) {
            if (_turn != turn) return;
            [_cover removeFromSuperview];
            _cover.alpha = 1;
            [self ios32Tell:@selector(searchDisplayControllerDidEndSearch:)];
        }];
}

- (void)ios32Show:(BOOL)shows {
    if (shows == _shows) return;
    _shows = shows;
    [self ios32Tell:shows ? @selector(searchDisplayController:willShowSearchResultsTableView:)
                          : @selector(searchDisplayController:willHideSearchResultsTableView:) of:_results];
    _results.hidden = !shows;
    _dark.hidden = shows;
    [self ios32Tell:shows ? @selector(searchDisplayController:didShowSearchResultsTableView:)
                          : @selector(searchDisplayController:didHideSearchResultsTableView:) of:_results];
}

// The one question the guest is asked on every keystroke, and the only one that has to be
// answered to make a search work at all. A delegate that does not implement it means
// "reload every time", which is what UIKit's own did. The results are there for as long as
// there is something in the field, whatever is found and whatever the answer.
- (void)ios32TextIs:(NSString*)text {
    if (_ending) return;
    [self ios32MakeTheCover];
    BOOL reload = YES;
    SEL const ask = @selector(searchDisplayController:shouldReloadTableForSearchString:);
    // A guest's BOOL, read as its byte; see guestBoolAsThisSides.
    if ([_delegate respondsToSelector:ask])
        reload = ((ios32::GuestBOOL (*)(id, SEL, id, id))objc_msgSend)(_delegate, ask, self, text ?: @"") != 0;
    if (reload) [_results reloadData];
    [self ios32Show:text.length != 0];
}

// UIKit still has -[UIViewController setSearchDisplayController:], so the
// nib's connection back to File's Owner lands on the real property and UIKit
// asks this object questions of its own on the way to laying the controller
// out. -displaysSearchBarInNavigationBar is the first, and an unrecognised
// selector there ends the process the same way the decode did. Where the
// answer is YES the page's navigation item is this one's.
//
// The ones that are known are answered properly and the rest are answered with
// nothing, once each into the log, so that a question that mattered can be
// found and implemented rather than guessed at in advance. Nothing is the
// right answer for every one seen so far: they ask what this controller has
// taken over, and it has taken over nothing.
- (BOOL)displaysSearchBarInNavigationBar { return _in_the_navigation_bar; }
- (void)setDisplaysSearchBarInNavigationBar:(BOOL)in {
    // iOS 9 did nothing of it for an app linked before iOS 7, which it came with.
    if (ios32::guestLinkedSdkTold() < 7.0) return;
    if (in == _in_the_navigation_bar || ![_contents isKindOfClass:[UIViewController class]]) return;
    if (in) {
        // The page's own, which its navigation bar may be showing already.
        _item = [[(UIViewController*)_contents navigationItem] retain];
        _item.titleView = _bar;
        _in_the_navigation_bar = YES;
        return;
    }
    _in_the_navigation_bar = NO;
    _item.titleView = nil;
    [_item release];
    _item = nil;
}
- (UINavigationItem*)navigationItem { return _item; }
- (UINavigationController*)searchResultsNavigationController { return nil; }

- (NSMethodSignature*)methodSignatureForSelector:(SEL)sel {
    if (NSMethodSignature* sig = [super methodSignatureForSelector:sel]) return sig;
    // An object return, whatever the caller wanted: it is the one shape that
    // leaves a zero behind for a BOOL, an NSInteger and a pointer alike. A
    // caller that wanted a float or a struct is not answered honestly by this
    // and would have to be implemented above.
    return [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"];
}

- (void)forwardInvocation:(NSInvocation*)invocation {
    static NSMutableSet* said = nil;
    if (!said) said = [[NSMutableSet alloc] init];
    NSString* name = NSStringFromSelector(invocation.selector);
    if (![said containsObject:name]) {
        [said addObject:name];
        NSLog(@"ios32: the search screen was asked -%@, which it answers with "
              @"nothing", name);
    }
    id nothing = nil;
    [invocation setReturnValue:&nothing];
}

// What the search bar says, which the app's own delegate of it hears first: that the
// field is being typed into before the search has begun, and what is in it before the
// controller's delegate is asked about it.
- (BOOL)ios32Ask:(SEL)what {
    id const to = [self ios32BarsDelegate];
    return ![to respondsToSelector:what] || ((ios32::GuestBOOL (*)(id, SEL, id))objc_msgSend)(to, what, _bar) != 0;
}
- (void)ios32Pass:(SEL)what {
    id const to = [self ios32BarsDelegate];
    if ([to respondsToSelector:what]) ((void (*)(id, SEL, id))objc_msgSend)(to, what, _bar);
}

- (BOOL)searchBarShouldBeginEditing:(UISearchBar*)bar { return [self ios32Ask:_cmd]; }
- (void)searchBarTextDidBeginEditing:(UISearchBar*)bar {
    [self ios32Pass:_cmd];
    [self setActive:YES animated:YES];
}
- (BOOL)searchBarShouldEndEditing:(UISearchBar*)bar { return [self ios32Ask:_cmd]; }
- (void)searchBarTextDidEndEditing:(UISearchBar*)bar {
    [self ios32Pass:_cmd];
    // UIKit's bar puts its Cancel button out as the keyboard goes, and the search is on.
    ios32::ObjCBridge::giveToMainLoop(^{
        if (_active) [self ios32CancelIn:_bar];
    });
}
- (void)ios32CancelIn:(UIView*)v {
    if ([v isKindOfClass:[UITextField class]]) return;
    if ([v isKindOfClass:[UIButton class]]) ((UIButton*)v).enabled = YES;
    for (UIView* s in v.subviews) [self ios32CancelIn:s];
}

- (BOOL)searchBar:(UISearchBar*)bar shouldChangeTextInRange:(NSRange)range replacementText:(NSString*)text {
    id const to = [self ios32BarsDelegate];
    return ![to respondsToSelector:_cmd] ||
           ((ios32::GuestBOOL (*)(id, SEL, id, NSRange, id))objc_msgSend)(to, _cmd, bar, range, text) != 0;
}
- (void)searchBar:(UISearchBar*)bar textDidChange:(NSString*)text {
    id const to = [self ios32BarsDelegate];
    if (!_ending && [to respondsToSelector:_cmd])
        ((void (*)(id, SEL, id, id))objc_msgSend)(to, _cmd, bar, text);
    [self ios32TextIs:text];
}

- (void)searchBarSearchButtonClicked:(UISearchBar*)bar {
    [self ios32Pass:_cmd];
    [bar resignFirstResponder];
}
- (void)searchBarCancelButtonClicked:(UISearchBar*)bar {
    [self ios32Pass:_cmd];
    [self setActive:NO animated:YES];
}
- (void)searchBarBookmarkButtonClicked:(UISearchBar*)bar { [self ios32Pass:_cmd]; }
- (void)searchBarResultsListButtonClicked:(UISearchBar*)bar { [self ios32Pass:_cmd]; }

// The scope bar, which a guest can put buttons on and search by.
- (void)searchBar:(UISearchBar*)bar selectedScopeButtonIndexDidChange:(NSInteger)scope {
    id const to = [self ios32BarsDelegate];
    if ([to respondsToSelector:_cmd]) ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(to, _cmd, bar, scope);
    BOOL reload = YES;
    SEL const ask = @selector(searchDisplayController:shouldReloadTableForSearchScope:);
    if ([_delegate respondsToSelector:ask])
        reload = ((ios32::GuestBOOL (*)(id, SEL, id, NSInteger))objc_msgSend)(_delegate, ask, self, scope) != 0;
    if (reload) [[self searchResultsTableView] reloadData];
}

@end

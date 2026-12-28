// Part of core/src/bridge/objc_bridge.mm: stand-in classes: the status bar, the media library and its queries, layout guides, ADBannerView, ALAssetsLibrary, UITextView and UISearchDisplayController; a table's data source behind UIKit's stand-in, and the era's page turn.
// What an app of this era finds when it asks UIApplication for its status bar
// by key -- [app valueForKey:@"statusBar"] -- which today's UIKit answers by
// raising "App called -statusBar or -statusBarWindow on UIApplication". The
// era read battery and signal by walking that view's foregroundView for its
// item views, and for an app that does it from its launch the raise takes the
// launch with it. This is a status bar with no items: a view, a foregroundView
// with no subviews, and nothing to read.
@interface Ios32StatusBarStandIn : UIView
@property(nonatomic, readonly) UIView* foregroundView;
@end

@implementation Ios32StatusBarStandIn {
    UIView* _foreground;
}
- (UIView*)foregroundView {
    if (!_foreground) _foreground = [[UIView alloc] initWithFrame:self.bounds];
    return _foreground;
}
- (void)dealloc {
    [_foreground release];
    [super dealloc];
}
@end

// The music library, refused the way the address book is.
//
// It is the person's own music, and reaching it without
// NSAppleMusicUsageDescription does not fail: TCC ends the process. Asking
// +[MPMediaLibrary defaultMediaLibrary] to generate change notifications does
// it and so does building a query: both end in
// __TCC_CRASHING_DUE_TO_PRIVACY_VIOLATION__ with the .ips naming that key. The
// launcher does not carry the string, for the reason it does not carry the
// contacts one: it would claim every user's library for every app this runs so
// that a few can show a song list.
//
// So both classes are substituted at the bind site and answer as a phone whose
// library is empty. Empty and not nil, because an app of this age walks
// -items and -collections without checking them, and an empty array is the
// walk that ends at once. MPMediaItem and the predicates are left alone: they
// are values, and reading nothing out of nothing needs no permission.
@interface Ios32MediaLibrary : NSObject
@end

@implementation Ios32MediaLibrary
+ (instancetype)defaultMediaLibrary {
    static Ios32MediaLibrary* one = [[Ios32MediaLibrary alloc] init];
    return one;
}
// MPMediaLibraryAuthorizationStatusDenied, which is what the owner said.
+ (NSInteger)authorizationStatus { return 2; }
// And iOS 9.3's question, answered with it later and not on the main queue,
// as the other refused stores answer theirs; see standins_privacy.mm.
+ (void)requestAuthorization:(void (^)(NSInteger))handler {
    ios32SayRefused("MPMediaLibrary", true, "requestAuthorization:", "the music library");
    if (!handler) return;
    dispatch_async(ios32RefusalQueue(), ^{ handler(2); });
}
- (void)beginGeneratingLibraryChangeNotifications { }
- (void)endGeneratingLibraryChangeNotifications { }
- (NSDate*)lastModifiedDate { return [NSDate distantPast]; }
@end

@interface Ios32MediaQuery : NSObject <NSCopying> {
    NSInteger _groupingType;
    NSMutableSet* _predicates;
}
@end

@implementation Ios32MediaQuery
- (instancetype)init {
    if ((self = [super init])) _predicates = [[NSMutableSet alloc] init];
    return self;
}
- (instancetype)initWithFilterPredicates:(NSSet*)predicates {
    if ((self = [self init]) && predicates) [_predicates unionSet:predicates];
    return self;
}
- (void)dealloc {
    [_predicates release];
    [super dealloc];
}
- (id)copyWithZone:(NSZone*)zone {
    Ios32MediaQuery* q = [[[self class] allocWithZone:zone] initWithFilterPredicates:_predicates];
    q->_groupingType = _groupingType;
    return q;
}
// The factory spellings, each with the MPMediaGrouping it names.
+ (instancetype)ios32QueryGroupedBy:(NSInteger)grouping {
    Ios32MediaQuery* q = [[[self alloc] init] autorelease];
    q->_groupingType = grouping;
    return q;
}
+ (instancetype)songsQuery { return [self ios32QueryGroupedBy:0]; }
+ (instancetype)albumsQuery { return [self ios32QueryGroupedBy:1]; }
+ (instancetype)artistsQuery { return [self ios32QueryGroupedBy:2]; }
+ (instancetype)audiobooksQuery { return [self ios32QueryGroupedBy:0]; }
+ (instancetype)compilationsQuery { return [self ios32QueryGroupedBy:1]; }
+ (instancetype)composersQuery { return [self ios32QueryGroupedBy:4]; }
+ (instancetype)genresQuery { return [self ios32QueryGroupedBy:5]; }
+ (instancetype)playlistsQuery { return [self ios32QueryGroupedBy:6]; }
+ (instancetype)podcastsQuery { return [self ios32QueryGroupedBy:7]; }
- (NSInteger)groupingType { return _groupingType; }
- (void)setGroupingType:(NSInteger)grouping { _groupingType = grouping; }
- (NSSet*)filterPredicates { return [[_predicates copy] autorelease]; }
- (void)setFilterPredicates:(NSSet*)predicates {
    [_predicates removeAllObjects];
    if (predicates) [_predicates unionSet:predicates];
}
- (void)addFilterPredicate:(id)predicate {
    if (predicate) [_predicates addObject:predicate];
}
- (void)removeFilterPredicate:(id)predicate {
    if (predicate) [_predicates removeObject:predicate];
}
- (NSArray*)items { return @[]; }
- (NSArray*)collections { return @[]; }
- (NSArray*)itemSections { return @[]; }
- (NSArray*)collectionSections { return @[]; }
@end

// The layout guides of iOS 7, which were views.
//
// -topLayoutGuide and -bottomLayoutGuide answered a _UILayoutGuide from iOS 7
// to 10: a UIView, hidden, in the controller's view, whose height was the
// guide's length. Today they answer a _UILayoutSpacer, a UILayoutGuide, which
// is no view at all. An app that sent its guide a UIView category's method --
// Masonry's [self.topLayoutGuide mas_bottom], from before Masonry knew about
// guides -- stopped on an unknown selector, and Masonry would have gone on to
// ask the guide for its -superview to find where the constraint belongs.
// A controller that does so loses its -viewDidLoad and -viewWillAppear: to it.
//
// So the guest is given a view like the old one: hidden, in the controller's
// view, pinned to that view's edge on one side and to the real guide on the
// other, so that its height is whatever UIKit says the guide's length is.
@interface Ios32LayoutGuideView : UIView <UILayoutSupport> {
@public
    id<UILayoutSupport> ios32_real;  // retained: the controller's own guide
}
@end

@implementation Ios32LayoutGuideView
- (CGFloat)length {
    return ios32_real ? ios32_real.length : self.bounds.size.height;
}
- (void)dealloc {
    [(id)ios32_real release];
    [super dealloc];
}
@end

// The one standing for a controller's top or bottom guide, made the first
// time it is asked for and again if the guest took it out of the view. Null
// before the controller has a view: the old guide's place is in it.
static UIView* ios32LayoutGuideView(UIViewController* c, bool top) {
    UIView* v = c.viewIfLoaded;
    if (!v) return nil;
    static char top_key, bottom_key;
    const void* key = top ? &top_key : &bottom_key;
    Ios32LayoutGuideView* had = objc_getAssociatedObject(c, key);
    if (had && had.superview == v) return had;
    if (had) [had removeFromSuperview];
    id<UILayoutSupport> real = top ? c.topLayoutGuide : c.bottomLayoutGuide;
    if (!real) return nil;
    Ios32LayoutGuideView* g = [[Ios32LayoutGuideView alloc] initWithFrame:CGRectZero];
    g->ios32_real = (id<UILayoutSupport>)[(id)real retain];
    g.hidden = YES;
    g.userInteractionEnabled = NO;
    g.translatesAutoresizingMaskIntoConstraints = NO;
    [v insertSubview:g atIndex:0];
    [NSLayoutConstraint activateConstraints:@[
        [g.leadingAnchor constraintEqualToAnchor:v.leadingAnchor],
        [g.widthAnchor constraintEqualToConstant:0],
        top ? [g.topAnchor constraintEqualToAnchor:v.topAnchor]
            : [g.topAnchor constraintEqualToAnchor:real.topAnchor],
        top ? [g.bottomAnchor constraintEqualToAnchor:real.bottomAnchor]
            : [g.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
    ]];
    objc_setAssociatedObject(c, key, g, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [g release];
    return g;
}

#if TARGET_OS_IPHONE
// iAd's banner, which this OS no longer has.
//
// iAd was withdrawn and its classes went with it, so a nib that names
// ADBannerView cannot be decoded at all: UINib raises "Could not instantiate
// class named ADBannerView", and it raises out of the -loadView of whichever
// controller owns the banner, taking the whole view with it. A guest with one in
// its menu and one in its game screen has both screens come up as bare UIViews,
// which it then sends its own view's messages to.
//
// So the class exists again, under its own name, as a banner that never loads:
// a UIView of the size it was given, which tells its delegate once that there
// is no ad -- ADErrorInventoryUnavailable, the state a dead ad network really
// is, and the branch every app of the era wrote to hide its banner. Registered
// under ADBannerView only where the process has no class of that name; see
// bindClasses.
@interface Ios32ADBannerView : UIView {
    id _ios32Delegate;
    NSSet* _ios32Required;
    NSString* _ios32Current;
    NSInteger _ios32AdType;
    BOOL _ios32Told;
}
@end

@implementation Ios32ADBannerView
+ (CGSize)sizeFromBannerContentSizeIdentifier:(NSString*)identifier {
    return [identifier rangeOfString:@"480x32"].location != NSNotFound ||
                   [identifier rangeOfString:@"Landscape"].location != NSNotFound
               ? CGSizeMake(480, 32)
               : CGSizeMake(320, 50);
}
- (instancetype)initWithAdType:(NSInteger)type {
    if ((self = [self initWithFrame:CGRectMake(0, 0, 320, 50)])) _ios32AdType = type;
    return self;
}
- (void)ios32LetGoOfItsOwn {
    [_ios32Required release];
    _ios32Required = nil;
    [_ios32Current release];
    _ios32Current = nil;
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}
- (id)delegate { return _ios32Delegate; }
- (void)setDelegate:(id)delegate {
    _ios32Delegate = delegate;
    if (!delegate || _ios32Told) return;
    _ios32Told = YES;
    // Later, on the main queue, as the real banner's answer arrives -- and with
    // both ends held for the wait, because a delegate is held weakly and the
    // guest may let either go before the answer comes.
    [self retain];
    [delegate retain];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
        SEL told = @selector(bannerView:didFailToReceiveAdWithError:);
        if (_ios32Delegate == delegate && [delegate respondsToSelector:told]) {
            NSError* none = [NSError errorWithDomain:@"ADErrorDomain" code:3 userInfo:nil];
            ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, told, self, none);
        }
        [delegate release];
        [self release];
    });
}
- (BOOL)isBannerLoaded { return NO; }
- (BOOL)isBannerViewActionInProgress { return NO; }
- (void)cancelBannerViewAction { }
- (NSInteger)adType { return _ios32AdType; }
- (NSSet*)requiredContentSizeIdentifiers { return _ios32Required; }
- (void)setRequiredContentSizeIdentifiers:(NSSet*)ids {
    [_ios32Required release];
    _ios32Required = [ids copy];
}
- (NSString*)currentContentSizeIdentifier { return _ios32Current; }
- (void)setCurrentContentSizeIdentifier:(NSString*)identifier {
    [_ios32Current release];
    _ios32Current = [identifier copy];
}
- (NSString*)advertisingSection { return nil; }
- (void)setAdvertisingSection:(NSString*)section { }
@end
#endif

// The photo library, refused the way the music library is.
//
// Reading it without NSPhotoLibraryUsageDescription is the same ending: TCC
// stops the process. An app that makes an ALAssetsLibrary for a thumbnail
// screen goes in __TCC_CRASHING_DUE_TO_PRIVACY_VIOLATION__. The launcher
// carries only the add-only string, and says in it that nothing is read, so the
// answer is the one a phone gives when its owner said no: +authorizationStatus
// is Denied and every request calls its failure block with
// ALAssetsLibraryAccessUserDeniedError, later and on the main queue, as the
// real one does. An app of this era was written for that branch -- it is what a
// person tapping "Don't Allow" got. Writes are refused the same way, because
// ALAssetsLibrary's are not add-only: they answer with an asset URL the app
// goes on to read.
@interface Ios32AssetsLibrary : NSObject
@end

@implementation Ios32AssetsLibrary
// ALAuthorizationStatusDenied.
+ (NSInteger)authorizationStatus { return 2; }
+ (void)disableSharedPhotoStreamsSupport { }
- (void)ios32Refuse:(void (^)(NSError*))failure {
    if (!failure) return;
    void (^later)(NSError*) = [failure copy];
    NSError* denied = [NSError errorWithDomain:@"ALAssetsLibraryErrorDomain"
                                          code:-3311
                                      userInfo:nil];
    [denied retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        later(denied);
        [denied release];
        [later release];
    });
}
- (void)ios32Answer:(void (^)(NSURL*, NSError*))completion {
    if (!completion) return;
    void (^later)(NSURL*, NSError*) = [completion copy];
    NSError* denied = [[NSError errorWithDomain:@"ALAssetsLibraryErrorDomain"
                                           code:-3311
                                       userInfo:nil] retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        later(nil, denied);
        [denied release];
        [later release];
    });
}
- (void)enumerateGroupsWithTypes:(NSUInteger)types
                      usingBlock:(id)enumeration
                    failureBlock:(void (^)(NSError*))failure {
    [self ios32Refuse:failure];
}
- (void)assetForURL:(NSURL*)url resultBlock:(id)result failureBlock:(void (^)(NSError*))failure {
    [self ios32Refuse:failure];
}
- (void)groupForURL:(NSURL*)url resultBlock:(id)result failureBlock:(void (^)(NSError*))failure {
    [self ios32Refuse:failure];
}
- (void)addAssetsGroupAlbumWithName:(NSString*)name
                        resultBlock:(id)result
                       failureBlock:(void (^)(NSError*))failure {
    [self ios32Refuse:failure];
}
- (void)writeImageToSavedPhotosAlbum:(CGImageRef)image
                         orientation:(NSInteger)orientation
                     completionBlock:(void (^)(NSURL*, NSError*))completion {
    [self ios32Answer:completion];
}
- (void)writeImageToSavedPhotosAlbum:(CGImageRef)image
                            metadata:(NSDictionary*)metadata
                     completionBlock:(void (^)(NSURL*, NSError*))completion {
    [self ios32Answer:completion];
}
- (void)writeImageDataToSavedPhotosAlbum:(NSData*)data
                                metadata:(NSDictionary*)metadata
                         completionBlock:(void (^)(NSURL*, NSError*))completion {
    [self ios32Answer:completion];
}
- (void)writeVideoAtPathToSavedPhotosAlbum:(NSURL*)path
                           completionBlock:(void (^)(NSURL*, NSError*))completion {
    [self ios32Answer:completion];
}
- (BOOL)videoAtPathIsCompatibleWithSavedPhotosAlbum:(NSURL*)path { return NO; }
@end

// UITextView, held to the rule of its own era: a text view that cannot be
// edited cannot be selected either.
//
// -selectable arrived in iOS 7 and defaults to YES. Before it there was no such
// thing: a text view was either editable, and then it had a caret and a
// selection, or it was not, and then it was a page of text that scrolled under
// a drag and did nothing else. Today the same view answers a long press with a
// selection and the edit menu -- and its text interaction takes the touch away
// from the scroll view's pan, which is the part that matters.
//
// What is seen is a text view with more content in it than its height,
// scrolling enabled, a UIScrollViewPanGestureRecognizer on it and an indicator
// drawn down its side, and dragging it does nothing. IOS32_SCROLLWATCH says why
// -- the recogniser is fed two moves, its translation freezes at thirteen
// points and its state stays Possible while the finger travels a hundred and
// thirteen -- which is a recogniser that has been told to ignore the touch.
//
// Substituted at the bind site the way the film player and the web view are. An
// editable text view is left alone: it needs its selection to be edited.
// Every era text view this session made that is still alive, named weakly, so
// that the session's end can take it off the screen; see Ios32RetireTextViews.
//
// They were held until the session ended, for the crash the hold was first
// written for, and the hold did not stop it. UIKit gives a text view a text
// interaction and the interaction an edit menu assistant, and the assistant
// holds the _UITextLayoutCanvasView it was built over without owning it. UIKit
// replaces that canvas whenever it lays the text out again, so holding the text
// view kept one canvas alive and left a later one to die: measured, with the
// held address and the freed one side by side. The registration is refused
// instead, at the notification centre -- see the swizzle on
// -addObserver:selector:name:object: in bindClasses -- and the interactions
// are taken off below. Held, a guest's own subclass of UITextView, which is a
// subclass of this, lived for the session whoever let go of it, and its
// -dealloc ran only as the session ended; UIKit frees a text view when its
// superview and its owners let go of it, and so does this now.
static NSHashTable* g_ios32LiveTextViews = nil;

@interface Ios32TextView : UITextView <UIGestureRecognizerDelegate> {
    // The pan this view drags itself with, because UIKit's own never gets to.
    UIPanGestureRecognizer* _ios32_pan;
    CGPoint _ios32_from;
    // Whether g_ios32LiveTextViews names this view yet.
    BOOL _ios32_named;
}
@end

@implementation Ios32TextView

// Asked after every initialiser and after every change of -editable, because
// UIKit sets -selectable back to YES in both places.
- (void)ios32SettleSelection {
    if (self.isEditable) return;
    if (self.isSelectable) self.selectable = NO;
    // And the interactions that come with a text view, which is where the
    // assistant lives. Turning selection off stops UIKit making a new one; it
    // does not take away one already made by an initialiser, and that one
    // registers for scroll notifications and keeps a reference it does not
    // own. A text view of 2010 had no interactions at all.
    //
    // Tried before, for a different question -- it does not make the page
    // scroll, which is why the pan below exists -- and kept now for this one.
    for (id<UIInteraction> i in [[self.interactions copy] autorelease]) {
        [self removeInteraction:i];
    }
    // Named for the session's end, not held; see g_ios32LiveTextViews. Once,
    // the first time it settles: a weak reference cannot be taken to a view
    // in its -dealloc, where a guest may yet change -editable.
    //
    // In a pool of its own, drained before the guest is answered. Looking for
    // a place for this view, the table reads the views it already names whose
    // hash lands where it looks, and every one of them each time it grows (see
    // g_ios32LiveWebViews), and a weak reference is read as a retain and
    // an autorelease -- into the pool the guest has open, which then held that
    // other view past its owners' and its superview's release: until the guest
    // drained it, and for good in a pool the guest never drains. Measured on
    // Mac Catalyst, with a view named while another was on the screen: the
    // other's count went from one to two or more whenever their hashes met in
    // the table, and it stayed when the session's end took it off the screen.
    if (!_ios32_named) {
        _ios32_named = YES;
        @autoreleasepool {
            if (!g_ios32LiveTextViews)
                g_ios32LiveTextViews = [[NSHashTable weakObjectsHashTable] retain];
            [g_ios32LiveTextViews addObject:self];
        }
    }
    [self ios32TakeOverTheDrag];
}

// A page of text that drags itself, because UIKit's own pan does not get to.
//
// Everything about the scroll view is right -- 440 by 138 with 348 points of
// content in it, scrolling enabled, insets zero -- and the drag does begin:
// -[UIScrollView _updatePanGesture] reaches -_scrollViewWillBeginDragging and
// posts the notification that tells a selection its view is about to move. What
// happens next is that -[UIGestureRecognizer _updateGestureForActiveEvents]
// tells the scroll view's own pan to ignore the touch, on the very next event,
// and the recogniser sits at Began with a translation that never grows again.
// The page never moves.
//
// It is not the simulator: the same drag with a finger on a phone does nothing
// either. Ten ways of persuading UIKit's pan to keep the touch were tried and
// measured away -- -selectable, -canCancelContentTouches, the text drag
// interaction, removing every interaction, making the inner views deaf (which
// crashes UIKit's edit menu assistant in -[UIView _containsView:]), taking the
// interactions off when the view leaves its window, the scene's orientation,
// both drag axes, and the possibility that an observer raises out of that
// notification. None of them changes it.
//
// So the view is given a pan of its own, which moves the offset directly.
// Nothing competes with it: UIKit's pan begins and then does nothing at all,
// which is the whole complaint. Only on a text view the guest cannot type
// into -- an editable one has a caret and a selection that a pan of ours has
// no business dragging out from under.
- (void)ios32TakeOverTheDrag {
    if (_ios32_pan) return;
    _ios32_pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self
                action:@selector(ios32Drag:)];
    _ios32_pan.delegate = self;
    [self addGestureRecognizer:_ios32_pan];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer*)g {
    if (g == _ios32_pan) return self.contentSize.height > self.bounds.size.height;
    return [super gestureRecognizerShouldBegin:g];
}

// Beside everything else UIKit has on the view, since ours is the only one
// that moves anything.
- (BOOL)gestureRecognizer:(UIGestureRecognizer*)a
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer*)b {
    return a == _ios32_pan || b == _ios32_pan;
}

- (CGPoint)ios32Clamp:(CGPoint)at {
    const CGFloat down = MAX(0, self.contentSize.height - self.bounds.size.height);
    const CGFloat across = MAX(0, self.contentSize.width - self.bounds.size.width);
    at.x = MIN(MAX(0, at.x), across);
    at.y = MIN(MAX(0, at.y), down);
    return at;
}

- (void)ios32Drag:(UIPanGestureRecognizer*)g {
    const CGPoint moved = [g translationInView:self];
    if (g.state == UIGestureRecognizerStateBegan) _ios32_from = self.contentOffset;
    if (g.state == UIGestureRecognizerStateBegan ||
        g.state == UIGestureRecognizerStateChanged) {
        self.contentOffset = [self ios32Clamp:CGPointMake(_ios32_from.x - moved.x,
                                                          _ios32_from.y - moved.y)];
        return;
    }
    if (g.state != UIGestureRecognizerStateEnded) return;
    // A page of this era kept moving when the finger left it. Projected from
    // the velocity rather than simulated: a quarter of a second of travel,
    // eased out, which is close enough to what these apps did and is one
    // animation rather than a deceleration loop.
    const CGPoint speed = [g velocityInView:self];
    const CGPoint to = [self ios32Clamp:CGPointMake(self.contentOffset.x - speed.x * 0.25,
                                                    self.contentOffset.y - speed.y * 0.25)];
    if (CGPointEqualToPoint(to, self.contentOffset)) return;
    [UIView animateWithDuration:0.45
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ self.contentOffset = to; }
                     completion:nil];
}

- (instancetype)initWithFrame:(CGRect)frame
                textContainer:(NSTextContainer*)container {
    // The designated initialiser: -initWithFrame: comes through here too.
    if ((self = [super initWithFrame:frame textContainer:container]))
        [self ios32SettleSelection];
    return self;
}

- (instancetype)initWithCoder:(NSCoder*)coder {
    if ((self = [super initWithCoder:coder])) [self ios32SettleSelection];
    return self;
}

- (void)setEditable:(BOOL)editable {
    [super setEditable:editable];
    [self ios32SettleSelection];
}

// What this view holds of its own, given back: the pan, taken off the view
// and off itself as its target and delegate. From -dealloc, and for a guest's
// subclass of this from the bridge's teardown of its instance
// (detachGuestViewForTeardown), which reaches neither UIKit's -dealloc nor
// this class's: without it the pan stayed, its target the recycled block.
// The view goes from g_ios32LiveTextViews by itself, the table's references
// being weak ones, which the runtime clears as the instance is destructed.
- (void)ios32LetGoOfItsOwn {
    UIPanGestureRecognizer* pan = _ios32_pan;
    if (!pan) return;
    _ios32_pan = nil;
    pan.delegate = nil;
    [pan removeTarget:self action:NULL];
    [super removeGestureRecognizer:pan];
    [pan release];
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}

@end

// UISearchDisplayController, rebuilt, because the real one refuses to decode.
//
// The class still resolves and +alloc still works. -initWithCoder: raises --
// "UISearchDisplayController is no longer supported when linking against this
// version of iOS" -- and that raise is inside UINibDecoder, so it takes the
// whole nib with it and then the process: nothing between the guest and
// -[UINib instantiateWithOwner:options:] is in a position to catch it.
//
// A nib carries one wired the way every app of the era wired it -- searchBar,
// searchContentsController, delegate, searchResultsDataSource,
// searchResultsDelegate on the controller, and searchDisplayController back on
// File's Owner -- and opening the screen it belongs to ends the host.
//
// So -initWithCoder: is made to hand back one of these instead. An initialiser
// may return a different object than the one it was sent to, and UINibDecoder
// uses what comes back, so the guest's outlet ends up holding this class and
// every send the guest makes arrives here. That is the whole of the surgery on
// UIKit's class; everything else is ours.
//
// What it does is what the era's did, in the order it did it: the search bar's
// delegate is this object, typing asks the guest's delegate whether to reload,
// and the results table is a plain UITableView whose dataSource and delegate
// are the two the nib connected. The guest's own
// -tableView:cellForRowAtIndexPath: is written to tell the two tables apart by
// pointer, which is why the results table has to be a real second table and
// not the guest's own reloaded.
@interface Ios32SearchDisplay : NSObject <UISearchBarDelegate> {
    UISearchBar* _bar;
    UITableView* _results;
    NSString* _results_title;
    __unsafe_unretained id _contents;  // the guest's controller, which owns this
    __unsafe_unretained id _delegate;
    __unsafe_unretained id _results_source;
    __unsafe_unretained id _results_delegate;
    UITableViewStyle _results_style;
    BOOL _active;
}
@end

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
    if (_bar.delegate == self) _bar.delegate = nil;
    [_bar release];
    _bar = nil;
    [_results release];
    _results = nil;
    [_results_title release];
    _results_title = nil;
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}

- (UISearchBar*)searchBar { return _bar; }

- (void)setSearchBar:(UISearchBar*)bar {
    if (_bar == bar) return;
    if (_bar.delegate == self) _bar.delegate = nil;
    [_bar release];
    _bar = [bar retain];
    // The bar is the only thing on the screen until a search starts, so this
    // is where every event comes from.
    _bar.delegate = self;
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
    UIView* content = [self ios32ContentsView];
    _results = [[UITableView alloc] initWithFrame:content ? content.bounds : CGRectZero
                                            style:_results_style];
    _results.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _results.dataSource = _results_source;
    _results.delegate = _results_delegate;
    if ([_delegate respondsToSelector:
                       @selector(searchDisplayController:didLoadSearchResultsTableView:)]) {
        [_delegate searchDisplayController:(id)self
             didLoadSearchResultsTableView:_results];
    }
    return _results;
}

// Where the results go: over the contents controller's own view, starting
// under the search bar. The bar is a subview of the guest's table -- it is its
// header -- so its place is asked of the view tree rather than assumed, and a
// bar that has scrolled out of sight leaves the results the whole rectangle.
- (CGRect)ios32ResultsFrame {
    UIView* content = [self ios32ContentsView];
    if (!content) return CGRectZero;
    CGRect f = content.bounds;
    if (_bar && _bar.window) {
        CGRect bar = [_bar convertRect:_bar.bounds toView:content];
        CGFloat under = CGRectGetMaxY(bar);
        if (under > CGRectGetMinY(f) && under < CGRectGetMaxY(f)) {
            f.size.height -= under - CGRectGetMinY(f);
            f.origin.y = under;
        }
    }
    return f;
}

- (void)setActive:(BOOL)active { [self setActive:active animated:NO]; }

- (void)setActive:(BOOL)active animated:(BOOL)animated {
    if (_active == active) return;
    _active = active;
    UITableView* results = [self searchResultsTableView];
    if (active) {
        if ([_delegate respondsToSelector:@selector(searchDisplayControllerWillBeginSearch:)])
            [_delegate searchDisplayControllerWillBeginSearch:(id)self];
        UIView* content = [self ios32ContentsView];
        results.frame = [self ios32ResultsFrame];
        if ([_delegate respondsToSelector:
                           @selector(searchDisplayController:willShowSearchResultsTableView:)])
            [_delegate searchDisplayController:(id)self
                willShowSearchResultsTableView:results];
        [content addSubview:results];
        [results reloadData];
        [_bar setShowsCancelButton:YES animated:animated];
        if ([_delegate respondsToSelector:
                           @selector(searchDisplayController:didShowSearchResultsTableView:)])
            [_delegate searchDisplayController:(id)self
                 didShowSearchResultsTableView:results];
        if ([_delegate respondsToSelector:@selector(searchDisplayControllerDidBeginSearch:)])
            [_delegate searchDisplayControllerDidBeginSearch:(id)self];
        return;
    }
    if ([_delegate respondsToSelector:@selector(searchDisplayControllerWillEndSearch:)])
        [_delegate searchDisplayControllerWillEndSearch:(id)self];
    if ([_delegate respondsToSelector:
                       @selector(searchDisplayController:willHideSearchResultsTableView:)])
        [_delegate searchDisplayController:(id)self
            willHideSearchResultsTableView:results];
    [results removeFromSuperview];
    [_bar setShowsCancelButton:NO animated:animated];
    if ([_delegate respondsToSelector:
                       @selector(searchDisplayController:didHideSearchResultsTableView:)])
        [_delegate searchDisplayController:(id)self
             didHideSearchResultsTableView:results];
    if ([_delegate respondsToSelector:@selector(searchDisplayControllerDidEndSearch:)])
        [_delegate searchDisplayControllerDidEndSearch:(id)self];
}

// The one question the guest is asked on every keystroke, and the only one
// that has to be answered to make a search work at all. A delegate that does
// not implement it means "reload every time", which is what UIKit's own did.
- (void)ios32ReloadFor:(NSString*)text {
    BOOL reload = YES;
    if ([_delegate respondsToSelector:
                       @selector(searchDisplayController:shouldReloadTableForSearchString:)]) {
        reload = [_delegate searchDisplayController:(id)self
                  shouldReloadTableForSearchString:text];
    }
    if (reload) [[self searchResultsTableView] reloadData];
}

// UIKit still has -[UIViewController setSearchDisplayController:], so the
// nib's connection back to File's Owner lands on the real property and UIKit
// asks this object questions of its own on the way to laying the controller
// out. -displaysSearchBarInNavigationBar is the first, and an unrecognised
// selector there ends the process the same way the decode did.
//
// The ones that are known are answered properly and the rest are answered with
// nothing, once each into the log, so that a question that mattered can be
// found and implemented rather than guessed at in advance. Nothing is the
// right answer for every one seen so far: they ask what this controller has
// taken over, and it has taken over nothing.
- (BOOL)displaysSearchBarInNavigationBar { return NO; }
- (UINavigationController*)searchResultsNavigationController { return nil; }
- (UINavigationItem*)navigationItem { return nil; }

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

// The search bar's delegate is this object, and every message it sends is
// passed on to the guest afterwards -- which is what the era's did, and is the
// only reason the guest ever hears about its own search bar. A guest that
// implements -searchBar:textDidChange:, -searchBarSearchButtonClicked: and
// -searchBarCancelButtonClicked: on the controller would get none of them
// otherwise.
- (void)ios32Tell:(SEL)sel with:(id)a and:(id)b {
    id to = [_delegate respondsToSelector:sel] ? _delegate : nil;
    if (!to) return;
    if (b) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(to, sel, a, b);
    } else {
        ((void (*)(id, SEL, id))objc_msgSend)(to, sel, a);
    }
}

- (BOOL)searchBarShouldBeginEditing:(UISearchBar*)bar {
    [self setActive:YES animated:YES];
    return YES;
}

- (void)searchBarTextDidBeginEditing:(UISearchBar*)bar {
    [self ios32Tell:_cmd with:bar and:nil];
}

- (void)searchBarTextDidEndEditing:(UISearchBar*)bar {
    [self ios32Tell:_cmd with:bar and:nil];
}

- (void)searchBar:(UISearchBar*)bar textDidChange:(NSString*)text {
    if (!_active) [self setActive:YES animated:YES];
    [self ios32Tell:_cmd with:bar and:text];
    [self ios32ReloadFor:text];
}

- (void)searchBarSearchButtonClicked:(UISearchBar*)bar {
    [bar resignFirstResponder];
    [self ios32Tell:_cmd with:bar and:nil];
    [self ios32ReloadFor:bar.text];
}

- (void)searchBarCancelButtonClicked:(UISearchBar*)bar {
    bar.text = @"";
    [bar resignFirstResponder];
    [self ios32Tell:_cmd with:bar and:nil];
    [self setActive:NO animated:YES];
}

// The scope bar, which a guest can put buttons on and search by.
- (void)searchBar:(UISearchBar*)bar selectedScopeButtonIndexDidChange:(NSInteger)scope {
    if ([_delegate respondsToSelector:@selector(searchBar:selectedScopeButtonIndexDidChange:)]) {
        ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(
            _delegate, _cmd, bar, scope);
    }
    BOOL reload = YES;
    SEL ask = @selector(searchDisplayController:shouldReloadTableForSearchScope:);
    if ([_delegate respondsToSelector:ask]) {
        // A guest's BOOL, read as its byte; see guestBoolAsThisSides.
        reload = ((ios32::GuestBOOL (*)(id, SEL, id, NSInteger))objc_msgSend)(
                     _delegate, ask, (id)self, scope) != 0;
    }
    if (reload) [[self searchResultsTableView] reloadData];
}

@end

// The screen's fixed coordinate space, in the screen the guest is told.
//
// -[UIScreen fixedCoordinateSpace] (iOS 8) is the screen upright, the way a
// phone is held with its home button at the bottom, whichever way the
// interface is turned: 0,0 320x568 on an iPhone 5 of iOS 9 (tools/devprobe,
// fw.device.UIScreen). The screen's own space, -coordinateSpace, is the
// screen itself, whose -bounds the bridge answers in the told screen; the
// fixed one is an object of UIKit's, and it answered the host's display --
// 0,0 402x874 in the simulator, beside a told 320x568. So the guest is handed
// this instead (the arm for -fixedCoordinateSpace in msgSendBody), which
// answers in the told screen: its bounds the told screen upright, and a
// point or a rectangle turned between it and the guest's screen by the way
// the guest is told it is turned.
//
// A guest's view is measured in its window, which is the told screen's own
// coordinates: a guest's window is made the size of the screen it is told
// and put at its corner, and the launcher fits it to the display with a
// transform the guest never sees. A view in no window is measured in the
// view at the top of its tree, as UIKit measures it against a screen. -[UIView convertPoint:toCoordinateSpace:]
// and its kin do not ask a space they do not know (measured on Mac
// Catalyst's UIKit), so UIView's own four are hooked to ask this one where
// it is the other space (installFixedSpaceConversions). The screen asks it
// -convertRect:fromCoordinateSpace: and -convertRect:toCoordinateSpace:,
// which are here.
//
// The turn, for a told screen that is wider than it is tall: with the home
// button on the right (UIInterfaceOrientationLandscapeRight, 3) the
// device's top edge is at the interface's left and its upright corner at
// the interface's bottom left, so fixed x is the screen's height less y and
// fixed y is x; with it on the left (LandscapeLeft, 4) the upright corner is
// at the top right, fixed x is y and fixed y is the screen's width less x.
// Upside down (2) turns a portrait screen half round; any other portrait
// screen is the fixed space itself. A landscape screen told no landscape is
// taken to be the first of the two, 3.
static void fixedSpaceTurn(int orientation, double screen_w, double screen_h, bool to_fixed,
                           double* x, double* y) {
    const double sx = *x, sy = *y;
    if (screen_w > screen_h) {
        if (orientation == 4) {
            if (to_fixed) { *x = sy; *y = screen_w - sx; }
            else { *x = screen_w - sy; *y = sx; }
        } else {
            if (to_fixed) { *x = screen_h - sy; *y = sx; }
            else { *x = sy; *y = screen_h - sx; }
        }
    } else if (orientation == 2) {
        *x = screen_w - sx;
        *y = screen_h - sy;
    }
}

@interface Ios32FixedCoordinateSpace : NSObject <UICoordinateSpace>
@end

@implementation Ios32FixedCoordinateSpace

// The told screen as -[UIScreen bounds] answers it, and the way the guest is
// told it is turned; false where no screen is told, and the host's own
// fixed space answers instead.
static bool ios32ToldScreen(double* w, double* h, int* orientation) {
    const char* spec = ios32::screenBoundsOverride();
    unsigned sw = 0, sh = 0;
    if (!spec || sscanf(spec, "%ux%u", &sw, &sh) != 2 || !sw || !sh) return false;
    *w = sw;
    *h = sh;
    *orientation = ios32::hostInterfaceOrientation();
    return true;
}

- (CGRect)bounds {
    double w = 0, h = 0;
    int o = 1;
    if (!ios32ToldScreen(&w, &h, &o)) return UIScreen.mainScreen.fixedCoordinateSpace.bounds;
    return CGRectMake(0, 0, std::min(w, h), std::max(w, h));
}

// The view a view is measured in at the top: its window, where it is in one.
static UIView* ios32Top(UIView* view) {
    UIView* top = view;
    while (top.superview) top = top.superview;
    return top;
}

// A point of `other` in the told screen's own coordinates, and back.
- (CGPoint)ios32ScreenPoint:(CGPoint)p of:(id<UICoordinateSpace>)other {
    if (other == (id)self) {
        double w = 0, h = 0, x = p.x, y = p.y;
        int o = 1;
        if (ios32ToldScreen(&w, &h, &o)) fixedSpaceTurn(o, w, h, false, &x, &y);
        return CGPointMake(x, y);
    }
    if ([(id)other isKindOfClass:[UIView class]])
        return [(UIView*)other convertPoint:p toView:ios32Top((UIView*)other)];
    if ([(id)other isKindOfClass:[UIScreen class]]) return p;
    return [other convertPoint:p toCoordinateSpace:UIScreen.mainScreen.coordinateSpace];
}

- (CGPoint)ios32Point:(CGPoint)p ofTheScreenIn:(id<UICoordinateSpace>)other {
    if (other == (id)self) {
        double w = 0, h = 0, x = p.x, y = p.y;
        int o = 1;
        if (ios32ToldScreen(&w, &h, &o)) fixedSpaceTurn(o, w, h, true, &x, &y);
        return CGPointMake(x, y);
    }
    if ([(id)other isKindOfClass:[UIView class]])
        return [(UIView*)other convertPoint:p fromView:ios32Top((UIView*)other)];
    if ([(id)other isKindOfClass:[UIScreen class]]) return p;
    return [other convertPoint:p fromCoordinateSpace:UIScreen.mainScreen.coordinateSpace];
}

- (CGPoint)convertPoint:(CGPoint)point toCoordinateSpace:(id<UICoordinateSpace>)other {
    return [self ios32Point:[self ios32ScreenPoint:point of:self] ofTheScreenIn:other];
}

- (CGPoint)convertPoint:(CGPoint)point fromCoordinateSpace:(id<UICoordinateSpace>)other {
    return [self ios32Point:[self ios32ScreenPoint:point of:other] ofTheScreenIn:self];
}

// A rectangle by its corners: every turn here is a quarter or a half, so
// the four come out the corners of a rectangle again.
- (CGRect)ios32Rect:(CGRect)r to:(BOOL)to other:(id<UICoordinateSpace>)other {
    const CGPoint corners[4] = {r.origin, CGPointMake(CGRectGetMaxX(r), r.origin.y),
                                CGPointMake(r.origin.x, CGRectGetMaxY(r)),
                                CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))};
    CGFloat x0 = CGFLOAT_MAX, y0 = CGFLOAT_MAX, x1 = -CGFLOAT_MAX, y1 = -CGFLOAT_MAX;
    for (const CGPoint& c : corners) {
        const CGPoint p = to ? [self convertPoint:c toCoordinateSpace:other]
                             : [self convertPoint:c fromCoordinateSpace:other];
        x0 = std::min(x0, p.x);
        y0 = std::min(y0, p.y);
        x1 = std::max(x1, p.x);
        y1 = std::max(y1, p.y);
    }
    return CGRectMake(x0, y0, x1 - x0, y1 - y0);
}

- (CGRect)convertRect:(CGRect)rect toCoordinateSpace:(id<UICoordinateSpace>)other {
    return [self ios32Rect:rect to:YES other:other];
}

- (CGRect)convertRect:(CGRect)rect fromCoordinateSpace:(id<UICoordinateSpace>)other {
    return [self ios32Rect:rect to:NO other:other];
}

@end

// A table's data source as the guest gave it.
//
// Today's UITableView can answer -dataSource with an object of UIKit's own
// standing in front of the one it was given: a UITableViewController gives its
// table a _UIFilteredDataSource around itself wherever the table has no data
// source of its own (measured on Mac Catalyst 26.7: made by -initWithStyle:,
// and by -setTableView: with a table that has none), and a guest of this era
// asks for the data source to send it its own methods -- a cell that sends its
// table's one of the app's selectors stops there as an unknown selector.
//
// The stand-in forwards: what it does not answer itself goes on to the one
// behind it, which NSObject's -forwardingTargetForSelector: names. So the
// object behind is asked of that, which is published, rather than read out of
// the stand-in's ivars, which are not. Only where what the table answers is
// not what the guest gave it (`gave`, which the bridge notes as the guest sends
// -setDataSource:, by its address alone), is not nil, and is a class that
// forwards differently from NSObject; and only where what it names is another
// object, not the table, one the bridge can ask (`askable`), which answers the
// table's own question. Otherwise the table's answer is the guest's.
static char kIos32GuestDataSource;
static id Ios32DataSourceBehind(id given, id table, id gave, BOOL (^askable)(id)) {
    if (!given || given == gave) return given;
    static const SEL forwards = @selector(forwardingTargetForSelector:);
    static const IMP plain = class_getMethodImplementation([NSObject class], forwards);
    Class cls = object_getClass(given);
    if (!class_respondsToSelector(cls, forwards) || class_getMethodImplementation(cls, forwards) == plain)
        return given;
    const SEL rows = @selector(tableView:numberOfRowsInSection:);
    id behind = [given forwardingTargetForSelector:rows];
    if (!behind || behind == given || behind == table || (askable && !askable(behind)) ||
        ![behind respondsToSelector:rows])
        return given;
    return behind;
}

// The era's page turn, run by this side: the picture of the old page, `page`,
// taken off `v` under a curl or a flip in the direction +setAnimationTransition:
// forView:cache: named (`kind`, a UIViewAnimationTransition from 1 to 4), over
// `seconds`, eased in and out. Through UIKit's own transition, +transitionWithView:
// with the curl or flip option, which is the published way to the
// CATransition the era's call made: measured on Mac Catalyst 26.7, it puts on
// the view's layer a transition of the same type, direction, length and
// timing as the old call does today -- the types that are in no header, page
// curl and its reverse and the flip, which this used to name itself.
//
// Taps go through while it runs, as they did through the bare CATransition
// this side added before; and the length, the curve and the options are its
// own even where it is begun inside an animation block of the guest's that is
// still open, which would otherwise lend it its own (measured: a two-second
// block made it two seconds). Its completion is UIKit's and is told nothing
// of the guest's: the guest's own block, whose transition UIKit was told was
// none, ends as it would have.
static void Ios32TurnTheEraPage(UIView* v, UIView* page, int kind, double seconds) {
    const UIViewAnimationOptions how = kind == 1   ? UIViewAnimationOptionTransitionFlipFromLeft
                                       : kind == 2 ? UIViewAnimationOptionTransitionFlipFromRight
                                       : kind == 3 ? UIViewAnimationOptionTransitionCurlUp
                                                   : UIViewAnimationOptionTransitionCurlDown;
    [UIView transitionWithView:v
                      duration:seconds
                       options:how | UIViewAnimationOptionCurveEaseInOut |
                               UIViewAnimationOptionAllowUserInteraction |
                               UIViewAnimationOptionOverrideInheritedDuration |
                               UIViewAnimationOptionOverrideInheritedCurve |
                               UIViewAnimationOptionOverrideInheritedOptions
                    animations:^{
                        [page removeFromSuperview];
                    }
                    completion:nil];
}

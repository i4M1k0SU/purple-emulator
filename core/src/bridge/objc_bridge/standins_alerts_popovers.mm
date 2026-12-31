// Part of core/src/bridge/objc_bridge.mm: stand-in classes: the nib owner, the host window, UIAlertView, UIActionSheet and UIPopoverController.
// File's Owner while a guest's main nib is loaded.
//
// An app from before iOS 4 names no delegate class at all: UIApplicationMain
// is passed nil and the delegate comes out of the nib, wired to the `delegate`
// outlet on File's Owner -- which UIKit makes the UIApplication itself. Using
// the real one here would quietly replace the host launcher's own delegate,
// so the outlet is caught on something of ours and the guest's delegate read
// back off it.
//
// Every other outlet goes to the guest's own application, where it made one:
// the File's Owner of its main nib was that object, and an application
// subclass declares outlets of its own. One such subclass has a `window`, and
// caught here with nothing to put it in, the nib raises "not key value
// coding-compliant for the key window" and the app never launches.
@interface Ios32NibOwner : NSObject {
    id _delegate;
}
@property(nonatomic, readonly) id delegate;
@property(nonatomic, assign) id application;
// Told the moment the nib connects the outlet. The application's delegate is
// the guest's from then on, as it was on a phone: the nib loader makes every
// connection before it sends a single -awakeFromNib, so a controller's
// -awakeFromNib that asks [[UIApplication sharedApplication] delegate] finds
// it. See loadMainNib.
@property(nonatomic, copy) void (^connected)(id delegate);
@end

@implementation Ios32NibOwner
- (void)setDelegate:(id)delegate {
    if (_delegate == delegate) return;
    [_delegate release];
    _delegate = [delegate retain];
    if (self.connected) self.connected(delegate);
}
- (id)delegate {
    return _delegate;
}
- (void)setValue:(id)value forUndefinedKey:(NSString*)key {
    if (!self.application) return;
    @try {
        [self.application setValue:value forKey:key];
    } @catch (NSException* e) {
        NSLog(@"ios32: the main nib's outlet %@ has nowhere to go on %s",
              key, object_getClassName(self.application));
    }
}
- (id)valueForUndefinedKey:(NSString*)key {
    if (!self.application) return nil;
    @try {
        return [self.application valueForKey:key];
    } @catch (NSException*) {
        return nil;
    }
}
@end

// Every main-nib owner made, kept for the life of the process, as UIKit's
// File's Owner -- the UIApplication -- was. An outlet the nib connects to File's
// Owner holds it without retaining: a UIWebView's `delegate` is one, and it
// pointed at an owner that went at the first drain after the launch. The web
// view's first navigation then asked the freed block whether it answered
// -webView:shouldStartLoadWithRequest:navigationType: and read garbage as its
// class. Thirty-two bytes a launch; the session's end clears what it points at.
static NSMutableArray* mainNibOwners() {
    static NSMutableArray* owners = [[NSMutableArray alloc] init];
    return owners;
}

// Defined with the era's views, below the dialogue window; see
// Ios32LabelWatcher.
@class Ios32LabelWatcher;

// UIAlertView, on top of the class that replaced it.
//
// An app of this era has no other way to say that something went wrong, and
// UIKit no longer answers the message at all: UIAlertView raises for anything
// scene-based, which the launcher is, so the guest's every error path ended in
// an exception rather than in a dialogue. The name is bound here instead. What
// the guest sees is the API it was written against -- button indices, the
// delegate callbacks, the title it reads back -- and what the user sees is a
// UIAlertController.
//
// A UIView rather than an NSObject, because the guest is entitled to subclass
// this and lay out inside it; the alert on screen is the controller's, but a
// subclass that adds a field to its own view hierarchy must still find the
// methods it is calling.
//
// And a UIView with the subviews the era's alert had, because guests read
// them. A UIAlertView of iOS 2 to 6 held its title label, its message label
// and a view for each button as its own subviews, in that order, and
// -addButtonWithTitle: appended one; a delegate's -willPresentAlertView:
// walked them to restyle the text or move the buttons, a subclass read its
// own, and a guest put a text field, a spinner, a label or a picture in with
// -addSubview:. The stand-in had none: a guest that indexed it raised
// objectAtIndex: on the empty array, and one that walked it found nothing it
// expected. So it holds
// views of its own in the era's order -- a UILabel for each text and, for
// each button, a UIButton of a class of the stand-ins' own (Ios32AlertButton),
// never one of UIKit's private views -- and what the guest leaves in them when
// the delegate has been told is what the controller is built from, and what
// it does to them while the alert is up is followed where a controller can
// follow it. See -show, Ios32LabelWatcher and Ios32AlertButton.
@interface Ios32AlertView : UIView {
    NSMutableArray* _titles;
    UIAlertController* _shownController;
    // The alert's text fields, one for each its style has, from the moment
    // the style is set: see -setAlertViewStyle:.
    NSMutableArray* _fields;
    // Subview 0 and subview 1, holding the title and the message: the text
    // lives in them, so a guest's change to either is the alert's.
    UILabel* _titleLabel;
    UILabel* _bodyTextLabel;
    // A view for each title in _titles, at the same index, which _titles
    // numbers; each is a subview, in the order its button was added.
    NSMutableArray* _buttons;
    BOOL _runsModal;
    // From the moment -show tells the delegate until the controller is up:
    // a -show sent from inside -willPresentAlertView: is not a second alert.
    BOOL _presenting;
    // From the moment the guest's own dismissal tells the delegate the alert
    // will go until it has gone: a press, or a second dismissal, meanwhile is
    // nothing. See -dismissWithClickedButtonIndex:animated:.
    BOOL _dismissing;
    // Whether the delegate has heard -didPresentAlertView: for the
    // controller that is up: once, from the presentation's end or from
    // whatever ends the alert before that. See -ios32SayPresented.
    BOOL _saidPresented;
    // The labels' watcher while the alert is up; see Ios32LabelWatcher.
    Ios32LabelWatcher* _watcher;
    // The delegate, a weak reference of the runtime's, and whether the alert
    // retains it as well (under the switch alone). See Ios32NameDelegate.
    id _delegate;
    BOOL _delegateKept;
}
@property(nonatomic, copy) NSString* title;
@property(nonatomic, copy) NSString* message;
// Weak, as UIAlertView's was: its accessors are the alert's own, through the
// runtime. See Ios32NameDelegate.
@property(nonatomic, assign) id delegate;
@property(nonatomic, assign) NSInteger cancelButtonIndex;
@property(nonatomic, assign) NSInteger alertViewStyle;
@end

// The window every dialogue a guest raises is put up in.
//
// It began as somewhere to raise an alert from when the guest's own window was
// no help. An app of this era made its window with -initWithFrame: and hung
// its views straight off it, so that window -- which is the key one -- answers
// nil for a root view controller, and -presentViewController: needs one. Every
// alert every guest raised was dropped on that nil. Where that alert is "Game
// Over", the game ended and never said so.
//
// It is now where they all go, and resolution is why. A guest's window is
// scaled to fill a modern display -- GuestTransition.resting puts a uniform
// CGAffineTransform on it, which is what lets the guest go on hit-testing in
// the 320x480 it was built for -- and UIKit rasterises a view hierarchy at its
// own scale before that transform magnifies it. So a UIAlertController
// presented inside the guest's window is laid out across 320 points, drawn for
// them, and then blown up by about a quarter: soft, and beside the launcher's
// own crisp text obviously so. The old rule made that a coin toss. An app with
// no root view controller had its alerts come up here, and they looked right;
// an app with one had its alerts found inside the guest's window, and they
// looked wrong. The same dialogue at two resolutions, decided by a detail of
// how the app happened to build its window.
//
// A window of the bridge's own, rather than the launcher's root: the guest's
// window sits above the launcher's, so an alert presented down there comes up
// underneath the guest and is as invisible as none at all. It carries no
// transform, which is the whole point -- this is the host's own geometry, and
// what is presented into it is drawn at the display's resolution.
//
// Untouchable while it is holding nothing, so the guest keeps every touch it
// would otherwise have had -- an alert-level window over the game would
// otherwise swallow the lot. UIKit's own dimming view takes them back for as
// long as something is really up.
//
// And it says when what it holds changes. The launcher's way out is in front
// of this window, and where a screen in it reaches the way out's place -- the
// camera, full screen, whose switch is in that corner -- the way out is
// pressed as it is over the guest's picture, so a tap there is the screen's
// (WayOutOverHostScreens in ios32/GuestChrome.swift). A presentation's
// container is added to this window as it begins and taken out as its
// dismissal ends, and a turn or a new size lays the window out: each says so
// (Ios32DialogueWindowChangedNotification, ios32/host_windows.h), a turn of
// the main queue later -- by which UIKit has given what came in the frame its
// animation ends at -- and once for whatever happened in that turn.
@interface Ios32HostWindow : UIWindow {
    // A word that what this window holds changed is on its way.
    BOOL _ios32ChangeToSay;
}
@end

@implementation Ios32HostWindow
- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    if (!self.rootViewController.presentedViewController) return nil;
    return [super hitTest:point withEvent:event];
}
- (void)ios32SayWhatItHoldsChanged {
    if (_ios32ChangeToSay) return;
    _ios32ChangeToSay = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        _ios32ChangeToSay = NO;
        [NSNotificationCenter.defaultCenter
            postNotificationName:Ios32DialogueWindowChangedNotification()
                          object:self];
    });
}
- (void)didAddSubview:(UIView*)subview {
    [super didAddSubview:subview];
    [self ios32SayWhatItHoldsChanged];
}
- (void)willRemoveSubview:(UIView*)subview {
    [super willRemoveSubview:subview];
    [self ios32SayWhatItHoldsChanged];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self ios32SayWhatItHoldsChanged];
}
@end

// IOS32_HOST_SCREENS; defined below, with the screens of the host's it is for.
static bool Ios32HostScreensWanted(void);

// The part of `host` the dialogue window is given: the whole scene, or, where
// the launcher says so, the rest of it beside the column of iOS 27.1's
// vertical bar or below the band across the top the launcher's navigation bar
// shares with the status bar. The launcher's way out is an item of that bar
// there, in the launcher's window at the back, and this window is in front of
// that one, so a guest's notice -- whose dimming takes every touch in the
// window, and which is often the first thing an app whose server is gone puts
// up -- covered the way out and left nothing to leave by. What is put up here
// is the guest's, and the guest's screen is in the rest of the scene; the
// column and the band are the system's. Read off the launcher's window at
// Ios32ChromeWindowLevel(), under Ios32DialogueRoomKey(), so that the bridge
// and the launcher share no symbol for it (ios32/host_windows.h).
static CGRect Ios32DialogueRoom(UIWindowScene* host) {
    const CGRect whole = host.coordinateSpace.bounds;
    for (UIWindow* w in host.windows) {
        if (w.hidden || w.windowLevel != Ios32ChromeWindowLevel()) continue;
        id room = [w.layer valueForKey:Ios32DialogueRoomKey()];
        if (![room isKindOfClass:NSValue.class]) continue;
        const CGRect r = CGRectIntersection([(NSValue*)room CGRectValue], whole);
        if (!CGRectIsNull(r) && r.size.width >= 1 && r.size.height >= 1) return r;
    }
    return whole;
}

// What the dialogue window has been asked to take down and still has up.
//
// UIKit does not always start a dismissal at the call. Asked for from inside
// the completion of the presentation it ends -- a delegate that takes its
// alert down from its own -didPresentAlertView:, because the alert only covered
// a wait -- it is put off, and until it starts the controller says it is not
// being dismissed. So the sheet the guest showed on the line after was
// presented from the alert that was about to go. The alert went, the sheet
// stayed on the screen with nothing presenting it, and as the window then held
// nothing by its own account, every touch on the sheet went through to the
// guest. On an iPhone 5 (tools/devprobe's alert_then_sheet) the sheet takes the
// alert's place, and the delegates hear that the alert went and then that the
// sheet is up.
//
// So a controller of that window is marked from the dismissal's call to its
// end; Ios32HostPresenter does not present from one that is marked; and a
// presentation from the controller under it, which UIKit would refuse for one
// that has something up, is kept until the end and made then. One whose own
// dismissal is asked for before that is never made, and its dismissal ends at
// once. All of it is in the two hooks of bindClasses, so whatever is presented
// in the window goes by it: the dialogues, the pickers and the popovers.
static char kIos32AskedToGo;      // on the controller going: what waits for it
static char kIos32WaitsForAGoing; // on the controller waiting

static bool Ios32IsAskedToGo(UIViewController* vc) {
    return vc && objc_getAssociatedObject(vc, &kIos32AskedToGo) != nil;
}

// The dismissal of `asked` is on its way to UIKit, with `*done` to call at its
// end, which the mark's own end is put round. False where the dismissal is not
// UIKit's to make, `asked` being a controller that waits: it is not presented
// any more, and `*done` is called on the next turn.
static bool Ios32NoteADismissal(UIViewController* asked, void (^*done)(void)) {
    if (!asked || ![NSThread isMainThread]) return true;
    void (^const asked_for)(void) = [[*done copy] autorelease];
    if (objc_getAssociatedObject(asked, &kIos32WaitsForAGoing) && !asked.presentingViewController) {
        objc_setAssociatedObject(asked, &kIos32WaitsForAGoing, nil, OBJC_ASSOCIATION_RETAIN);
        if (asked_for) dispatch_async(dispatch_get_main_queue(), asked_for);
        return false;
    }
    UIViewController* const going = asked.presentedViewController ?: asked;
    if (Ios32IsAskedToGo(going) || !going.presentingViewController ||
        ![going.viewIfLoaded.window isKindOfClass:Ios32HostWindow.class])
        return true;
    NSMutableArray* const waiting = [NSMutableArray array];
    objc_setAssociatedObject(going, &kIos32AskedToGo, waiting, OBJC_ASSOCIATION_RETAIN);
    *done = [[^{
        objc_setAssociatedObject(going, &kIos32AskedToGo, nil, OBJC_ASSOCIATION_RETAIN);
        if (asked_for) asked_for();
        for (void (^present)(void) in waiting) present();
    } copy] autorelease];
    return true;
}

// Whether the presentation of `shown` from `by` has to wait for what `by` has
// up to go: it is asked again then, if its session is still on.
static bool Ios32WaitsForADismissal(UIViewController* by, UIViewController* shown, BOOL animated,
                                    void (^done)(void)) {
    UIViewController* const up = by.presentedViewController;
    if (!shown || ![NSThread isMainThread] || up.isBeingDismissed) return false;
    NSMutableArray* const waiting = objc_getAssociatedObject(up, &kIos32AskedToGo);
    if (!waiting) return false;
    objc_setAssociatedObject(shown, &kIos32WaitsForAGoing, @YES, OBJC_ASSOCIATION_RETAIN);
    ios32::ObjCBridge* const bridge = ios32::ObjCBridge::live();
    void (^const then)(void) = [[done copy] autorelease];
    [waiting addObject:[[^{
        if (!objc_getAssociatedObject(shown, &kIos32WaitsForAGoing)) return;
        objc_setAssociatedObject(shown, &kIos32WaitsForAGoing, nil, OBJC_ASSOCIATION_RETAIN);
        if (bridge != ios32::ObjCBridge::live() ||
            (bridge && (bridge->isShutDown() || bridge->isDead())))
            return;
        [by presentViewController:shown animated:animated completion:then];
    } copy] autorelease]];
    NSLog(@"ios32: %s is put up once %s, which was asked to go, has gone",
          object_getClassName(shown), object_getClassName(up));
    return true;
}

// The one answer to "present this over the guest, on the host's side".
//
// Everything modal this bridge stands in for comes through here: the alert
// substitution, and the share sheet. Deliberately one function and not three
// -- the share sheet reached the screen by presenting from the guest's own
// controller, the alert by searching for a key window, and the launch spinner
// from a window of the launcher's, and only the last of those was at the
// display's resolution. Three routes is how that happens.
static UIViewController* Ios32HostPresenter(void) {
    // The scene the launcher is showing, chosen the way adoptWindow chooses it
    // and for the same reason: a guest that names its display raises a scene
    // of its own, and a dialogue put on that one is drawn nowhere.
    UIWindowScene* host = nil;
    NSArray<UIScene*>* scenes =
        UIApplication.sharedApplication.connectedScenes.allObjects;
    for (UIScene* scene in scenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive &&
            scenes.count > 1) {
            continue;
        }
        host = (UIWindowScene*)scene;
        break;
    }
    if (!host) return nil;
    // Kept per scene rather than per process, for the same reason the window
    // transform is: the launcher runs one guest after another, and the scene
    // the last one was on is not the one this dialogue belongs over.
    static Ios32HostWindow* over = nil;
    if (over.windowScene != host) {
        [over release];
        over = [[Ios32HostWindow alloc] initWithWindowScene:host];
        // Over the guest and over everything the guest can raise, and under
        // the launcher's way out and nothing else. It was over that too until
        // the apps whose servers are gone were tried: their alert is a notice
        // that the service has ended and its one button leaves for the App
        // Store, so a way out underneath it is no way out at all. See
        // ios32/host_windows.h, which is where the three levels are written
        // down together and where that argument is kept.
        over.windowLevel = Ios32DialogueWindowLevel();
        over.backgroundColor = UIColor.clearColor;
        UIViewController* root = [[UIViewController alloc] init];
        root.view.backgroundColor = UIColor.clearColor;
        over.rootViewController = root;
        [root release];
        over.hidden = NO;
    }
    // Re-fitted every time rather than once at the end of -init. The launcher
    // turns to suit the app a whole boot after this window could first have
    // been made -- see LauncherModel.boot -- so the bounds it was built with
    // are the ones from before the rotation. The scene's, less a vertical
    // bar's column or a band across the top the way out is in: see
    // Ios32DialogueRoom.
    over.frame = Ios32DialogueRoom(host);
    // Not made key here, which is not the same as never being key. The guest's
    // window holds it while this one is empty, so a guest's own text fields go
    // on working; UIKit takes it for this window by itself if something
    // presented into it asks for the keyboard, which is how its own private
    // alert window has always behaved.
    //
    // The top of what is up, short of one on its way down: a guest that
    // dismisses a screen of the host's and presents the next on the line
    // after -- a picker, then the composer that shares the picture -- would
    // have the second presented from the first as it goes, and what a
    // controller on its way down has presented goes down with it. From the
    // one under it, the presentation is put off until the dismissal is over,
    // as UIKit puts off any asked for in a transition (see
    // noteWaitingPresentation), and one whose dismissal UIKit has put off has
    // not started down yet and is about to: see Ios32NoteADismissal. Not under
    // IOS32_HOST_SCREENS=0, which keeps the walk as it was.
    UIViewController* vc = over.rootViewController;
    while (UIViewController* up = vc.presentedViewController) {
        if ((up.isBeingDismissed || Ios32IsAskedToGo(up)) && Ios32HostScreensWanted()) break;
        vc = up;
    }
    return vc;
}

// The style a screen the guest presents is put up in: full screen, which is
// what every presentation was before iOS 13 made the page sheet the default.
// Every place that presents for the guest asks here, so they cannot disagree.
//
// Except a controller that asks to be over the full screen, which is left
// over it. That is a screen meaning to leave the one underneath showing, and
// full screen takes the one underneath off the window. The launcher's own
// stand-ins are such screens: Game Center's, which is see-through and only
// holds the guest's place while its alert is up on the host's side, and the
// share stand-in, which the share sheet comes up on top of. Made full screen,
// the guest's picture went and the alert stood on black. A guest of iOS 8 or
// later that chose the style for itself asks for the same thing, and gets it.
//
// The style the guest asked for is kept on the controller first
// (kIos32AskedPresentationStyle): whether a presented controller takes the
// status bar from the one underneath is that style's to say, as it was on the
// device -- see presentedTakesTheBar. Kept again only where it is not the full
// screen this made it last time: a controller presented a second time still
// has the style the guest gave it, not this one's.
//
// One nobody gave a style reads as a sheet since iOS 13 (the page sheet; Mac
// Catalyst says the form sheet), not as "automatic", and was the full screen
// before; what tells it from one that asked for the sheet is that the setter was
// never sent (Ios32NoteTheStyleSaid).
static char kIos32AskedPresentationStyle;
static char kIos32StyleSaid;

static void Ios32NoteTheStyleSaid(UIViewController* vc) {
    objc_setAssociatedObject(vc, &kIos32StyleSaid, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void Ios32PresentFullScreen(UIViewController* vc) {
    UIModalPresentationStyle style = vc.modalPresentationStyle;
    if ((style == UIModalPresentationPageSheet || style == UIModalPresentationFormSheet) &&
        !objc_getAssociatedObject(vc, &kIos32StyleSaid))
        style = UIModalPresentationAutomatic;
    if (style != UIModalPresentationFullScreen ||
        !objc_getAssociatedObject(vc, &kIos32AskedPresentationStyle)) {
        objc_setAssociatedObject(vc, &kIos32AskedPresentationStyle, @(style),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (style == UIModalPresentationFullScreen ||
        style == UIModalPresentationOverFullScreen) {
        return;
    }
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
}

// Set on a controller of the guest's as it is presented, to a table that
// holds the controller it is presented on and does not keep it; see
// Ios32MarkGuestPresented and Ios32StandsAsItIs.
static char kIos32GuestPresented;
// And to one that holds the view the presenter's view was in then; see
// Ios32ToldSuperview.
static char kIos32PresentedIn;

namespace ios32 {
namespace {
void Ios32AGuestTurnsAView(UIWindow* window);  // in run_loop_chrome.mm
}
}  // namespace ios32

// The view a guest's presentation is made over, as the guest last left it:
// its transform, the size of its bounds and its centre. Kept so that a
// quarter turn the guest put on that view can be put back when UIKit's
// dismissal returns the view level; see Ios32PutBackPresentersTurn.
//
// Hung on the view and on the presented controller, by association, so
// either can be asked for it; it holds both weakly, since the guest lets go
// of each when it likes. `ios32_guestSetIt` is YES from the moment the guest
// sends the view a shape until that shape has been read back, a turn of the
// main queue later.
@interface Ios32PresenterTurn : NSObject {
@public
    id ios32_view;
    id ios32_shown;
    CGAffineTransform ios32_transform;
    CGSize ios32_size;
    CGPoint ios32_centre;
    BOOL ios32_guestSetIt;
    BOOL ios32_watching;
}
@end

// How many are alive, which is what a guest's send is asked before anything
// else: with none, no view is looked at. See Ios32GuestSetAPresentersView.
static std::atomic<int> g_ios32_presenter_turns{0};
static char kIos32PresenterTurnOfView;
static char kIos32PresenterTurnOfShown;

@implementation Ios32PresenterTurn
- (instancetype)init {
    if ((self = [super init])) g_ios32_presenter_turns.fetch_add(1, std::memory_order_relaxed);
    return self;
}
- (void)dealloc {
    objc_storeWeak(&ios32_view, nil);
    objc_storeWeak(&ios32_shown, nil);
    g_ios32_presenter_turns.fetch_sub(1, std::memory_order_relaxed);
    [super dealloc];
}
@end

// Reads the view as it is now into what is kept of it.
static void Ios32ReadPresentersView(Ios32PresenterTurn* kept) {
    @autoreleasepool {
        UIView* view = objc_loadWeak(&kept->ios32_view);
        if (!view) return;
        kept->ios32_transform = view.transform;
        kept->ios32_size = view.bounds.size;
        kept->ios32_centre = view.center;
        kept->ios32_guestSetIt = NO;
    }
}

// Keeps the presenter's view as it is, as a presentation of the guest's on
// it is recorded. Once for a presentation, however many of the places that
// record it come by.
//
// The view UIKit takes out, which is that of the outermost controller round the
// one that presents: a page in a navigation controller presents, and it is the
// navigation controller's view that comes back level (fw.back.* in tools/devprobe).
static void Ios32KeepPresentersTurn(UIViewController* shown, UIViewController* presenter) {
    if (!shown || !presenter || ![NSThread isMainThread]) return;
    while (presenter.parentViewController) presenter = presenter.parentViewController;
    @autoreleasepool {
        UIView* view = presenter.viewIfLoaded;
        if (!view) return;
        Ios32PresenterTurn* kept = objc_getAssociatedObject(view, &kIos32PresenterTurnOfView);
        if (kept && objc_loadWeak(&kept->ios32_shown) == shown) return;
        kept = [[Ios32PresenterTurn alloc] init];
        objc_storeWeak(&kept->ios32_view, view);
        objc_storeWeak(&kept->ios32_shown, shown);
        Ios32ReadPresentersView(kept);
        objc_setAssociatedObject(view, &kIos32PresenterTurnOfView, kept,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(shown, &kIos32PresenterTurnOfShown, kept,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [kept release];
    }
}

// The guest has sent `receiver` a -setTransform:, -setBounds:, -setFrame: or
// -setCenter:. Where `receiver` is a view whose shape is kept, what is kept
// follows the guest: the view is read again once the send is done, so that
// what is put back later is always the last thing the guest itself made of
// it, and a shape the guest gives the view after UIKit has returned it is
// never written over. Called from msgSend, only while a shape is kept at
// all. A Unity 3 game turns its GL view after its film is up, so the shape
// recorded with the presentation is the upright one and this is how the
// turn comes to be kept.
static void Ios32GuestSetAPresentersView(id receiver) {
    if (!receiver || ![NSThread isMainThread]) return;
    Ios32PresenterTurn* kept = objc_getAssociatedObject(receiver, &kIos32PresenterTurnOfView);
    if (!kept || kept->ios32_guestSetIt) return;
    kept->ios32_guestSetIt = YES;
    [kept retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        Ios32ReadPresentersView(kept);
        [kept release];
    });
}

// Where a presenter's view came back, for the log: its frame, its bounds,
// whether it is turned, and what holds it up to the window. UIKit puts the
// view back into the container it lives in, and that is where a picture on
// its side starts: it can come back level where the guest had turned it,
// or into a wrapper the launcher turned while it was out of the window (see
// GuestTransition.furnitureToTurn). `what` names the view's part.
static void Ios32SayHowAPresenterCameBack(const char* what, UIViewController* by) {
    UIView* back = by.isViewLoaded ? by.view : nil;
    NSMutableString* chain = [NSMutableString string];
    for (UIView* up = back.superview; up && chain.length < 400; up = up.superview) {
        [chain appendFormat:@" < %s %@%s", object_getClassName(up),
                            NSStringFromCGSize(up.bounds.size),
                            CGAffineTransformIsIdentity(up.transform) ? "" : " turned"];
    }
    NSLog(@"ios32: %s came back as %s %@ bounds %@%s%@", what,
          back ? object_getClassName(back) : "nothing", NSStringFromCGRect(back.frame),
          NSStringFromCGSize(back.bounds.size),
          back && !CGAffineTransformIsIdentity(back.transform) ? " turned" : "", chain);
}

// Puts the guest's quarter turn back on a presenter's view that UIKit's
// dismissal returned level, and lets go of what was kept: the presentation
// is over.
//
// Today's UIKit takes a full-screen presenter's view out of the window and,
// at the dismissal, puts it back at the shape of what holds it, level. A
// view the guest had turned itself -- a quarter rotation and bounds the long
// side across, in the upright window of an app that turns its own world --
// comes back upright with nothing to say the guest should turn it again: on
// its device nothing took the turn off. A guest that turns its GL view while
// its opening film is up had, after the film, its drawable squeezed into the
// upright view and its picture on its side, its buttons out from under the
// finger. The transform, the bounds and the
// centre are put back through the view's own setters, which is what a view
// of the era heard. Which views is aPresentersTurnIsPutBack's to say; what
// the guest has set since is the guest's (see Ios32GuestSetAPresentersView).
//
// While the page is still `going`, the view is behind it already and is seen: the
// turn is put back then, and what was kept is kept until the end.
static void Ios32PutBackPresentersTurn(Ios32PresenterTurn* kept, UIView* view,
                                       UIViewController* shown, bool going) {
    const CGAffineTransform was = kept->ios32_transform;
    const CGAffineTransform now = view.transform;
    const CGSize had = kept->ios32_size;
    const CGSize has = view.bounds.size;
    const bool back = ios32::aPresentersTurnIsPutBack(
        was.a, was.b, was.c, was.d, had.width, had.height, now.a, now.b, now.c, now.d,
        has.width, has.height, kept->ios32_guestSetIt);
    if (going && !back) return;
    const bool was_turned = !CGAffineTransformIsIdentity(was);
    static std::atomic<uint32_t> said{0};
    const bool say = (back || was_turned) && said.fetch_add(1, std::memory_order_relaxed) < 12;
    // Let go of first, so that the sends below are not taken for the guest's
    // own. A later presentation over the same view has kept its own by now,
    // and is left its association.
    Ios32PresenterTurn* const on_view = objc_getAssociatedObject(view, &kIos32PresenterTurnOfView);
    if (!going) {
        if (on_view == kept)
            objc_setAssociatedObject(view, &kIos32PresenterTurnOfView, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (shown)
            objc_setAssociatedObject(shown, &kIos32PresenterTurnOfShown, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (back) {
        const CGRect bounds = view.bounds;
        view.transform = was;
        view.bounds = CGRectMake(bounds.origin.x, bounds.origin.y, had.width, had.height);
        view.center = kept->ios32_centre;
        // What the page was turned for may have been the other landscape.
        ios32::Ios32AGuestTurnsAView(view.window);
        if (say) {
            NSLog(@"ios32: put the guest's quarter turn back on %s, which came back level "
                  @"at %@ from under a presentation: it is %@ turned again, as the guest "
                  @"left it",
                  object_getClassName(view), NSStringFromCGSize(has),
                  NSStringFromCGSize(had));
        }
    } else if (say) {
        NSLog(@"ios32: %s was %@ %@ under a presentation and came back %@ %@; left as it "
              @"is%s",
              object_getClassName(view), NSStringFromCGSize(had),
              NSStringFromCGAffineTransform(was), NSStringFromCGSize(has),
              NSStringFromCGAffineTransform(now),
              kept->ios32_guestSetIt ? ": the guest has set it since" : "");
    }
    // What a later presentation kept of this view was read while the turn
    // was off it.
    if (back && on_view && on_view != kept) Ios32ReadPresentersView(on_view);
}

// Looks, on the next turn of the main queue and then every twentieth of a second,
// whether the presentation is gone, and puts the turn back; again while it is still
// up or on its way down, a hundred times at most. No callback says a dismissal is over for every way
// one is asked: the deprecated selector takes no completion, and a guest's
// own completion is the guest's. Not after the session.
static void Ios32LookForPresentersTurn(Ios32PresenterTurn* kept, ios32::ObjCBridge* bridge,
                                       int tries) {
    [kept retain];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, tries == 100 ? 0 : NSEC_PER_SEC / 20),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            const bool same = ios32::ObjCBridge::live() == bridge && !bridge->isShutDown() &&
                              !bridge->isDead();
            UIViewController* shown = same ? objc_loadWeak(&kept->ios32_shown) : nil;
            UIView* view = same ? objc_loadWeak(&kept->ios32_view) : nil;
            const bool up = shown && (shown.presentingViewController != nil ||
                                      shown.isBeingDismissed || shown.isBeingPresented);
            if (same && view && up && tries > 1) {
                if (view.window) Ios32PutBackPresentersTurn(kept, view, shown, true);
                Ios32LookForPresentersTurn(kept, bridge, tries - 1);
            } else {
                kept->ios32_watching = NO;
                if (same && view && !up) Ios32PutBackPresentersTurn(kept, view, shown, false);
            }
        }
        [kept release];
    });
}

// A dismissal has been asked of `asked`, and is on its way to UIKit: the
// controller it has up, or `asked` itself where it has none. Where that is a
// presentation of the guest's made over a view whose shape is kept, the view
// is looked at again once the presentation is gone. From the two dismissals
// of UIViewController itself; see bindClasses.
static void Ios32WatchPresentersTurn(UIViewController* asked) {
    if (g_ios32_presenter_turns.load(std::memory_order_relaxed) <= 0) return;
    if (!asked || ![NSThread isMainThread]) return;
    ios32::ObjCBridge* bridge = ios32::ObjCBridge::live();
    if (!bridge || bridge->isShutDown() || bridge->isDead()) return;
    @autoreleasepool {
        UIViewController* shown = asked.presentedViewController ?: asked;
        Ios32PresenterTurn* kept = objc_getAssociatedObject(shown, &kIos32PresenterTurnOfShown);
        if (!kept || kept->ios32_watching) return;
        kept->ios32_watching = YES;
        Ios32LookForPresentersTurn(kept, bridge, 100);
    }
}

// The view a controller's view is in, as an app is told by -superview, where
// UIKit of today has put views of its own between; nil where the real answer
// stands.
//
// A window's root had its view straight in the window until iOS 13, for an app
// of any SDK. So had a presented controller, for an app linked before 8.0: not
// in the window but where its presenter's view had been, which UIKit takes away
// meanwhile (tools/devprobe's fw_presented_in). A page of a game goes back by a
// method of the game's view, sent to [self.view superview]; presented, it sent
// that to UIKit's UITransitionView.
//
// One that asked for a sheet is left with what it is in, though it is shown
// over the full screen: on an iPad that was a view the size of the sheet, and an
// app that reaches for it gives it another size.
static UIView* Ios32ToldSuperview(UIView* view) {
    static Class const transition = objc_getClass("UITransitionView");
    static Class const shadow = objc_getClass("UIDropShadowView");
    static IMP const superview_of = class_getMethodImplementation(UIView.class, @selector(superview));
    static IMP const next_of = class_getMethodImplementation(UIView.class, @selector(nextResponder));
    UIView* const real = ((id (*)(id, SEL))superview_of)(view, @selector(superview));
    const auto uikits = [](UIView* v) {
        Class const cls = object_getClass(v);
        return cls && (cls == transition || cls == shadow);
    };
    // IOS32_PRESENTED_IN=0 leaves the app with UIKit's.
    static const bool wanted = [] {
        const char* v = getenv("IOS32_PRESENTED_IN");
        return !v || *v != '0';
    }();
    if (!wanted || !real || !uikits(real) || !NSThread.isMainThread) return nil;
    UIViewController* const vc = ((id (*)(id, SEL))next_of)(view, @selector(nextResponder));
    if (![vc isKindOfClass:UIViewController.class]) return nil;
    UIWindow* const window = real.window;
    if (window && window.rootViewController == vc) return window;
    if (ios32::guestLinkedSdkTold() >= 8.0 || !objc_getAssociatedObject(vc, &kIos32GuestPresented))
        return nil;
    NSNumber* const asked = objc_getAssociatedObject(vc, &kIos32AskedPresentationStyle);
    if (ios32::guestIsPad() && asked && (asked.integerValue == UIModalPresentationPageSheet ||
                                         asked.integerValue == UIModalPresentationFormSheet))
        return nil;
    UIView* const was = [(NSHashTable*)objc_getAssociatedObject(vc, &kIos32PresentedIn) anyObject];
    return was ?: window;
}

// The app takes the view a dismissal is shown in out of its place, and with it the view
// of the controller that presented: they go together.
//
// From the line after an animated dismissal the presenter's view was in a view of
// UIKit's, put where it had been, for an app linked before 8.0, and an app that sends
// -removeFromSuperview to [self.view superview] there has taken both out for good
// (tools/devprobe's fw_presenter_within). Today's UIKit puts the presenter's view back
// where it was as the dismissal ends all the same, and a page of an app's that drew
// nothing lay over its menu from then on and took every touch. So it is taken out again
// then, unless the app has put it somewhere itself meanwhile (Ios32PutsAViewIn).
static char kIos32WentWithIt;
static void Ios32TakesTheTransitionOut(UIView* taken) {
    static Class const transition = objc_getClass("UITransitionView");
    if (object_getClass(taken) != transition || !NSThread.isMainThread || ios32::guestLinkedSdkTold() >= 8.0) return;
    for (UIView* v in taken.subviews) {
        UIViewController* const vc = (UIViewController*)v.nextResponder;
        if (![vc isKindOfClass:UIViewController.class] || !vc.presentedViewController.isBeingDismissed) continue;
        objc_setAssociatedObject(v, &kIos32WentWithIt, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [vc.transitionCoordinator animateAlongsideTransition:nil
                                                  completion:^(id<UIViewControllerTransitionCoordinatorContext>) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!objc_getAssociatedObject(v, &kIos32WentWithIt)) return;
                objc_setAssociatedObject(v, &kIos32WentWithIt, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [v removeFromSuperview];
            });
        }];
    }
}

// The app puts `view` into another itself.
static void Ios32PutsAViewIn(UIView* view) {
    if (objc_getAssociatedObject(view, &kIos32WentWithIt))
        objc_setAssociatedObject(view, &kIos32WentWithIt, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// The child of `container` that the uppermost page is in of those the app was
// told are in `container` itself, and nil where there is none.
//
// For an app that brings that page to the front as [page.view superview], in the
// window. A social library of 2009 has the ground of its pages in the view of the
// controller it presents them from. Where the system is not iPhone OS 3 it does as
// for iPhone OS 2: it puts that view back into the window, from which UIKit has
// taken it, and brings the page over it. iPhone OS 2 had a view of its own around
// the page to name. From iOS 4 on the library names the window to itself, which
// moves nothing, and the ground covers the page, on an iPhone 5 of iOS 9 too
// (tools/devprobe's fw_presenter_put_back). That is not followed.
static UIView* Ios32HolderOfAPageIn(UIView* container) {
    static IMP const next_of = class_getMethodImplementation(UIView.class, @selector(nextResponder));
    UIWindow* const window = [container isKindOfClass:UIWindow.class] ? (UIWindow*)container : nil;
    for (UIView* child in container.subviews.reverseObjectEnumerator) {
        for (UIView* v = child.subviews.lastObject; v; v = v.subviews.lastObject) {
            UIViewController* const vc = ((id (*)(id, SEL))next_of)(v, @selector(nextResponder));
            if (![vc isKindOfClass:UIViewController.class]) continue;
            if (vc != window.rootViewController && Ios32ToldSuperview(v) == container) return child;
            break;
        }
    }
    return nil;
}

// Keeps, weakly, the view that the view `shown` is presented over is in: that of
// the controller at the top of the presenter's, which UIKit presents from.
static void Ios32NotePresentedIn(UIViewController* shown, UIViewController* presenter) {
    UIViewController* top = presenter;
    while (UIViewController* const up = top.parentViewController) top = up;
    UIView* const over = top.viewIfLoaded;
    UIView* const in = over ? (Ios32ToldSuperview(over) ?: over.superview) : nil;
    NSHashTable* const kept =
        in ? [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory |
                                               NSPointerFunctionsObjectPointerPersonality]
           : nil;
    [kept addObject:in];
    objc_setAssociatedObject(shown, &kIos32PresentedIn, kept, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// How a see-through stand-in goes up, Game Center's screen or the song picker's: over
// the app, or full screen as the screens they stand for were.
//
// Full screen UIKit takes the presenter's view away while the screen is up, and what
// its delegate, told by then, finds above that view is UIKit's. A game keeps a
// controller for its song page whose view lies in its menu's, and takes
// [[self view] superview] out as it hears of the cancel; with its view left in place
// that was the menu, and the window was empty from then on. The menu is what the notice
// stands over meanwhile. Where the presenter's view is all there is, there would be
// nothing behind the notice, and it goes over the app.
static void Ios32PresentSeeThrough(UIViewController* shown, UIViewController* presenter) {
    static Class const standin = objc_getClass("Ios32GameCenterViewController");
    const UIModalPresentationStyle style = shown.modalPresentationStyle;
    if (![shown isKindOfClass:standin] ||
        (style != UIModalPresentationFullScreen && style != UIModalPresentationOverFullScreen))
        return;
    UIViewController* top = presenter;
    while (UIViewController* const up = top.parentViewController) top = up;
    UIView* const over = top.viewIfLoaded;
    UIView* const in = over.superview;
    const bool lies_in_another = in && ![in isKindOfClass:UIWindow.class] && !top.presentingViewController &&
                                 over.window.rootViewController != top;
    shown.modalPresentationStyle = lies_in_another ? UIModalPresentationFullScreen : UIModalPresentationOverFullScreen;
}

// Marks a controller as one the guest is presenting, with the controller it is
// presented on, before UIKit is asked to present it.
//
// From every place the bridge hands a presentation of the guest's to UIKit,
// and not from the hook on -presentViewController:animated:completion: alone.
// A guest of the era sends -presentModalViewController:animated:, the bridge
// hands that to UIKit's method of the same name, and nothing says that one
// goes on through the newer selector by a message the hook can see: the first
// attempt marked in the hook alone, the start-up controller of a landscape
// game was raised for all the same, and the log never said it had been asked.
// So the two arms in msgSend mark for both selectors, the block a waiting
// presentation is made from marks, and the hook marks what a storyboard
// presents without crossing the bridge.
//
// The presenter is kept with the mark because the controller has no window
// and no -presentingViewController while UIKit is still making the
// presentation, which is when it asks; see Ios32StandsAsItIs. Weakly: the mark
// outlives the presentation, and the guest lets go of its controllers when it
// likes. `by` names the caller for the log.
static void Ios32MarkGuestPresented(UIViewController* shown, UIViewController* presenter,
                                    const char* by) {
    if (!shown) return;
    Ios32NotePresentedIn(shown, presenter);
    Ios32PresentSeeThrough(shown, presenter);
    // By its address: the table is never to ask a guest's -hash or -isEqual:.
    NSHashTable* from =
        [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory |
                                          NSPointerFunctionsObjectPointerPersonality];
    if (presenter) [from addObject:presenter];
    objc_setAssociatedObject(shown, &kIos32GuestPresented, from,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // And the shape of the view it goes up over, for the dismissal that
    // returns that view level; see Ios32PutBackPresentersTurn. Not where that
    // view is the dialogue window's, for a screen of the host's moved there
    // (Ios32MoveFromTheGuest): the guest never shaped it.
    if (![presenter.viewIfLoaded.window isKindOfClass:[Ios32HostWindow class]])
        Ios32KeepPresentersTurn(shown, presenter);
    static std::atomic<uint32_t> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
        NSLog(@"ios32: %s is marked as a presentation of the guest's on %s, by %s",
              object_getClassName(shown), presenter ? object_getClassName(presenter) : "nothing",
              by);
    }
}

// Whether `shown` is a controller of UIKit's own class that the guest made and
// presents, with views of the guest's straight in it: guestOwnsController goes
// by the classes in the tree, and there are none of the guest's in this one. A
// picture book puts its settings up so, a plain UIViewController holding the
// view of its navigation controller, which it has turned.
static BOOL Ios32GuestPresentsAPlainOne(UIViewController* shown) {
    if (!objc_getAssociatedObject(shown, &kIos32GuestPresented)) return NO;
    Class const cls = shown.class;
    return cls == UIViewController.class || cls == UITableViewController.class ||
           cls == UINavigationController.class || cls == UITabBarController.class ||
           cls == UISplitViewController.class || cls == objc_getClass("Ios32SplitViewController");
}

// Whether a controller the guest presented stands in the orientation it is
// shown in, turning nothing: it is one of the guest's presentations and the
// orientations it supports leave out the one its scene is in.
//
// UIKit checks a presented controller's -supportedInterfaceOrientations
// against the application's, which it asks the application's delegate for,
// and raises "Supported orientations has no common orientation with the
// application" where there is none and the controller's -shouldAutorotate
// answers YES. On the guest's own system the application was the guest: the
// delegate asked was the guest's, or its Info.plist stood for it, and an app
// that shipped found an orientation in common. Here the application is the
// launcher, turned once to suit the whole guest. A landscape guest's start-up
// controller that supports portrait alone on a phone, under a delegate of its
// own that allows portrait, was presented on a device; here the raise came
// out through the guest's -presentModalViewController:, the launch callback
// ended with it, and the splash stayed.
//
// So such a controller answers NO to -shouldAutorotate, which is how UIKit is
// told a controller is to be shown as things are, and it is not raised for.
// The guest delegate's own answer is not handed to UIKit instead: UIKit would
// then turn the scene to the orientation in common, and the scene is the
// launcher's, laid out for the guest's window as a whole -- turning it for
// one screen puts the rest of the app on its side (see
// tellControllerWhichWayUp). Asked each time, so a controller whose answer
// changes is turned again when there is a way to turn it; and only of a class
// that leaves -shouldAutorotate to UIViewController, since this is asked
// from UIViewController's own.
//
// Decided by what the presentation would need, not by a mask asked of the
// application. The first form compared the controller's mask with
// -[UIApplication supportedInterfaceOrientationsForWindow:], and that is not
// what UIKit raises by: for the start-up controller above it answered 0x1e,
// which has portrait in it, the controller was left alone, and UIKit raised
// "no common orientation with the application" all the same. The public
// method's answer there is not the launcher's delegate's, which is the mask
// the host was last turned to (Ios32AppDelegate.allowed, set by
// HostOrientation.adopt) -- landscape alone for that guest -- and UIKit's
// check is its own. What can be said here without it: the scene is in one
// orientation, the launcher does not turn it for one screen of the guest's,
// and a controller whose mask leaves that orientation out could only be
// shown by turning. That controller stands as it is. The orientation the
// scene is in is always one the launcher's delegate allows, so this says NO
// wherever the two masks share nothing, and also where they share only an
// orientation the scene is not in -- which would have turned the scene.
static BOOL Ios32StandsAsItIs(UIViewController* vc) {
    if (!objc_getAssociatedObject(vc, &kIos32GuestPresented)) return NO;
    // Not from inside its own question: a guest's -supportedInterfaceOrientations
    // may ask -shouldAutorotate on the way to its answer.
    static thread_local bool asking = false;
    if (asking) return NO;
    struct Asking {
        Asking() { asking = true; }
        ~Asking() { asking = false; }
    } held;
    BOOL stands = NO;
    // A pool of this side's, since the table hands the presenter back
    // autoreleased and the pool in force here may be the guest's.
    @autoreleasepool {
        // The window UIKit is asked about. The controller's own, where it has
        // one; while UIKit is making the presentation it has none, and no
        // -presentingViewController either, so then the window of the
        // controller it was marked as presented on, and last the guest's key
        // window.
        NSHashTable* from = objc_getAssociatedObject(vc, &kIos32GuestPresented);
        UIViewController* presenter = from.anyObject;
        const char* whose = "its own window";
        UIWindow* window = vc.viewIfLoaded.window;
        if (!window) {
            window = vc.presentingViewController.viewIfLoaded.window;
            whose = "its presenting controller's window";
        }
        if (!window) {
            window = presenter.viewIfLoaded.window;
            whose = "the window of the controller it was marked as presented on";
        }
        if (!window) {
            ios32::ObjCBridge* bridge = ios32::ObjCBridge::live();
            window = bridge ? (UIWindow*)bridge->guestKeyWindow() : nil;
            whose = "the guest's key window";
        }
        if (!window) whose = "no window";
        // That window's scene, which is the launcher's; with no window, the
        // scene in front.
        UIWindowScene* scene = window.windowScene;
        if (!scene) {
            for (UIScene* one in UIApplication.sharedApplication.connectedScenes) {
                if (![one isKindOfClass:UIWindowScene.class]) continue;
                if (!scene || one.activationState == UISceneActivationStateForegroundActive)
                    scene = (UIWindowScene*)one;
            }
            if (window) whose = "a window with no scene, so the scene in front";
            else whose = "no window, so the scene in front";
        }
        const long now = scene ? (long)scene.interfaceOrientation : 0;
        const UIInterfaceOrientationMask supported = vc.supportedInterfaceOrientations;
        stands = ios32::presentationHasNoWayUp(supported, now);
        // Each answer the first few times, with what it was made from, so a
        // log says whether the question came and which way it went.
        static std::atomic<uint32_t> said_stands{0};
        static std::atomic<uint32_t> said_turns{0};
        if (stands && said_stands.fetch_add(1, std::memory_order_relaxed) < 8) {
            NSLog(@"ios32: %s supports orientations %#lx and the scene is in interface "
                  @"orientation %ld, which is not one of them (the scene of %s); it is "
                  @"shown as things are and answers NO to -shouldAutorotate",
                  object_getClassName(vc), (unsigned long)supported, now, whose);
        } else if (!stands && said_turns.fetch_add(1, std::memory_order_relaxed) < 8) {
            NSLog(@"ios32: %s supports orientations %#lx and the scene is in interface "
                  @"orientation %ld, which is one of them (the scene of %s); its "
                  @"-shouldAutorotate is left alone",
                  object_getClassName(vc), (unsigned long)supported, now, whose);
        }
    }
    return stands;
}

// The root of every dialogue window there is, one for each scene that has
// one. Ios32ScreenMovedFrom walks what they have presented; kept apart from
// it so that the walk can be run where there are no scenes (see
// check_a_host_screen_goes_up_on_the_hosts_side).
static NSArray<UIViewController*>* Ios32DialogueRoots(void) {
    NSMutableArray<UIViewController*>* roots = [NSMutableArray array];
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow* w in ((UIWindowScene*)scene).windows) {
            if (![w isKindOfClass:[Ios32HostWindow class]]) continue;
            if (w.rootViewController) [roots addObject:w.rootViewController];
        }
    }
    return roots;
}

// A screen of the host's that the guest presents, put up on the host's side.
//
// The rule is the user's: where a guest asks for a feature of the host's that
// has an interface of its own, the host's interface is what the person sees,
// as the host shows it. A guest's window is scaled to the screen it is told
// it has (GuestTransition.resting), so anything presented into it is laid
// out for those points and magnified, and stops at the window's edges. A
// landscape game of iOS 4 presents a UIImagePickerController from a plain
// UIViewController of its own: the camera's shutter and mode dial, and later
// the photo library's panel, came up 480x320 in the middle of an iPhone 18
// Pro, letterboxed, where any app of today shows them across the display.
//
// So such a screen is presented from the dialogue window instead, as the
// composers, the share sheet and the alert controller already were (see the
// presentation arm in msgSend): the host's own geometry and resolution,
// over the guest's picture, which stays where it is underneath and is
// neither turned nor resized. Its style is the one it brings, which is how
// the host shows it -- what today's UIKit makes of it for an app of today --
// and not the full screen every presentation of the guest's own is given.
//
// Which screens is a list, matched by descent. The other rule there is --
// "the class and every class above it up to UIViewController are the
// framework's" -- takes in the framework's containers, UIViewController,
// UINavigationController, UITableViewController and the rest, which hold
// the guest's own drawing; and it leaves out the guest's subclass of a
// picker, which is still the host's camera, made only to answer its
// orientation questions differently. A list says which screens are the
// host's own interface and nothing else, and a guest's subclass of one
// descends from it. One shape more is taken: UIKit's own navigation
// controller around such a screen, which is how the era's documentation
// presented a contact's card or a calendar chooser. A navigation
// controller of the guest's class, or around a controller of the guest's,
// is the guest's.
//
// Two of the host's screens stay in the guest's window all the same. A
// camera whose controls the guest has taken over -- -showsCameraControls
// NO, or an overlay of the guest's over the picture -- is the guest's
// drawing over a camera's preview: the overlay is laid out in the guest's
// points, and on the host's side it would come up the guest's size in a
// corner of a picture the display's size. And what a stand-in of the
// bridge's already answers -- UIAlertView, UIActionSheet, the popover,
// Game Center's two screens, the media picker, the posting screens and the
// film player -- is not the class asked for, so the list never sees it.
//
// The guest goes on presenting and dismissing as it did. The controller it
// was presented on is kept on the screen (kIos32MovedFrom), and that
// controller's dismissal, and its -modalViewController and
// -presentedViewController, reach the screen on the host's side, from a
// guest's send (the arm in msgSend) or from UIKit's own (the dismissal hook
// in bindClasses; see Ios32DismissalGoesTo). The screen's own Done and
// Cancel, and the guest's delegate, are UIKit's and the guest's and are not
// touched: they never knew which window it was in.
//
// IOS32_HOST_SCREENS=0 puts them up in the guest's window, as before: only
// the composers, the share sheet and the alert controller go to the host's
// side, from the arm in msgSend alone and with nothing else done to them.
static bool Ios32HostScreensWanted(void) {
    static const bool wanted = [] {
        const char* v = getenv("IOS32_HOST_SCREENS");
        return !(v && *v == '0');
    }();
    return wanted;
}

// Set on a screen moved to the dialogue window, naming the guest's controller
// it was presented on. Assigned, never retained: it is only ever compared
// against.
static char kIos32MovedFrom;

// The screen standing in the dialogue window on behalf of `guest`, if one is,
// among what `root` has presented; and in `by`, the controller that
// presented it, which is where a dismissal of it goes.
static UIViewController* Ios32MovedFromAmong(UIViewController* root, id guest,
                                             UIViewController** by) {
    if (!guest) return nil;
    UIViewController* under = root;
    for (UIViewController* vc = root.presentedViewController; vc;
         under = vc, vc = vc.presentedViewController) {
        if (objc_getAssociatedObject(vc, &kIos32MovedFrom) != guest) continue;
        if (by) *by = under;
        return vc;
    }
    return nil;
}

// The screen standing in a dialogue window on behalf of `guest`, if one is.
// Found by walking what those windows have presented rather than kept in a
// table, for the reason Ios32DismissAlerts gives: the window is the table.
static UIViewController* Ios32ScreenMovedFrom(id guest, UIViewController** by) {
    if (!guest) return nil;
    // A pool of its own: this is asked from the guest's sends -- a guest may
    // ask -presentedViewController every frame -- and nothing the walk makes
    // is to be left in a pool of the guest's, which may never be drained.
    // What it answers is held by the presentation it is part of.
    @autoreleasepool {
        for (UIViewController* root in Ios32DialogueRoots()) {
            if (UIViewController* vc = Ios32MovedFromAmong(root, guest, by)) return vc;
        }
    }
    return nil;
}

// What a controller the guest presents is: its own drawing, which goes in its
// window; a dialogue of the host's that goes by itself (the share sheet and
// the alert controller); or a screen of the host's that the guest takes down
// (the composers, and the rest of the list below).
enum Ios32ScreenSide : int {
    kIos32TheGuestsOwn = 0,
    kIos32AHostDialogue,
    kIos32AHostScreen,
};

// Whether `cls` is the class the runtime has under `name`, or descends from
// it. Walked, never asked of the object: see classDescendsFrom.
static bool Ios32ClassIsOrDescends(Class cls, const char* name) {
    Class want = objc_getClass(name);
    if (!want) return false;
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        if (c == want) return true;
    }
    return false;
}

// The host's screens, beyond the composers. By framework, and only the ones
// a guest presents: a controller that is pushed onto a navigation of the
// guest's is in the guest's navigation, and is left there.
static const char* const kIos32HostScreenClasses[] = {
    // The camera and the photo library, a film's trimmer, the dictionary's
    // definition, and the Files picker of an app of iOS 8 to 10.
    "UIImagePickerController",
    "UIVideoEditorController",
    "UIReferenceLibraryViewController",
    "UIDocumentPickerViewController",
    "UIDocumentMenuViewController",
    // A document's preview: what UIDocumentInteractionController's
    // -presentPreviewAnimated: presents on the guest's controller.
    "QLPreviewController",
    // The App Store's page for an app, and Safari.
    "SKStoreProductViewController",
    "SFSafariViewController",
    // Game Center's screens that have no stand-in: the dashboard of iOS 6 and
    // later, and the matchmakers and the friend request. The two of iOS 4 have
    // one, but for a standalone app.
    "GKGameCenterViewController",
    "GKLeaderboardViewController",
    "GKAchievementViewController",
    "GKMatchmakerViewController",
    "GKTurnBasedMatchmakerViewController",
    "GKFriendRequestComposeViewController",
    // The contacts, by both frameworks, and the calendar.
    "ABPeoplePickerNavigationController",
    "ABNewPersonViewController",
    "ABPersonViewController",
    "ABUnknownPersonViewController",
    "CNContactPickerViewController",
    "CNContactViewController",
    "EKEventEditViewController",
    "EKEventViewController",
    "EKCalendarChooser",
    // A pass for Wallet.
    "PKAddPassesViewController",
};

// Whether the guest has given a camera an overlay of its own. Set by the
// picker's setter, which the guest's send reaches, and read by
// Ios32ShowsTheGuestsCamera.
//
// Written down as the guest sets it because the getter does not say it.
// Today's UIKit answers -cameraOverlayView of a camera that nobody gave an
// overlay with an empty view of its own -- a UIView of no size and no
// subviews, made anew even after -setCameraOverlayView:nil -- where the
// UIKit of iOS 4 answered nil. Measured on Mac Catalyst's UIKit, which calls
// neither setter itself. Read as the guest's overlay, it kept every camera
// in the guest's window, its own controls and all: a landscape guest's camera
// came up 480x320 in the middle of the display on the iOS 27.2 simulator
// while its photo library moved.
static char kIos32GuestsOverlay;

// Said where the guest changes a camera that is already up on the host's
// side: it stays there, and the log says why the overlay is out of place.
static void Ios32SayTheCameraChangedOnTheHostsSide(UIImagePickerController* picker,
                                                   const char* what) {
    if (!objc_getAssociatedObject(picker, &kIos32MovedFrom) || !picker.presentingViewController)
        return;
    static std::atomic<uint32_t> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
        NSLog(@"ios32: the guest %s a camera already up on the host's side; it stays there",
              what);
    }
}

// The two setters, watched for the process, from bindClasses. The overlay's
// writes down what it was given once UIKit has taken it -- a set UIKit raises
// for has set nothing; the controls', whose getter answers truly, only says
// where the camera is up on the host's side already. Not under
// IOS32_HOST_SCREENS=0, which asks none of this.
static void Ios32WatchTheCamerasSetters(void) {
    if (!Ios32HostScreensWanted()) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class picker = objc_getClass("UIImagePickerController");
        SEL overlay_sel = @selector(setCameraOverlayView:);
        Method overlay = picker ? class_getInstanceMethod(picker, overlay_sel) : nullptr;
        if (overlay) {
            __block IMP was = method_getImplementation(overlay);
            method_setImplementation(
                overlay, imp_implementationWithBlock(^(UIImagePickerController* self,
                                                       UIView* view) {
                    ((void (*)(id, SEL, id))was)(self, overlay_sel, view);
                    objc_setAssociatedObject(self, &kIos32GuestsOverlay, view ? @YES : nil,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    if (view)
                        Ios32SayTheCameraChangedOnTheHostsSide(self, "gave an overlay to");
                }));
        }
        SEL controls_sel = @selector(setShowsCameraControls:);
        Method controls = picker ? class_getInstanceMethod(picker, controls_sel) : nullptr;
        if (controls) {
            __block IMP was = method_getImplementation(controls);
            method_setImplementation(
                controls, imp_implementationWithBlock(^(UIImagePickerController* self,
                                                        BOOL shows) {
                    ((void (*)(id, SEL, BOOL))was)(self, controls_sel, shows);
                    if (!shows)
                        Ios32SayTheCameraChangedOnTheHostsSide(self, "turned off the controls of");
                }));
        }
    });
}

// A camera with the guest's own controls or overlay over it; see above, and
// the list's comment. Asked only of a picker whose source is the camera,
// since UIKit raises for a camera's properties on another; and caught, since
// what it raises is no reason to stop a presentation. The controls are asked
// of the getter, which answers truly (YES until they are turned off); the
// overlay of what the guest set, since its getter does not. Says why the
// first few times: a camera kept in the guest's window is a camera at the
// guest's size.
static bool Ios32ShowsTheGuestsCamera(UIViewController* vc) {
    @try {
        UIImagePickerController* picker = (UIImagePickerController*)vc;
        if (picker.sourceType != UIImagePickerControllerSourceTypeCamera) return false;
        const char* why = nullptr;
        if (objc_getAssociatedObject(picker, &kIos32GuestsOverlay)) {
            why = "the guest gave it an overlay of its own (-setCameraOverlayView:)";
        } else if (!picker.showsCameraControls) {
            why = "the guest turned its controls off (-setShowsCameraControls:NO)";
        }
        if (!why) return false;
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
            NSLog(@"ios32: %s, a camera, is kept in the guest's window: %s", object_getClassName(vc),
                  why);
        }
        return true;
    } @catch (NSException*) {
        return false;
    }
}

// What the controller `vc`, of class `cls`, is; see Ios32ScreenSide. The
// composers, the share sheet and the alert controller whatever
// IOS32_HOST_SCREENS says, since they went to the host's side before it; the
// rest only where it does not say 0.
static Ios32ScreenSide Ios32SideOf(Class cls, UIViewController* vc) {
    if (!cls) return kIos32TheGuestsOwn;
    if (Ios32ClassIsOrDescends(cls, "MFMailComposeViewController") ||
        Ios32ClassIsOrDescends(cls, "MFMessageComposeViewController")) {
        return kIos32AHostScreen;
    }
    if (Ios32ClassIsOrDescends(cls, "UIActivityViewController") ||
        Ios32ClassIsOrDescends(cls, "UIAlertController")) {
        return kIos32AHostDialogue;
    }
    if (!Ios32HostScreensWanted()) return kIos32TheGuestsOwn;
    for (const char* name : kIos32HostScreenClasses) {
        if (!Ios32ClassIsOrDescends(cls, name)) continue;
        if (strcmp(name, "UIImagePickerController") == 0 && Ios32ShowsTheGuestsCamera(vc)) {
            return kIos32TheGuestsOwn;
        }
        return kIos32AHostScreen;
    }
    // UIKit's own navigation controller, exactly, around one of them.
    if (cls == objc_getClass("UINavigationController")) {
        UIViewController* root = ((UINavigationController*)vc).viewControllers.firstObject;
        if (root && root != vc && Ios32SideOf(object_getClass(root), root) == kIos32AHostScreen) {
            return kIos32AHostScreen;
        }
    }
    return kIos32TheGuestsOwn;
}

// Where a bar button item with no view of the guest's is on screen, in
// `there`'s coordinates, or null where that is not known: the place of the
// item's own view, which UIKit makes and no header names. A popover from a
// bar button item is put up from another window than the item's, so it is
// pointed at that place by a rectangle rather than at the item.
//
// From iOS 17 the item answers it itself, -frameInView: of
// UIPopoverPresentationControllerSourceItem, and answers nothing -- a zero
// rectangle -- where UIKit has made the item no view, which is where it is not
// on screen (measured on Mac Catalyst 26.7, for an item of a bar in no
// window). An item with a custom view is that view, which the guest gave and
// the callers ask themselves: the view the item was asked for by key before is
// that very view (measured likewise). On iOS 16, which has no such question,
// an item without one is pointed at as an item that is not on screen is: the
// middle, with no arrow. It was asked for its view by key before, which
// iOS 16 still answered.
static CGRect Ios32BarItemFrameIn(UIBarButtonItem* item, UIView* there) {
    if (@available(iOS 17.0, *)) {
        if (item && there) {
            const CGRect at = [item frameInView:there];
            if (!CGRectIsNull(at) && !CGRectIsEmpty(at)) return at;
        }
    }
    return CGRectNull;
}

// A popover moved to the dialogue window, pointed at what the guest pointed
// at. A popover cannot be tied to a view in another window, and the guest's
// anchor -- a view, or a bar button item -- is in its own; so the rectangle is
// carried across into the dialogue window through the screen, which brings
// the guest window's scale with it, as Ios32PopoverController carries the
// era's popover. Anchored to the middle with no arrow where what it pointed
// at is not on screen, for the reason the action sheet is. Every other style
// is left as the screen brought it. A bar button item is its custom view
// where it has one, and otherwise its place as Ios32BarItemFrameIn finds it,
// in a dialogue window that is on screen.
static void Ios32AnchorOnTheHostsSide(UIViewController* shown, UIViewController* host) {
    if (shown.modalPresentationStyle != UIModalPresentationPopover) return;
    UIPopoverPresentationController* pop = shown.popoverPresentationController;
    UIView* there = host.view;
    if (!pop || !there) return;
    UIView* view = pop.sourceView;
    CGRect rect = pop.sourceRect;
    CGRect item_at = CGRectNull;
    if (UIBarButtonItem* item = pop.barButtonItem) {
        view = item.customView;
        rect = view.bounds;
        if (!view && there.window) item_at = Ios32BarItemFrameIn(item, there);
    }
    // A view named with no rectangle is pointed at as a whole.
    if (view && (CGRectIsNull(rect) || CGRectEqualToRect(rect, CGRectZero))) rect = view.bounds;
    pop.barButtonItem = nil;
    pop.sourceView = there;
    if (view.window && there.window && view.window != there.window) {
        pop.sourceRect = [view convertRect:rect toCoordinateSpace:there];
    } else if (view && view.window && view.window == there.window) {
        // Already on the host's side.
        pop.sourceView = view;
        pop.sourceRect = rect;
    } else if (!CGRectIsNull(item_at)) {
        pop.sourceRect = item_at;
    } else {
        pop.sourceRect = CGRectMake(CGRectGetMidX(there.bounds), CGRectGetMidY(there.bounds), 0, 0);
        pop.permittedArrowDirections = 0;
    }
}

// What moving a screen of the host's to the dialogue window does to it, once
// the window's `host` is to present it in place of the guest's `from`: the
// guest's controller kept on it, for the guest's dismissal and questions to
// find. And, unless IOS32_HOST_SCREENS says 0, a popover pointed across, and
// the mark a presentation of the guest's has (Ios32MarkGuestPresented), on
// `host`'s side: a camera supports portrait alone, a landscape game's
// launcher is held to landscape, and UIKit raises "no common orientation
// with the application" for a screen that answers YES to -shouldAutorotate
// -- the question Ios32StandsAsItIs answers for a marked one, by standing it
// in the orientation the scene is in. `by` names the caller for the log.
static void Ios32MoveFromTheGuest(UIViewController* shown, id from, UIViewController* host,
                                  const char* by) {
    objc_setAssociatedObject(shown, &kIos32MovedFrom, from, OBJC_ASSOCIATION_ASSIGN);
    if (!Ios32HostScreensWanted()) return;
    Ios32AnchorOnTheHostsSide(shown, host);
    Ios32MarkGuestPresented(shown, host, by);
    static std::atomic<uint32_t> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
        NSLog(@"ios32: %s, presented by the guest on %s, is put up on the host's side at the "
              @"host's size, in the style it brings (%ld), by %s",
              object_getClassName(shown), from ? object_getClassName(from) : "nothing",
              (long)shown.modalPresentationStyle, by);
    }
}

// Whether a controller is one moved to the dialogue window, or inside one: a
// screen of the host's, which nothing of the guest's geometry is done to --
// see isLauncherController, which a guest's subclass of a picker would
// otherwise fail, and the hook in bindClasses.
static bool Ios32IsMovedToTheHost(UIViewController* vc) {
    if (!Ios32HostScreensWanted()) return false;
    for (UIViewController* c = vc; c; c = c.parentViewController) {
        if (objc_getAssociatedObject(c, &kIos32MovedFrom)) return true;
    }
    return false;
}

// Where a dismissal asked of `asked` goes: `asked`, unless it has nothing
// presented and a screen moved from it to the dialogue window is up, which is
// then what it had presented as far as the guest knows. From UIKit's own
// dismissals of a guest's controller -- the modal queue's turn, a document
// interaction controller taking its preview down -- which the arm in msgSend
// does not see. Not under IOS32_HOST_SCREENS=0.
static UIViewController* Ios32DismissalGoesTo(UIViewController* asked) {
    if (!asked || !Ios32HostScreensWanted() || asked.presentedViewController) return asked;
    UIViewController* by = nil;
    if (!Ios32ScreenMovedFrom(asked, &by) || !by) return asked;
    static std::atomic<uint32_t> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
        NSLog(@"ios32: a dismissal asked of %s goes to the screen it presented on the host's "
              @"side",
              object_getClassName(asked));
    }
    return by;
}

// Defined below, beside the table it writes to: an alert on screen is noted so
// that ObjCBridge::shutdown can take it down with the session.
static void Ios32NoteLiveAlert(id view);

// The delegate of an alert or a sheet is told in the words it answers to.
//
// Before the SDK shipped, UIAlertView and UIActionSheet were two kinds of one
// UIModalView, and what their delegate implemented was UIModalViewDelegate:
// -modalView:clickedButtonAtIndex:, -modalView:willDismissWithButtonIndex:,
// -modalView:didDismissWithButtonIndex:, -willPresentModalView:,
// -didPresentModalView: and -modalViewCancel:. iPhone OS 2 published the
// alertView: and actionSheet: names, and an app written against the betas
// still shipped and ran on it: one built for 2.2 has a delegate with
// -modalView:didDismissWithButtonIndex: and -modalViewCancel: and nothing
// else, and starts its game from the first. So that system went on sending
// the old names to a delegate that answered only those. Here it was told
// nothing, and stayed on a white screen behind its answered alert.
//
// No header of that SDK is at hand to say in which order; the modal-view
// names are the published ones with the class's word changed, so each is sent
// where its published twin is -- clicked, will dismiss, did dismiss -- as the
// published form where the delegate answers that, and as the modal-view form
// only where it does not: never both.
static SEL Ios32ModalDelegateForm(id delegate, SEL published, SEL modal) {
    if ([delegate respondsToSelector:published]) return published;
    if ([delegate respondsToSelector:modal]) return modal;
    return NULL;
}

// A dialogue's delegate: named by a weak reference, and held only for the
// length of each callback.
//
// UIAlertView and UIActionSheet never retained their delegate, and nor did
// GKLeaderboardViewController, GKAchievementViewController,
// MPMediaPickerController or UIPopoverController: assign in the SDKs of the
// era, weak in today's. And what they named was a weak reference that goes
// to nil: measured on an iPhone of iOS 9 with the same app linked against
// the SDKs of 3.1, 4.3, 6.1 and 9.0, a UIAlertView's delegate whose owner let
// go of it -- while the alert was up, or after it went -- was freed at that
// release, -delegate read nil from then on, and a dismissal sent afterwards
// told nobody. Measured on Mac Catalyst's UIKit, the runtime's attributes say
// weak for every one of those properties. A guest relies on the first half.
// The object that raises an alert is usually its delegate, releases the alert
// on the line after -show, and is let go of in turn by whatever owns it, and
// its -dealloc is where it stops what it was doing -- the music it was
// playing, say. The stand-ins once retained theirs for as long as they lived,
// and a stand-in handed to the guest then lived for the session (the handle
// table's two references, which are a turn's now; see heldForATurn), so every
// delegate a dialogue was ever given lived for the session too, and whatever
// its -dealloc would have stopped went on.
//
// So a stand-in names its delegate with the runtime's weak reference, which
// reads nil once the delegate has gone, and retains it only around each
// callback, as UIKit's loads of a weak delegate did: a delegate its owner
// let go of while the dialogue was up is freed then and told nothing more,
// and one let go of from inside a callback goes as that callback returns,
// before the next. objc_storeWeakOrNil is libobjc's own (see
// nameCameraDelegate): objc_storeWeak, but naming nothing where the object is
// being deallocated -- a guest's -dealloc handing itself to a dialogue --
// where objc_storeWeak ends the process. Nothing published does that; what
// was measured is there too. A guest's object is a weak
// reference's like any other: its -dealloc is NSObject's in the end, which
// clears it. And because a session's instances are taken apart rather than
// freed at its end, a dialogue still up then forgets its delegate first; see
// Ios32DismissAlerts.
//
// IOS32_DIALOGUE_KEEPS_DELEGATE=1 has the alert, the sheet, Game Center's
// screen and the media picker retain their delegate as well, from the moment
// it is given until it is replaced or the stand-in goes, as they once did;
// the popover, which never did, passes `for_life` as false.
extern "C" id objc_storeWeakOrNil(id* location, id obj);
extern "C" id objc_loadWeakRetained(id* location);

static bool Ios32DialoguesKeepTheirDelegates(void) {
    static const bool keep = [] {
        const char* v = getenv("IOS32_DIALOGUE_KEEPS_DELEGATE");
        return v && *v == '1';
    }();
    return keep;
}

// The delegate a stand-in names, in `slot`, a weak reference, replaced.
// `kept` says whether the stand-in retains the one named as well, which only
// the switch has it do; one kept is let go of at the end of the turn, since
// it may be replaced from inside a callback of its own.
static void Ios32NameDelegate(id* slot, BOOL* kept, id delegate,
                              bool for_life = Ios32DialoguesKeepTheirDelegates()) {
    if (*kept && *slot == delegate) return;
    // Read as it is: a kept delegate is alive, and only a kept one is read.
    id was = *kept ? *slot : nil;
    objc_storeWeakOrNil(slot, delegate);
    *kept = for_life && *slot != nil;
    if (*kept) [*slot retain];
    [was autorelease];
}

// The delegate for one callback, retained for the caller, who releases it as
// the callback returns; nil where there is none or it has gone.
static id Ios32DelegateRetained(id* slot) {
    return objc_loadWeakRetained(slot);
}

// What a stand-in's -delegate answers, autoreleased as a weak property's
// getter answers it.
static id Ios32DelegateNow(id* slot) {
    return [objc_loadWeakRetained(slot) autorelease];
}

// From the stand-in's -dealloc: the weak reference taken out of the runtime's
// table, and a delegate kept under the switch let go of.
static void Ios32DropDelegate(id* slot, BOOL* kept) {
    id was = *kept ? *slot : nil;
    *kept = NO;
    objc_storeWeakOrNil(slot, nil);
    [was release];
}

// A dialogue still up as its session ends: the weak reference is taken out of
// the runtime's table, since the session's instances are taken apart rather
// than freed and the next session is given their memory, and a load of it
// from a callback that comes late would read that memory as an object. A
// delegate kept under the switch is left kept, as the dialogue kept it.
static void Ios32ForgetDelegate(id* slot, BOOL* kept) {
    *kept = NO;
    objc_storeWeakOrNil(slot, nil);
}

// What an app is told as something of UIKit's or AVFoundation's ends: a press,
// once its dialogue has gone, a popover closed, a film at its end. Both say so
// from a block of the main queue, and in there the main queue is not served,
// which UIKit needs to dismiss or present a screen at once
// (ObjCBridge::finishTransition). An app's page was dismissed as an alert's
// delegate heard that the alert went, its view was out of the window only a
// moment later, and the app, which asked at once, left it there. On a device
// the page had gone by then (tools/devprobe's fw_removed_presenter_told). So
// the app is told from the main run loop.
static void Ios32SayFromTheMainLoop(void (^say)(void)) { ios32::ObjCBridge::giveToMainLoop(say); }

// The dialogue's delegate told, in the words it answers to, held for the
// length of the call.
static void Ios32TellModalDelegate(id* slot, id view, SEL published, SEL modal) {
    id delegate = Ios32DelegateRetained(slot);
    if (SEL form = Ios32ModalDelegateForm(delegate, published, modal)) {
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, form, view);
    }
    [delegate release];
}
static void Ios32TellModalDelegate(id* slot, id view, SEL published, SEL modal,
                                   NSInteger index) {
    id delegate = Ios32DelegateRetained(slot);
    if (SEL form = Ios32ModalDelegateForm(delegate, published, modal)) {
        ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(delegate, form, view, index);
    }
    [delegate release];
}

// The era's views, which an alert and a sheet both hold; see Ios32AlertView.
//
// A label for a text, returned retained: a UILabel, the class the era's were.
// It holds the text from then on: the stand-in's -title and -message read it,
// so a text the guest gives it -- through the setter or straight to the view
// -- is the dialogue's, and is shown: at the build, and while the dialogue is
// up through Ios32LabelWatcher.
static UILabel* Ios32MakeEraLabel(void) {
    UILabel* label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.backgroundColor = UIColor.clearColor;
    return label;
}

// What both stand-ins answer: their labels' text, onto the controller on
// screen. See Ios32AlertView's -ios32Retext.
@protocol Ios32Retexts
- (void)ios32Retext;
@end

static char kIos32LabelText;

// The labels of a dialogue that is up, watched for their text.
//
// The controller is built from the labels, and a guest of the era also
// wrote to them while the alert was up: a progress report that sends
// [[[alert subviews] objectAtIndex:1] setText:@"45%"] to the message label
// and never goes near -setMessage:. On a device that was the text on the
// screen. Here the screen is the controller's, so each label is observed for
// its text while the dialogue is up and the stand-in told to copy both across
// -- by key-value observing rather than a label class of the stand-in's own,
// because the era's labels were plain UILabels and a guest may ask exactly
// that of them. An object of its own, so that a guest subclass of the
// stand-in that overrides -observeValueForKeyPath:ofObject:change:context:
// never meets these.
//
// Watched only while the dialogue is up, from the main thread, and let go of
// when it ends and with the stand-in: an observer still registered when it
// goes is a notification sent to freed memory. It holds the labels it
// watches, so none of them can go first.
@interface Ios32LabelWatcher : NSObject {
@public
    // Assigned: the stand-in owns this, and stops it before it goes.
    id<Ios32Retexts> ios32_standin;
    NSMutableArray* ios32_watched;
}
- (void)watch:(UILabel*)label;
- (void)ios32StopWatching;
@end

@implementation Ios32LabelWatcher
- (void)watch:(UILabel*)label {
    if (!label) return;
    if (!ios32_watched) ios32_watched = [[NSMutableArray alloc] init];
    if ([ios32_watched indexOfObjectIdenticalTo:label] != NSNotFound) return;
    [ios32_watched addObject:label];
    [label addObserver:self forKeyPath:@"text" options:0 context:&kIos32LabelText];
    [label addObserver:self forKeyPath:@"attributedText" options:0 context:&kIos32LabelText];
}
- (void)ios32StopWatching {
    for (UILabel* label in ios32_watched) {
        [label removeObserver:self forKeyPath:@"text" context:&kIos32LabelText];
        [label removeObserver:self forKeyPath:@"attributedText" context:&kIos32LabelText];
    }
    [ios32_watched removeAllObjects];
}
// On whatever thread the text was set; -ios32Retext takes it to the main one.
- (void)observeValueForKeyPath:(NSString*)path
                      ofObject:(id)object
                        change:(NSDictionary*)change
                       context:(void*)context {
    if (context != &kIos32LabelText) {
        [super observeValueForKeyPath:path ofObject:object change:change context:context];
        return;
    }
    [ios32_standin ios32Retext];
}
- (void)dealloc {
    [self ios32StopWatching];
    [ios32_watched release];
    [super dealloc];
}
@end

// The era's button: a UIButton, so a guest that looks for buttons by class
// finds them, and of a class of the stand-ins' own -- the era's were not
// UIButton itself either -- for what UIButton cannot do: say that the guest
// enabled or disabled it while the dialogue is up.
//
// A guest of the era disables a button before the alert goes up or in
// -willPresentAlertView: -- "OK" until something is typed -- and enables it
// later. The controller's action is built enabled as the button is, so
// without this the action stayed disabled for good and the dialogue could
// not be left. So the action standing for the button on screen is kept here,
// weakly, since it goes with its controller, and every -setEnabled: is copied
// to it on the main thread.
//
// What is not copied, because a controller that is up cannot change it: a
// button hidden or shown while the dialogue is up keeps the place it was
// built with -- an action cannot be taken off or put on -- and its title
// stays the one it was built with. Both are read when the controller is
// built; see Ios32OfferEraButtons.
@interface Ios32AlertButton : UIButton {
@public
    id ios32_action;
}
@end

@implementation Ios32AlertButton
- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    UIAlertAction* action = nil;
    @autoreleasepool {
        action = [objc_loadWeak(&ios32_action) retain];
    }
    if (!action) return;
    if ([NSThread isMainThread]) {
        action.enabled = self.enabled;
        [action release];
        return;
    }
    // From a thread of the guest's own the send has normally been carried to
    // the main thread already (see mainThreadOnlyReceiver); this is for a
    // caller that was not. Asynchronously, for the reason Ios32AlertView's
    // -show hops so, and reading the button there, so the last word is the
    // one shown.
    [self retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        action.enabled = self.enabled;
        [action release];
        [self release];
    });
}
- (void)dealloc {
    objc_storeWeak(&ios32_action, nil);
    [super dealloc];
}
@end

// The button at `index`, made and appended to the titles, to the views that
// stand for them and to the stand-in's subviews where it is not there yet,
// which is what the era's -addButtonWithTitle: did: added after everything
// the alert held by then, the guest's own views included. The titles number
// the buttons, as they always have; the view at the same index is that
// button as the guest sees it, and the alert's -buttons answers the same
// views.
//
// By index, so that the same button is never made twice: a list made again
// on the same object finds its buttons already there and leaves them. A
// whole initialiser sent again -- a send repeated on the main thread after
// UIKit refused it -- does not get that far: UIView raises "View was already
// initialized" from the -initWithFrame: under it before a button is touched.
// The view is made before anything is written down, so a raise leaves
// nothing half done. Made with +alloc rather than +buttonWithType:, which
// would hand it to whatever pool the thread has, and a guest thread's may
// never drain.
static void Ios32PutEraButton(UIView* to, NSMutableArray* titles, NSMutableArray* buttons,
                              NSUInteger index, NSString* title) {
    if (index < titles.count) return;
    Ios32AlertButton* b = [[Ios32AlertButton alloc] initWithFrame:CGRectZero];
    [b setTitle:title forState:UIControlStateNormal];
    // First of its targets, as the alert's own was: what an app adds comes after.
    [b addTarget:to action:@selector(ios32EraPressed:) forControlEvents:UIControlEventTouchUpInside];
    [titles addObject:title];
    [buttons addObject:b];
    [to addSubview:b];
    [b release];
}

// The button at `index` as the guest left it, or nil.
static UIButton* Ios32EraButtonAt(NSArray* buttons, NSInteger index) {
    if (index < 0 || index >= (NSInteger)buttons.count) return nil;
    return buttons[(NSUInteger)index];
}

// Its title: the view's, which the guest may have changed, and the one it was
// added with where the guest took the view's away.
static NSString* Ios32EraButtonTitle(NSArray* buttons, NSArray* titles, NSInteger index) {
    if (index < 0 || index >= (NSInteger)titles.count) return nil;
    return [Ios32EraButtonAt(buttons, index) titleForState:UIControlStateNormal]
               ?: titles[(NSUInteger)index];
}

// The buttons, as the guest left them, as the controller's actions: each with
// the title its view has, enabled as its view is -- and as it is from then
// on, see Ios32AlertButton -- and one the guest hid not offered at all.
// `pressed` is told the button's index, which the hidden ones before it do
// not move.
//
// Except where every one is hidden: they are all offered then. A guest that
// hid them all had views of its own to press instead, which are shown where
// the dialogue goes up itself (era_dialogues.mm); here honouring it would put
// up a dialogue nobody can close, and the dialogue window takes every touch
// while one is up.
static void Ios32OfferEraButtons(UIAlertController* ac, NSArray* buttons, NSArray* titles,
                                 NSInteger cancel, NSInteger destructive,
                                 void (^pressed)(NSInteger)) {
    NSMutableIndexSet* offered = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < titles.count; ++i) {
        if (!Ios32EraButtonAt(buttons, (NSInteger)i).hidden) [offered addIndex:i];
    }
    if (offered.count == 0) [offered addIndexesInRange:NSMakeRange(0, titles.count)];
    for (NSUInteger i = offered.firstIndex; i != NSNotFound; i = [offered indexGreaterThanIndex:i]) {
        const NSInteger index = (NSInteger)i;
        UIAlertActionStyle style = index == destructive ? UIAlertActionStyleDestructive
                                   : index == cancel    ? UIAlertActionStyleCancel
                                                        : UIAlertActionStyleDefault;
        UIAlertAction* action =
            [UIAlertAction actionWithTitle:Ios32EraButtonTitle(buttons, titles, index)
                                     style:style
                                   handler:^(UIAlertAction*) { pressed(index); }];
        UIButton* b = Ios32EraButtonAt(buttons, index);
        action.enabled = b ? b.enabled : YES;
        if ([b isKindOfClass:Ios32AlertButton.class]) {
            objc_storeWeak(&((Ios32AlertButton*)b)->ios32_action, action);
        }
        [ac addAction:action];
    }
}

// A press of the button at `index`, to the targets the guest gave its view
// for UIControlEventTouchUpInside. On a device the view itself was what the
// finger lifted from, and its first target was the alert's own, put there as
// the button was made: that one told the delegate of the click and began the
// dismissal -- -clickedButtonAtIndex: and -willDismissWithButtonIndex: -- and
// a target the guest added later came after it, with
// -didDismissWithButtonIndex: still to come once the dismissal had animated.
// So it is sent between the two, by both stand-ins, and only for a press: a
// guest's own -dismissWithClickedButtonIndex:animated: lifted no finger from
// anything.
static void Ios32SendEraButtonActions(NSArray* buttons, NSInteger index) {
    [Ios32EraButtonAt(buttons, index) sendActionsForControlEvents:UIControlEventTouchUpInside];
}

@implementation Ios32AlertView

// The whole button list, which is the form a guest's call arrives in.
//
// The variadic spelling below cannot be the one that does the work: a va_list
// walked from in here walks the host's own stack, because only the arguments a
// selector declares are ever copied out of the guest. The tail is read on the
// far side of the call, where the guest's frame is still what sp points at,
// and comes back down as an array -- see kVariadicButtons in msgSend.
- (id)ios32InitWithTitle:(NSString*)title
                 message:(NSString*)message
                delegate:(id)delegate
       cancelButtonTitle:(NSString*)cancelButtonTitle
       otherButtonTitles:(NSArray*)otherButtonTitles {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    [self ios32MakeEraViews];
    _titleLabel.text = title;
    _bodyTextLabel.text = message;
    // Named weakly, not retained. See Ios32NameDelegate.
    Ios32NameDelegate(&_delegate, &_delegateKept, delegate);
    _cancelButtonIndex = -1;
    // Cancel first, which is UIAlertView's order and not UIActionSheet's: an
    // alert built this way reports cancelButtonIndex 0 and numbers the others
    // after it.
    NSUInteger next = 0;
    if (cancelButtonTitle) {
        Ios32PutEraButton(self, _titles, _buttons, next++, cancelButtonTitle);
        _cancelButtonIndex = 0;
    }
    for (id other in otherButtonTitles) {
        if ([other isKindOfClass:NSString.class]) {
            Ios32PutEraButton(self, _titles, _buttons, next++, other);
        }
    }
    return self;
}

// And the other way UIAlertView was made: -init, then a title and
// -addButtonWithTitle: for each button. The list was made only by the
// initialiser above, so a button added to an alert made this way went into
// nil, and the alert went up with no action at all -- which UIAlertController
// refuses by raising from -viewWillAppear:, inside UIKit, past every guest
// frame, and takes the launcher with it. -init reaches here through UIView's
// own -init; the initialiser above calls super's and so does not.
- (id)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    [self ios32MakeEraViews];
    _cancelButtonIndex = -1;
    return self;
}

// And out of a nib, which is neither: the era's views go in under whatever
// the nib gave it.
- (id)initWithCoder:(NSCoder*)coder {
    if (!(self = [super initWithCoder:coder])) return nil;
    [self ios32MakeEraViews];
    _cancelButtonIndex = -1;
    return self;
}

// The button list and the era's two labels, as subviews 0 and 1, wherever
// they are not made yet: by the initialisers, and at the head of everything
// that reads or writes them, for an alert that came by none of those -- a
// guest subclass's own initialiser that never reaches ours, say. Its title
// set before -show went nowhere otherwise.
//
// On the main thread, as every send the guest makes to a view is: see
// mainThreadOnlyReceiver, and the arm in msgSend that reads a button list
// out of the guest's frame, which carries that send there too.
- (void)ios32MakeEraViews {
    if (!_titles) _titles = [[NSMutableArray alloc] init];
    if (!_buttons) _buttons = [[NSMutableArray alloc] init];
    if (!_titleLabel) {
        _titleLabel = Ios32MakeEraLabel();
        [self insertSubview:_titleLabel atIndex:0];
    }
    if (!_bodyTextLabel) {
        _bodyTextLabel = Ios32MakeEraLabel();
        [self insertSubview:_bodyTextLabel aboveSubview:_titleLabel];
    }
}

// The labels watched while the alert is up; see Ios32LabelWatcher.
- (void)ios32WatchLabels {
    if (!_watcher) {
        _watcher = [[Ios32LabelWatcher alloc] init];
        _watcher->ios32_standin = (id<Ios32Retexts>)self;
    }
    [_watcher watch:_titleLabel];
    [_watcher watch:_bodyTextLabel];
}

// The spelling the guest compiled against, kept so that this class answers the
// API it stands in for. Reached from host code only; a guest's send is turned
// into the one above before it gets here.
- (id)initWithTitle:(NSString*)title
            message:(NSString*)message
           delegate:(id)delegate
  cancelButtonTitle:(NSString*)cancelButtonTitle
  otherButtonTitles:(NSString*)otherButtonTitles, ... {
    NSMutableArray* others = [NSMutableArray array];
    if (otherButtonTitles) {
        [others addObject:otherButtonTitles];
        va_list rest;
        va_start(rest, otherButtonTitles);
        while (NSString* more = va_arg(rest, NSString*)) [others addObject:more];
        va_end(rest);
    }
    return [self ios32InitWithTitle:title
                            message:message
                           delegate:delegate
                  cancelButtonTitle:cancelButtonTitle
                  otherButtonTitles:others];
}

// UIAlertView's initialiser from the SDK's betas, which iPhone OS 2 still
// answered and which apps built then still send: a default button as well as a
// cancel one. A guest can build its alerts with it in the middle of a method
// that goes on to set up the rest of its world, and as an unknown selector it
// took the rest of that method with it: what the method was still to make was
// never made, and the first use of it wrote through a null pointer.
//
// The counted twin, which is what a guest's send arrives as; see
// kVariadicButtons in msgSend. Cancel keeps index 0 as it does for the
// published initialiser, and the default button comes next, ahead of the
// others. Nothing seen yet passes a default -- every one of those alerts sends
// nil for it -- so that order is the one part of this not read off a guest.
- (id)ios32InitWithTitle:(NSString*)title
                 message:(NSString*)message
                delegate:(id)delegate
           defaultButton:(NSString*)defaultButton
            cancelButton:(NSString*)cancelButton
            otherButtons:(NSArray*)otherButtons {
    NSMutableArray* others = [NSMutableArray array];
    if ([defaultButton isKindOfClass:NSString.class]) [others addObject:defaultButton];
    for (id other in otherButtons) [others addObject:other];
    return [self ios32InitWithTitle:title
                            message:message
                           delegate:delegate
                  cancelButtonTitle:cancelButton
                  otherButtonTitles:others];
}

// And its spelling, for the same reason as the published one's above: so that
// this class answers the selector, which is what msgSend asks before it reads
// the list out of the guest's frame and sends the twin instead.
- (id)initWithTitle:(NSString*)title
            message:(NSString*)message
           delegate:(id)delegate
      defaultButton:(NSString*)defaultButton
       cancelButton:(NSString*)cancelButton
       otherButtons:(NSString*)otherButtons, ... {
    NSMutableArray* others = [NSMutableArray array];
    if (otherButtons) {
        [others addObject:otherButtons];
        va_list rest;
        va_start(rest, otherButtons);
        while (NSString* more = va_arg(rest, NSString*)) [others addObject:more];
        va_end(rest);
    }
    return [self ios32InitWithTitle:title
                            message:message
                           delegate:delegate
                      defaultButton:defaultButton
                       cancelButton:cancelButton
                       otherButtons:others];
}

- (void)ios32LetGoOfItsOwn {
    [_watcher ios32StopWatching];
    [_watcher release];
    _watcher = nil;
    Ios32DropDelegate(&_delegate, &_delegateKept);
    [_titles release];
    _titles = nil;
    [_shownController release];
    _shownController = nil;
    [_fields release];
    _fields = nil;
    [_titleLabel release];
    _titleLabel = nil;
    [_bodyTextLabel release];
    _bodyTextLabel = nil;
    [_buttons release];
    _buttons = nil;
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}

// Named weakly, not retained, and read back as nil once it has gone. See
// Ios32NameDelegate.
- (void)setDelegate:(id)delegate {
    Ios32NameDelegate(&_delegate, &_delegateKept, delegate);
}
- (id)delegate {
    return Ios32DelegateNow(&_delegate);
}

// The session is ending with the alert up; see Ios32ForgetDelegate.
- (void)ios32ForgetDelegate {
    Ios32ForgetDelegate(&_delegate, &_delegateKept);
}

// The title and the message are the labels': read from them and written to
// them, so a guest that changed a label's text has changed the alert's. One
// set while the alert is up is shown there too: an alert left up while
// something loads may have its message rewritten as it goes. The watcher
// says so for a label written to directly; the setters say so themselves as
// well, which costs a second copy of two strings and does not rest on the
// label's key-value observing.
- (NSString*)title {
    return _titleLabel.text;
}
- (void)setTitle:(NSString*)title {
    [self ios32MakeEraViews];
    _titleLabel.text = title;
    [self ios32Retext];
}
- (NSString*)message {
    return _bodyTextLabel.text;
}
- (void)setMessage:(NSString*)message {
    [self ios32MakeEraViews];
    _bodyTextLabel.text = message;
    [self ios32Retext];
}

// The labels' text onto the controller on screen, if one is; on the main
// thread, where UIKit is, and asynchronously for the reason -show hops so.
- (void)ios32Retext {
    if (!_shownController) return;
    if (![NSThread isMainThread]) {
        [self retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ios32Retext];
            [self release];
        });
        return;
    }
    _shownController.title = _titleLabel.text;
    _shownController.message = _bodyTextLabel.text;
}

// UIAlertView's own labels, which iOS 6 answered to anyone who asked though
// it never published them, and apps of the time styled through: one asks
// -titleLabel from a block on a queue, and with no such method here the block
// dies on it. They are subviews 0 and 1, the same views a guest walking
// -subviews finds. Their text is shown, as the controller's title and message;
// a font or a colour set on one is kept and not shown, since what is on
// screen is the controller's.
- (UILabel*)titleLabel {
    [self ios32MakeEraViews];
    return _titleLabel;
}
- (UILabel*)bodyTextLabel {
    [self ios32MakeEraViews];
    return _bodyTextLabel;
}

- (NSInteger)addButtonWithTitle:(NSString*)title {
    [self ios32MakeEraViews];
    Ios32PutEraButton(self, _titles, _buttons, _titles.count, title ?: @"");
    return (NSInteger)_titles.count - 1;
}

- (NSString*)buttonTitleAtIndex:(NSInteger)index {
    return Ios32EraButtonTitle(_buttons, _titles, index);
}

- (NSInteger)numberOfButtons {
    return (NSInteger)_titles.count;
}

// And its buttons, one view per title, which iOS 6 answered the same way and
// apps of the time restyled one by one. An app that asks for them from a queue
// block stops at "unrecognized selector" without them. They are the views in
// -subviews after the labels, so restyling one through either is the same;
// what of it is shown is its title, whether it is enabled and whether it is
// hidden. See Ios32OfferEraButtons.
- (NSArray*)buttons {
    [self ios32MakeEraViews];
    return _buttons;
}

- (NSInteger)firstOtherButtonIndex {
    NSInteger first = _cancelButtonIndex == 0 ? 1 : 0;
    return first < (NSInteger)_titles.count ? first : -1;
}

// Up, and also while the delegate is told it is about to be: the controller
// was built before -willPresentAlertView: until the delegate was told first,
// so YES is what a delegate asking there was answered then, and nothing read
// off a device says the era answered otherwise.
- (BOOL)isVisible {
    return _shownController != nil || _presenting;
}

// UIAlertView's private -setRunsModal:, which a guest of the iPhone OS 2 era
// sends before -show. YES made -show run the alert's own modal loop and return
// only once a button had been pressed. That loop is not run here: -show
// returns at once and the delegate hears of the button when it is pressed,
// as it does for any other alert. So the setting is kept and answered, and
// nothing else -- before, the send raised, and the alert never went up.
- (void)setRunsModal:(BOOL)modal {
    _runsModal = modal;
}

- (BOOL)runsModal {
    return _runsModal;
}

// The alert's text fields, which are the alert's own from the moment its style
// says it has any.
//
// A UIAlertView with a text style had its fields as soon as the style was set,
// and kept them for as long as it lived: a guest sets the style, asks
// -textFieldAtIndex:0 and gives it a text or a keyboard, and only then sends
// -show; and when a button is pressed its delegate asks the same field what
// was typed. The fields here used to be the UIAlertController's, which has
// none until -show makes it and takes them with it when a button is pressed
// -- before the delegate hears of the button. So the guest configured nil,
// and read nil back: one hands the text to +[NSString stringWithString:],
// which raises on nil, in the middle of its -alertView:clickedButtonAtIndex:.
//
// So the stand-in has fields of its own, never on screen. What the guest set
// on them is copied to the controller's at -show, what is typed there is
// copied back as it is typed and once more before the delegate is told, and
// they stay until the alert goes.
//
// UIAlertViewStyle: Default 0, SecureTextInput 1, PlainTextInput 2,
// LoginAndPasswordInput 3 -- a login field and then a secure one.
static NSUInteger Ios32AlertFieldCount(NSInteger style) {
    return style == 1 || style == 2 ? 1 : style == 3 ? 2 : 0;
}

- (void)setAlertViewStyle:(NSInteger)style {
    _alertViewStyle = style;
    const NSUInteger want = Ios32AlertFieldCount(style);
    if (!_fields) _fields = [[NSMutableArray alloc] init];
    while (_fields.count > want) [_fields removeLastObject];
    while (_fields.count < want) {
        [_fields addObject:[[[UITextField alloc] initWithFrame:CGRectZero] autorelease]];
    }
    for (NSUInteger i = 0; i < want; ++i) {
        UITextField* own = _fields[i];
        own.secureTextEntry = style == 1 || (style == 3 && i == 1);
        // UIKit's own words for the two, which a guest may replace.
        if (style == 3 && !own.placeholder.length) {
            own.placeholder = i == 0 ? @"Login" : @"Password";
        }
    }
}

// An index the style has no field for raised on a device -- "textFieldIndex
// (1) is outside of the bounds of the array of text fields" -- and does here.
- (UITextField*)textFieldAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)_fields.count) {
        [NSException raise:NSInvalidArgumentException
                    format:@"textFieldIndex (%ld) is outside of the bounds of the "
                           @"array of text fields",
                           (long)index];
    }
    return _fields[(NSUInteger)index];
}

// What the guest set on its field, onto the one that is shown.
static void Ios32CopyAlertField(UITextField* from, UITextField* to) {
    to.text = from.text;
    to.placeholder = from.placeholder;
    to.secureTextEntry = from.secureTextEntry;
    to.keyboardType = from.keyboardType;
    to.keyboardAppearance = from.keyboardAppearance;
    to.returnKeyType = from.returnKeyType;
    to.autocapitalizationType = from.autocapitalizationType;
    to.autocorrectionType = from.autocorrectionType;
    to.clearButtonMode = from.clearButtonMode;
}

// What has been typed into the fields on screen, into the guest's.
- (void)ios32TakeTyped {
    NSArray* shown = _shownController.textFields;
    for (NSUInteger i = 0; i < shown.count && i < _fields.count; ++i) {
        ((UITextField*)_fields[i]).text = ((UITextField*)shown[i]).text;
    }
}

// A field on screen changed: a guest may read its own while the alert is up.
- (void)ios32Typed:(UITextField*)shown {
    [self ios32TakeTyped];
}

// The controller on screen is done with: what was typed into it is the
// guest's, its fields send nothing more, and the alert is not up from here.
// Answers the controller, for the caller to let go of once the delegate has
// been told.
- (UIAlertController*)ios32TakeDown {
    [self ios32TakeTyped];
    for (UITextField* shown in _shownController.textFields) {
        [shown removeTarget:self action:NULL forControlEvents:UIControlEventAllEvents];
    }
    UIAlertController* was = _shownController;
    _shownController = nil;
    _dismissing = NO;
    if (Ios32IsAnEraDialogue(was)) [(Ios32EraDialogueController*)was ios32LetGo];
    [_watcher ios32StopWatching];
    return was;
}

// The one place the delegate hears which button: a press on screen. A
// dismissal the guest asks for is not a click, and is told only that the
// alert goes; see -dismissWithClickedButtonIndex:animated:. `tapped` is YES
// from every road that reaches here.
- (void)ios32Clicked:(NSInteger)index tapped:(BOOL)tapped {
    // The alert was up before it was pressed; see -ios32SayPresented.
    [self ios32SayPresented];
    // Before the controller is let go and before the delegate is told: the
    // delegate reads -textFieldAtIndex: from inside the first of these.
    UIAlertController* was = [self ios32TakeDown];
    // Each as the delegate answers it, and each with the delegate read again
    // and held only while it is told: one let go of inside the click goes as
    // the click returns and hears nothing more, as on a device. See
    // Ios32TellModalDelegate and Ios32NameDelegate.
    Ios32TellModalDelegate(&_delegate, self, @selector(alertView:clickedButtonAtIndex:),
                           @selector(modalView:clickedButtonAtIndex:), index);
    Ios32TellModalDelegate(&_delegate, self, @selector(alertView:willDismissWithButtonIndex:),
                           @selector(modalView:willDismissWithButtonIndex:), index);
    // The button's own targets, where it was pressed; see
    // Ios32SendEraButtonActions for why here.
    if (tapped) Ios32SendEraButtonActions(_buttons, index);
    Ios32TellModalDelegate(&_delegate, self, @selector(alertView:didDismissWithButtonIndex:),
                           @selector(modalView:didDismissWithButtonIndex:), index);
    [was release];
    [self release];  // the retain -show took to stay alive while on screen
}

// The alert as the systems before iOS 7 laid it out, in the middle of the
// screen; see era_dialogues.mm. Before it is shown, so that the delegate and
// the lines after -show find it with a size, and again as a text changes.
- (void)ios32Shape {
    if (!Ios32ShowsDialoguesOfTheEra()) return;
    const CGSize size = Ios32PlaceEraViews(NO, kIos32EraAlertWidth, _titleLabel, _bodyTextLabel, _fields,
                                           _buttons, _cancelButtonIndex, -1);
    const CGSize on = Ios32EraScreen(NO);
    self.opaque = NO;
    self.contentMode = UIViewContentModeRedraw;
    self.bounds = CGRectMake(0, 0, size.width, size.height);
    self.center = CGPointMake(on.width / 2, on.height / 2);
}

- (NSArray*)ios32OwnViews {
    NSMutableArray* own = [NSMutableArray arrayWithArray:_buttons];
    if (_titleLabel) [own addObject:_titleLabel];
    if (_bodyTextLabel) [own addObject:_bodyTextLabel];
    if (_fields) [own addObjectsFromArray:_fields];
    return own;
}

// Whether it goes up itself: with a view of the app's in it, room left for
// one, no button to press, or an app's class that lays it out or draws it.
- (BOOL)ios32IsShownItself {
    if (!Ios32ShowsDialoguesOfTheEra()) return NO;
    return _titles.count == 0 || Ios32LeavesRoom(_titleLabel.text) || Ios32LeavesRoom(_bodyTextLabel.text) ||
           Ios32ViewOfTheApps(self, [self ios32OwnViews]) || Ios32DrawsItsOwnDialogue(self, Ios32AlertView.class);
}

- (void)drawRect:(CGRect)rect {
    if (Ios32IsAnEraDialogue(_shownController)) Ios32DrawEraPanel(NO, self.bounds);
}

// The alert itself, put up from `presenter`, and what stood for it, if
// anything did, taken down without a word.
- (void)ios32ShowItselfFrom:(UIViewController*)presenter {
    [self ios32TakeTyped];
    for (UITextField* own in _fields) {
        if (own.superview != self) [self addSubview:own];
    }
    Ios32EraDialogueController* const era = [[Ios32EraDialogueController alloc] initWithDialogue:self sheet:NO];
    UIAlertController* const was = _shownController;
    _shownController = (UIAlertController*)era;
    if (was) {
        [was dismissViewControllerAnimated:NO completion:nil];
        presenter = Ios32HostPresenter() ?: presenter;
        [was release];
    }
    const void* const mine = era;
    [presenter presentViewController:era
                            animated:!was
                          completion:^{
                              if ((const void*)self->_shownController == mine) [self ios32SayPresented];
                          }];
}

// A view the app puts in once the alert is up: a spinner, on the line after
// -show.
- (void)didAddSubview:(UIView*)subview {
    [super didAddSubview:subview];
    if (!_shownController || _dismissing || Ios32IsAnEraDialogue(_shownController)) return;
    if (!Ios32ShowsDialoguesOfTheEra() || ![NSThread isMainThread]) return;
    if (!Ios32ViewOfTheApps(self, [self ios32OwnViews])) return;
    if (UIViewController* presenter = Ios32HostPresenter()) [self ios32ShowItselfFrom:presenter];
}

// A press of a button of the alert itself: the click, and then the way down
// any dismissal takes. The button's other targets hear of it from UIKit.
- (void)ios32EraPressed:(UIButton*)button {
    if (_dismissing || !Ios32IsAnEraDialogue(_shownController)) return;
    const NSUInteger index = [_buttons indexOfObjectIdenticalTo:button];
    if (index == NSNotFound) return;
    [self ios32SayPresented];
    Ios32TellModalDelegate(&_delegate, self, @selector(alertView:clickedButtonAtIndex:),
                           @selector(modalView:clickedButtonAtIndex:), (NSInteger)index);
    [self dismissWithClickedButtonIndex:(NSInteger)index animated:YES];
}

- (void)show {
    if (_shownController || _presenting) return;
    // UIAlertView could be shown from anywhere and UIKit cannot, so the hop is
    // this shim's to make.
    //
    // It used to say here that nothing the guest does reaches this arm,
    // because a pthread the guest created became a cooperatively pumped
    // GuestThread rather than a host one. That has not been true since guest
    // threads started getting host threads of their own, which is now the
    // only way they run: a guest may raise an alert from the thread a network fetch of
    // its own runs on, and this is the arm that takes it. A framework messaging
    // a guest object from a queue of its own is the other way in, and was the
    // only one before.
    //
    // The same reasoning is why -dismissWithClickedButtonIndex: needs no
    // guard: it is only ever sent by the guest.
    //
    // Asynchronously, because the main thread is what pumps the guest: waiting
    // for it from in here would be waiting for ourselves.
    if (![NSThread isMainThread]) {
        [self retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self show];
            [self release];
        });
        return;
    }
    UIViewController* presenter = Ios32HostPresenter();
    if (!presenter) {
        NSLog(@"ios32: nothing on screen can present \"%@\"", self.title);
        return;
    }
    // Made here too for an alert that came by neither initialiser.
    [self ios32MakeEraViews];
    [self ios32Shape];
    // Held for as long as it is on screen, exactly as UIAlertView held itself:
    // the guest releases the alert on the line after -show and expects to be
    // called back regardless. Taken before the delegate is told, which may
    // let go of it too. The delegate is not held; see Ios32NameDelegate.
    [self retain];
    // The delegate first, and the controller after it. A delegate of the era
    // used -willPresentAlertView: to change the alert before it was seen --
    // a text, a button retitled or hidden, a view of its own put in -- so the
    // controller is built from what it left; built first, as it was, every
    // such change came too late to be shown.
    _presenting = YES;
    Ios32TellModalDelegate(&_delegate, self, @selector(willPresentAlertView:),
                           @selector(willPresentModalView:));
    _presenting = NO;
    // Asked again, since the delegate may have put something up meanwhile and
    // only the topmost controller can present.
    presenter = Ios32HostPresenter() ?: presenter;
    if ([self ios32IsShownItself]) {
        _saidPresented = NO;
        [self ios32ShowItselfFrom:presenter];
        Ios32NoteLiveAlert(self);
        [self ios32WatchLabels];
        return;
    }
    UIAlertController* ac =
        [UIAlertController alertControllerWithTitle:_titleLabel.text
                                            message:_bodyTextLabel.text
                                     preferredStyle:UIAlertControllerStyleAlert];
    // A field on screen for each of the alert's own, in their order, as the
    // guest left them; see -setAlertViewStyle:.
    for (UITextField* own in _fields) {
        [ac addTextFieldWithConfigurationHandler:^(UITextField* shown) {
            Ios32CopyAlertField(own, shown);
            [shown addTarget:self
                      action:@selector(ios32Typed:)
            forControlEvents:UIControlEventEditingChanged];
        }];
    }
    // An alert with no button at all gets one: a controller with nothing to
    // press is a dialogue nobody can close, and with no title or message as
    // well one UIKit raises on. After the delegate has been told, so that
    // what it was shown is what the guest built.
    if (_titles.count == 0) Ios32PutEraButton(self, _titles, _buttons, 0, @"OK");
    // Each press answers for the controller it was made for and no other:
    // compared by address, since a handler that held the controller would
    // be held by it. And not for one the guest is already taking down.
    const void* const mine = ac;
    Ios32OfferEraButtons(ac, _buttons, _titles, _cancelButtonIndex, -1, ^(NSInteger index) {
        if ((const void*)self->_shownController != mine || self->_dismissing) return;
        // Pressed, and on its way: nothing else ends it before it is told.
        self->_dismissing = YES;
        Ios32SayFromTheMainLoop(^{
            if ((const void*)self->_shownController == mine) [self ios32Clicked:index tapped:YES];
        });
    });
    _shownController = [ac retain];
    _saidPresented = NO;
    Ios32NoteLiveAlert(self);
    [self ios32WatchLabels];
    [presenter presentViewController:ac
                            animated:YES
                          completion:^{
                              if ((const void*)self->_shownController == mine) [self ios32SayPresented];
                          }];
}

// -didPresentAlertView:, once for the controller that is up, before anything
// the delegate hears of its end. UIKit tells it as the presentation's
// animation ends, which on an iPhone of iOS 9 was always before a dismissal
// the app sent a second later (tools/devprobe, the ownership.UIAlertView
// cases: show, willPresent, didPresent, visible:1, dismiss, willDismiss,
// didDismiss). Here a presentation can take longer than that -- the first
// alert of a session, a host busy with the launch -- and the guest's
// dismissal came in between: the delegate heard willDismiss, then
// didPresent, then didDismiss, and one that starts something in
// -didPresentAlertView: and stops it in the dismissal's callbacks started it
// after it had stopped it. So whatever ends the alert -- a press, the
// guest's dismissal, the quiet one -- tells it first where the presentation
// has not, and the presentation's own end, when it comes, says nothing more.
- (void)ios32SayPresented {
    if (!_shownController || _saidPresented) return;
    _saidPresented = YES;
    Ios32TellModalDelegate(&_delegate, self, @selector(didPresentAlertView:),
                           @selector(didPresentModalView:));
}

// The guest taking its alert down with an index. Nothing was clicked, and
// the delegate is not told that anything was: UIAlertView sent
// -alertView:clickedButtonAtIndex: only for a button a person pressed, and
// for this told the delegate that the alert will go and then that it went,
// with the index the guest gave. Measured on an iPhone of iOS 9 with an app
// linked against the SDKs of 3.1, 4.3, 6.1 and 9.0 alike: willDismiss:0 and
// didDismiss:0, and no clicked:0. Here the delegate heard a click first, and
// a delegate that acts on the button in its click -- the common case --
// acted on a button nobody pressed, after the guest's own code had already
// decided what the alert's end meant.
//
// -alertView:willDismissWithButtonIndex: before the controller starts to go
// and -alertView:didDismissWithButtonIndex: once it has, as UIKit spans the
// animation with the two. Once for the controller that is up: a second
// dismissal, or a press, sent before it is down finds it going and tells the
// delegate nothing more.
- (void)dismissWithClickedButtonIndex:(NSInteger)index animated:(BOOL)animated {
    if (!_shownController || _dismissing) return;
    _dismissing = YES;
    UIAlertController* shown = _shownController;
    // Up before it goes, as on a device; see -ios32SayPresented.
    [self ios32SayPresented];
    if (_shownController != shown) return;
    // What was typed, for a delegate that reads its field as it is told.
    [self ios32TakeTyped];
    Ios32TellModalDelegate(&_delegate, self, @selector(alertView:willDismissWithButtonIndex:),
                           @selector(modalView:willDismissWithButtonIndex:), index);
    [shown dismissViewControllerAnimated:animated
                              completion:^{
                                  Ios32SayFromTheMainLoop(^{
                                      if (self->_shownController == shown) [self ios32Dismissed:index];
                                  });
                              }];
}

// The guest's dismissal is over: the delegate hears that the alert went, and
// the hold -show took on the alert goes back, as after a press.
- (void)ios32Dismissed:(NSInteger)index {
    UIAlertController* was = [self ios32TakeDown];
    Ios32TellModalDelegate(&_delegate, self, @selector(alertView:didDismissWithButtonIndex:),
                           @selector(modalView:didDismissWithButtonIndex:), index);
    [was release];
    [self release];  // the retain -show took to stay alive while on screen
}

// UIAlertView's private way out, which closes the alert and tells the delegate
// nothing. Apps of the era reached for it all the same: one sends -dismiss to
// the alert from inside its own -alertView:clickedButtonAtIndex:, and an
// unknown selector there ends the session the moment its first prompt is
// answered. Nothing is clicked, because a click is what the guest is already
// handling.
- (void)dismiss {
    [self dismissAnimated:YES];
}

- (void)dismissAnimated:(BOOL)animated {
    if (!_shownController || _dismissing) return;
    _dismissing = YES;
    UIAlertController* shown = _shownController;
    // It tells nothing of its end, but the alert was up; see
    // -ios32SayPresented.
    [self ios32SayPresented];
    if (_shownController != shown) return;
    [shown dismissViewControllerAnimated:animated
                              completion:^{
                                  if (self->_shownController == shown) [self ios32PutAway];
                              }];
}

// The alert is down and nothing was clicked: what -ios32Dismissed: does with
// the alert, and nothing it tells. It is not up from here -- -isVisible
// answers NO, and a later dismissal finds nothing to dismiss and tells the
// delegate nothing -- and the hold -show took on the alert goes back.
- (void)ios32PutAway {
    UIAlertController* was = [self ios32TakeDown];
    [was release];
    [self release];  // the retain -show took to stay alive while on screen
}

@end

// UIActionSheet, on the same class UIAlertView is standing on.
//
// The other half of the era's modal vocabulary, and it was bound to nothing at
// all: UIKit still hands the class over, every message to it raises for a
// scene-based app, and both apps here that use one reach for it from a place
// there is no other way out of. One's asks whether to delete what is being
// edited; the other's is the Cancel / Take Photo / Choose Existing Photo prompt
// its photo picker opens with.
//
// What the guest is owed is one number, once: the index of the button. Every
// one of these delegates is a state machine with no timeout behind it, which
// is the same fact that makes an unanswered share sheet a dead game -- see
// Ios32ShareViewController. So each way this can end sets the one flag,
// _told, and tells the delegate exactly once: ios32Clicked:tapped: where a
// button was tapped or a popover was closed by a tap outside it, and the
// guest's own dismissal, which is not a click, where the guest dismissed the
// sheet itself.
//
// The index is what the two apps actually switch on, so the order the buttons
// are numbered in is load-bearing rather than cosmetic. UIActionSheet's is
// destructive first, then the others in the order they were given, then
// cancel -- not UIAlertView's cancel-first -- and both apps prove it from the
// far end: one's delegate deletes on index 0, which is its "Delete", and the
// other's opens the camera on 0 and the library on 1, which are its two other
// titles with Cancel at 2. Number these the alert's way round and Cancel
// deletes.
//
// A UIView for the reason Ios32AlertView is one: the guest is entitled to
// subclass it and lay out inside it. And with the era's subviews for the
// reason that one has them: a sheet held its title label and then a view for
// each button, and one delegate's -willPresentActionSheet: reads
// [[sheet subviews] objectAtIndex:4] and raised on the empty array.
@interface Ios32ActionSheet : UIView <UIPopoverPresentationControllerDelegate> {
    NSMutableArray* _titles;
    UIAlertController* _shownController;
    // Whether the delegate has had its index. Not the same question as
    // _shownController being nil, because the ways this ends do not all go
    // through a dismissal this object can see.
    BOOL _told;
    // Whether the delegate has heard -didPresentActionSheet: for the
    // controller that is up; see Ios32AlertView's.
    BOOL _saidPresented;
    // Subview 0, holding the title; see Ios32AlertView's.
    UILabel* _titleLabel;
    // The message's, made when a message is first set: see -setMessage:.
    UILabel* _messageLabel;
    // A view for each title, at its index; see Ios32AlertView's.
    NSMutableArray* _buttons;
    // See Ios32AlertView's.
    BOOL _presenting;
    Ios32LabelWatcher* _watcher;
    // See Ios32AlertView's.
    id _delegate;
    BOOL _delegateKept;
}
@property(nonatomic, copy) NSString* title;
@property(nonatomic, copy) NSString* message;
// Weak, as UIActionSheet's was; see Ios32AlertView's.
@property(nonatomic, assign) id delegate;
@property(nonatomic, assign) NSInteger cancelButtonIndex;
@property(nonatomic, assign) NSInteger destructiveButtonIndex;
@property(nonatomic, assign) NSInteger firstOtherButtonIndex;
@property(nonatomic, assign) NSInteger actionSheetStyle;
@end

@implementation Ios32ActionSheet

// The whole button list, for the reason the alert's twin of this exists: the
// tail past otherButtonTitles: is read on the far side of the call, where the
// guest's own frame is still what sp points at. See kVariadicButtons.
- (id)ios32InitWithTitle:(NSString*)title
                delegate:(id)delegate
       cancelButtonTitle:(NSString*)cancelButtonTitle
  destructiveButtonTitle:(NSString*)destructiveButtonTitle
       otherButtonTitles:(NSArray*)otherButtonTitles {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    [self ios32MakeEraViews];
    _titleLabel.text = title;
    // Named weakly, not retained. See Ios32NameDelegate.
    Ios32NameDelegate(&_delegate, &_delegateKept, delegate);
    _cancelButtonIndex = -1;
    _destructiveButtonIndex = -1;
    _firstOtherButtonIndex = -1;
    // By index, counted here rather than read off the list, for the reason
    // Ios32PutEraButton gives.
    NSUInteger next = 0;
    if (destructiveButtonTitle) {
        _destructiveButtonIndex = (NSInteger)next;
        Ios32PutEraButton(self, _titles, _buttons, next++, destructiveButtonTitle);
    }
    for (id other in otherButtonTitles) {
        if (![other isKindOfClass:NSString.class]) continue;
        if (_firstOtherButtonIndex < 0) _firstOtherButtonIndex = (NSInteger)next;
        Ios32PutEraButton(self, _titles, _buttons, next++, other);
    }
    if (cancelButtonTitle) {
        _cancelButtonIndex = (NSInteger)next;
        Ios32PutEraButton(self, _titles, _buttons, next++, cancelButtonTitle);
    }
    return self;
}

// The spelling the guest compiled against, kept so the class answers the API
// it stands in for. Host callers only; a guest's send arrives as the above.
// -init and -addButtonWithTitle:, as for the alert; see Ios32AlertView's
// -initWithFrame:. A sheet built this way went up empty: "UIAlertController
// must have a title, a message or an action to display", from -viewWillAppear:,
// and the launcher went with it.
- (id)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    [self ios32MakeEraViews];
    _cancelButtonIndex = -1;
    _destructiveButtonIndex = -1;
    _firstOtherButtonIndex = -1;
    return self;
}

// See Ios32AlertView's.
- (id)initWithCoder:(NSCoder*)coder {
    if (!(self = [super initWithCoder:coder])) return nil;
    [self ios32MakeEraViews];
    _cancelButtonIndex = -1;
    _destructiveButtonIndex = -1;
    _firstOtherButtonIndex = -1;
    return self;
}

// The button list and the title label, as subview 0, wherever they are not
// made yet; see Ios32AlertView's.
- (void)ios32MakeEraViews {
    if (!_titles) _titles = [[NSMutableArray alloc] init];
    if (!_buttons) _buttons = [[NSMutableArray alloc] init];
    if (!_titleLabel) {
        _titleLabel = Ios32MakeEraLabel();
        [self insertSubview:_titleLabel atIndex:0];
    }
}

// See Ios32AlertView's.
- (void)ios32WatchLabels {
    if (!_watcher) {
        _watcher = [[Ios32LabelWatcher alloc] init];
        _watcher->ios32_standin = (id<Ios32Retexts>)self;
    }
    [_watcher watch:_titleLabel];
    [_watcher watch:_messageLabel];
}

- (id)initWithTitle:(NSString*)title
           delegate:(id)delegate
  cancelButtonTitle:(NSString*)cancelButtonTitle
destructiveButtonTitle:(NSString*)destructiveButtonTitle
  otherButtonTitles:(NSString*)otherButtonTitles, ... {
    NSMutableArray* others = [NSMutableArray array];
    if (otherButtonTitles) {
        [others addObject:otherButtonTitles];
        va_list rest;
        va_start(rest, otherButtonTitles);
        while (NSString* more = va_arg(rest, NSString*)) [others addObject:more];
        va_end(rest);
    }
    return [self ios32InitWithTitle:title
                           delegate:delegate
                  cancelButtonTitle:cancelButtonTitle
             destructiveButtonTitle:destructiveButtonTitle
                  otherButtonTitles:others];
}

- (void)ios32LetGoOfItsOwn {
    [_watcher ios32StopWatching];
    [_watcher release];
    _watcher = nil;
    Ios32DropDelegate(&_delegate, &_delegateKept);
    [_titles release];
    _titles = nil;
    // Normally nil by now; held for a session torn down with the sheet up.
    [_shownController release];
    _shownController = nil;
    [_titleLabel release];
    _titleLabel = nil;
    [_messageLabel release];
    _messageLabel = nil;
    [_buttons release];
    _buttons = nil;
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}

// See Ios32AlertView's.
- (void)setDelegate:(id)delegate {
    Ios32NameDelegate(&_delegate, &_delegateKept, delegate);
}
- (id)delegate {
    return Ios32DelegateNow(&_delegate);
}
- (void)ios32ForgetDelegate {
    Ios32ForgetDelegate(&_delegate, &_delegateKept);
}

// The title is the label's, as the alert's is; see Ios32AlertView's -title.
- (NSString*)title {
    return _titleLabel.text;
}
- (void)setTitle:(NSString*)title {
    [self ios32MakeEraViews];
    _titleLabel.text = title;
    [self ios32Retext];
}

// And a message, which UIActionSheet published no way to set and iPhone OS 2's
// answered all the same: the sheet was a kind of the modal view the alert was
// too, and a guest of that year sends -setMessage: to its sheet. Unanswered,
// the send raised -- a guest that sends it before showing its sheet raises each
// time and its sheet never opens. It is shown as the controller's message, and
// one set while the sheet is up is shown there at once.
//
// Held, as the alert's is, by a label: made when a message is first set and
// put directly after the title label, where the alert's message label is, so
// that a sheet with a message is laid out as the alert is. A sheet given none
// has none, and its buttons follow its title as they did. Where the era put
// that label among the subviews is not known -- nothing read off a device
// says -- so it is where the alert's is.
- (NSString*)message {
    return _messageLabel.text;
}
- (void)setMessage:(NSString*)message {
    if (!_messageLabel) {
        if (!message) return;
        [self ios32MakeEraViews];
        _messageLabel = Ios32MakeEraLabel();
        // After the title label where that is still one of the sheet's
        // subviews, and first where the guest took it out.
        if (_titleLabel.superview == self) {
            [self insertSubview:_messageLabel aboveSubview:_titleLabel];
        } else {
            [self insertSubview:_messageLabel atIndex:0];
        }
        // A label made while the sheet is up is watched as the others are.
        if (_shownController) [self ios32WatchLabels];
    }
    _messageLabel.text = message;
    [self ios32Retext];
}

// See Ios32AlertView's.
- (void)ios32Retext {
    if (!_shownController) return;
    if (![NSThread isMainThread]) {
        [self retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ios32Retext];
            [self release];
        });
        return;
    }
    _shownController.title = _titleLabel.text;
    _shownController.message = _messageLabel.text;
}

// At the end, and none of the three indices moves. That is UIActionSheet's own
// behaviour and not an accident of this implementation: a button added after
// the initialiser goes after the cancel button it already placed.
- (NSInteger)addButtonWithTitle:(NSString*)title {
    [self ios32MakeEraViews];
    Ios32PutEraButton(self, _titles, _buttons, _titles.count, title ?: @"");
    return (NSInteger)_titles.count - 1;
}

- (NSString*)buttonTitleAtIndex:(NSInteger)index {
    return Ios32EraButtonTitle(_buttons, _titles, index);
}

- (NSInteger)numberOfButtons {
    return (NSInteger)_titles.count;
}

// See Ios32AlertView's.
- (BOOL)isVisible {
    return _shownController != nil || _presenting;
}

// Every way the era spells "put this on screen". Where it is shown from is not
// used: a UIActionSheet slid up from the view it was given, and this comes up
// in the host's own window instead so that it is drawn at the display's
// resolution rather than magnified out of the guest's 320 points -- the same
// reason the alert and the share sheet moved there. See Ios32HostPresenter.
- (void)showInView:(UIView*)view {
    [self ios32Show];
}

- (void)showFromRect:(CGRect)rect inView:(UIView*)view animated:(BOOL)animated {
    [self ios32Show];
}

- (void)showFromToolbar:(id)toolbar {
    [self ios32Show];
}

- (void)showFromTabBar:(id)bar {
    [self ios32Show];
}

- (void)showFromBarButtonItem:(id)item animated:(BOOL)animated {
    [self ios32Show];
}

// See Ios32AlertView's; at the bottom of the screen, and as wide.
- (void)ios32Shape {
    if (!Ios32ShowsDialoguesOfTheEra()) return;
    const CGSize on = Ios32EraScreen(YES);
    const CGSize size = Ios32PlaceEraViews(YES, on.width, _titleLabel, _messageLabel, nil, _buttons,
                                           _cancelButtonIndex, _destructiveButtonIndex);
    self.opaque = NO;
    self.contentMode = UIViewContentModeRedraw;
    self.bounds = CGRectMake(0, 0, size.width, size.height);
    self.center = CGPointMake(on.width / 2, on.height - size.height / 2);
}

- (NSArray*)ios32OwnViews {
    NSMutableArray* own = [NSMutableArray arrayWithArray:_buttons];
    if (_titleLabel) [own addObject:_titleLabel];
    if (_messageLabel) [own addObject:_messageLabel];
    return own;
}

- (BOOL)ios32IsShownItself {
    if (!Ios32ShowsDialoguesOfTheEra()) return NO;
    return _titles.count == 0 || Ios32LeavesRoom(_titleLabel.text) || Ios32LeavesRoom(_messageLabel.text) ||
           Ios32ViewOfTheApps(self, [self ios32OwnViews]) || Ios32DrawsItsOwnDialogue(self, Ios32ActionSheet.class);
}

- (void)drawRect:(CGRect)rect {
    if (Ios32IsAnEraDialogue(_shownController)) Ios32DrawEraPanel(YES, self.bounds);
}

- (void)ios32ShowItselfFrom:(UIViewController*)presenter {
    Ios32EraDialogueController* const era = [[Ios32EraDialogueController alloc] initWithDialogue:self sheet:YES];
    UIAlertController* const was = _shownController;
    _shownController = (UIAlertController*)era;
    if (was) {
        was.popoverPresentationController.delegate = nil;
        [was dismissViewControllerAnimated:NO completion:nil];
        presenter = Ios32HostPresenter() ?: presenter;
        [was release];
    }
    const void* const mine = era;
    [presenter presentViewController:era
                            animated:!was
                          completion:^{
                              if ((const void*)self->_shownController == mine) [self ios32SayPresented];
                          }];
}

- (void)didAddSubview:(UIView*)subview {
    [super didAddSubview:subview];
    if (!_shownController || _told || Ios32IsAnEraDialogue(_shownController)) return;
    if (!Ios32ShowsDialoguesOfTheEra() || ![NSThread isMainThread]) return;
    if (!Ios32ViewOfTheApps(self, [self ios32OwnViews])) return;
    if (UIViewController* presenter = Ios32HostPresenter()) [self ios32ShowItselfFrom:presenter];
}

- (void)ios32EraPressed:(UIButton*)button {
    if (_told || !Ios32IsAnEraDialogue(_shownController)) return;
    const NSUInteger index = [_buttons indexOfObjectIdenticalTo:button];
    if (index == NSNotFound) return;
    [self ios32SayPresented];
    Ios32TellModalDelegate(&_delegate, self, @selector(actionSheet:clickedButtonAtIndex:),
                           @selector(modalView:clickedButtonAtIndex:), (NSInteger)index);
    [self dismissWithClickedButtonIndex:(NSInteger)index animated:YES];
}

- (void)ios32Show {
    // A sheet that has already answered is finished. UIKit would put this one
    // up again; here it would mean a second index for a guest that has already
    // unwound on the first, and the guarantee this class is built around is
    // that there is only ever one.
    if (_shownController || _told || _presenting) return;
    // The main-thread hop Ios32AlertView's -show makes, for its reasons: a
    // guest send is always on the main thread, but a framework may message a
    // guest object from a queue of its own, and that is guest code arriving
    // here from somewhere else. Asynchronously, because waiting for the main
    // thread from inside the thread that pumps the guest is waiting for
    // ourselves.
    if (![NSThread isMainThread]) {
        [self retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ios32Show];
            [self release];
        });
        return;
    }
    // Held for as long as it is on screen, exactly as UIActionSheet held
    // itself: a guest may autorelease the sheet on the line after -showInView:
    // and expect to be called back regardless. Taken before anything below can
    // fail, so that every road down -- ios32Clicked:tapped: and
    // -ios32Dismissed: -- balances it. The delegate is not held; see
    // Ios32NameDelegate.
    [self retain];
    [self ios32MakeEraViews];  // see Ios32AlertView
    [self ios32Shape];
    UIViewController* presenter = Ios32HostPresenter();
    if (!presenter) {
        // Nothing on screen to present from, and the guest is waiting on an
        // index with no timeout behind it. The cancel index is the truth --
        // nothing was chosen -- and -1 where the guest gave no cancel button,
        // which is what UIKit would report for a sheet nobody touched. A sheet
        // with no button at all is given its OK first, as it is below, and
        // answers that: 0, which is what it has always answered here.
        NSLog(@"ios32: nothing on screen can present the action sheet \"%@\"", self.title);
        [self ios32GiveAButtonIfNone];
        [self ios32Clicked:_cancelButtonIndex tapped:NO];
        return;
    }
    // In the words the delegate answers to, as the alert's is told; see
    // Ios32TellModalDelegate. And before the controller is built, for the
    // reason the alert's is: what the delegate changes is what is shown.
    _presenting = YES;
    Ios32TellModalDelegate(&_delegate, self, @selector(willPresentActionSheet:),
                           @selector(willPresentModalView:));
    _presenting = NO;
    presenter = Ios32HostPresenter() ?: presenter;  // see Ios32AlertView
    if ([self ios32IsShownItself]) {
        _saidPresented = NO;
        [self ios32ShowItselfFrom:presenter];
        Ios32NoteLiveAlert(self);
        [self ios32WatchLabels];
        return;
    }
    [self ios32GiveAButtonIfNone];
    UIAlertController* ac =
        [UIAlertController alertControllerWithTitle:_titleLabel.text
                                            message:_messageLabel.text
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    Ios32OfferEraButtons(ac, _buttons, _titles, _cancelButtonIndex, _destructiveButtonIndex,
                         ^(NSInteger index) { [self ios32Pressed:index tapped:YES]; });
    // An action sheet is a popover wherever the width is regular, and a
    // popover with nothing to point at raises on the way up. Anchored to the
    // middle of the presenting view with no arrow, for the reason the share
    // sheet is: the control the guest drew is its own pixels inside the GL
    // surface underneath and nothing on this side knows where it is.
    UIPopoverPresentationController* pop = ac.popoverPresentationController;
    pop.sourceView = presenter.view;
    pop.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds),
                                CGRectGetMidY(presenter.view.bounds), 0, 0);
    pop.permittedArrowDirections = 0;
    // The one dismissal no action handler covers. In the sheet presentation a
    // tap outside runs the cancel action and this is never needed; in the
    // popover one UIKit drops the cancel button altogether and closes on an
    // outside tap with nothing called at all, which is a guest waiting for
    // ever. If UIKit keeps this delegate for itself the guarantee is no worse
    // than it would have been without it.
    pop.delegate = self;
    _shownController = [ac retain];
    _saidPresented = NO;
    Ios32NoteLiveAlert(self);
    [self ios32WatchLabels];
    const void* const mine = ac;
    [presenter presentViewController:ac
                            animated:YES
                          completion:^{
                              if ((const void*)self->_shownController == mine) [self ios32SayPresented];
                          }];
}

// -didPresentActionSheet:, once for the controller that is up and before
// anything the delegate hears of its end, for the reason the alert's is; see
// Ios32AlertView's -ios32SayPresented.
- (void)ios32SayPresented {
    if (!_shownController || _saidPresented) return;
    _saidPresented = YES;
    Ios32TellModalDelegate(&_delegate, self, @selector(didPresentActionSheet:),
                           @selector(didPresentModalView:));
}

// A sheet with no button gets one, as the alert does, and it is the cancel
// button: pressing it chooses nothing. After the delegate has been told,
// where there is a delegate to tell, so that what it was shown is what the
// guest built.
- (void)ios32GiveAButtonIfNone {
    if (_titles.count) return;
    Ios32PutEraButton(self, _titles, _buttons, 0, @"OK");
    _cancelButtonIndex = 0;
}

// The guest taking its sheet down with an index, as the alert's: nothing was
// clicked, so the delegate is told only that the sheet will go, before the
// controller starts to, and that it went, once it has -- not
// -actionSheet:clickedButtonAtIndex:, which UIActionSheet sent for a button
// a person pressed. See Ios32AlertView's. The flag is set here, so that a
// press or a popover's closing while it goes is nothing.
- (void)dismissWithClickedButtonIndex:(NSInteger)index animated:(BOOL)animated {
    if (!_shownController || _told) return;
    _told = YES;
    UIAlertController* shown = _shownController;
    // Up before it goes; see -ios32SayPresented.
    [self ios32SayPresented];
    if (_shownController != shown) return;
    Ios32TellModalDelegate(&_delegate, self, @selector(actionSheet:willDismissWithButtonIndex:),
                           @selector(modalView:willDismissWithButtonIndex:), index);
    [shown dismissViewControllerAnimated:animated
                              completion:^{
                                  Ios32SayFromTheMainLoop(^{ [self ios32Dismissed:index]; });
                              }];
}

// The guest's dismissal is over: the delegate hears that the sheet went, and
// the hold -ios32Show took on the sheet goes back, as after a press.
- (void)ios32Dismissed:(NSInteger)index {
    UIAlertController* was = _shownController;
    _shownController = nil;
    if (Ios32IsAnEraDialogue(was)) [(Ios32EraDialogueController*)was ios32LetGo];
    [_watcher ios32StopWatching];
    Ios32TellModalDelegate(&_delegate, self, @selector(actionSheet:didDismissWithButtonIndex:),
                           @selector(modalView:didDismissWithButtonIndex:), index);
    [was release];
    [self release];  // the retain -ios32Show took to stay alive while on screen
}

// The sheet went away without a button being chosen, which only the popover
// presentation can do: a tap outside it. On the iPad a sheet was a popover,
// with no cancel button drawn, and a tap outside it was that button's press:
// the delegate heard -actionSheet:clickedButtonAtIndex: with the cancel
// button's index -- -1 for a sheet given none -- and then that it would go
// and that it went, as for any press. -actionSheetCancel: is not that: it is
// the system cancelling the sheet (the Home button, UIActionSheet.h says),
// and a delegate that answers it heard it in place of the click, never
// beside it. The launcher never cancels a sheet so, and the stand-in sent
// both here, so a delegate with both methods heard the sheet end twice.
- (void)popoverPresentationControllerDidDismissPopover:
    (UIPopoverPresentationController*)popover {
    [self ios32Pressed:_cancelButtonIndex tapped:NO];
}

// A button on screen was pressed, or a popover was closed by a tap outside it,
// which is the cancel button's press. The flag makes it exactly once, together
// with the guest's own dismissal -- a second call is harmless and a missing one
// is a guest that never runs again.
- (void)ios32Pressed:(NSInteger)index tapped:(BOOL)tapped {
    if (_told) return;
    _told = YES;
    Ios32SayFromTheMainLoop(^{ [self ios32Clicked:index tapped:tapped]; });
}

// The one place the delegate hears which button was clicked: the one pressed,
// or the cancel button where nothing could present the sheet at all. `tapped`
// where a button on screen was pressed, whose view's own targets hear of it
// then; see Ios32SendEraButtonActions.
- (void)ios32Clicked:(NSInteger)index tapped:(BOOL)tapped {
    _told = YES;
    // A sheet that was put up was up before it was pressed; one nothing could
    // present was never up and hears no such thing. See -ios32SayPresented.
    [self ios32SayPresented];
    UIAlertController* was = _shownController;
    _shownController = nil;
    [_watcher ios32StopWatching];
    // Each with the delegate read again and held only while it is told; see
    // Ios32AlertView's.
    Ios32TellModalDelegate(&_delegate, self, @selector(actionSheet:clickedButtonAtIndex:),
                           @selector(modalView:clickedButtonAtIndex:), index);
    Ios32TellModalDelegate(&_delegate, self, @selector(actionSheet:willDismissWithButtonIndex:),
                           @selector(modalView:willDismissWithButtonIndex:), index);
    if (tapped) Ios32SendEraButtonActions(_buttons, index);
    Ios32TellModalDelegate(&_delegate, self, @selector(actionSheet:didDismissWithButtonIndex:),
                           @selector(modalView:didDismissWithButtonIndex:), index);
    [was release];
    [self release];  // the retain -ios32Show took to stay alive while on screen
}

@end

// UIPopoverController, which raises the moment it is made anywhere but on an
// iPad: "-[UIPopoverController initWithContentViewController:] called when not
// running under UIUserInterfaceIdiomPad". An iPad-only guest is told it is on
// one -- see guestIsPad -- and the device under it is a phone, so the first
// popover such a guest makes ends the action that made it. Where a screen is
// opened in one, its button does nothing. On an iPad, where a universal guest
// is told it is on one too, the real class would not raise; the stand-in is
// taken there all the same, so a popover is one thing whatever the device.
//
// The same popover through the API that replaced it: the content presented as
// UIModalPresentationPopover from the bridge's own window, kept a popover on a
// compact screen rather than adapted into a sheet, and pointed at what the
// guest pointed at. The delegate hears what UIPopoverController's would have:
// asked before a tap outside closes it and told afterwards, and -- UIKit's rule
// -- told nothing when the guest closes it itself.
//
// An iPad app sizes a popover for an iPad's screen, and UIKit cuts one that does
// not fit to the room there is: on a phone held upright a page of 540 points
// lost its right third, with the switches on it. Its content is drawn smaller
// instead, whole: the view has a scale and UIKit gives it a smaller frame, which
// leaves its bounds, all the app sees, the size the app asked for
// (popoverContentScale). A list that is too long is left to scroll, and so is a
// page that named no height.
//
// The size is the page's own where the app gives the popover none. Before iOS 7
// contentSizeForViewInPopover and preferredContentSize were one property, 320 by
// 1100 until it was set and under a navigation bar the top page's with the bar's
// height (an iPhone of iOS 9, tools/devprobe, fw.contentsize.*); today they are
// two, and UIKit reads the newer alone. A page names its size as late as in its
// -viewWillAppear:, and the next page pushed has one of its own: the popover is
// fitted again.
//
// What was behind the content was dark blue before iOS 7, the popover's own
// picture, and an app that left its page clear wrote on it in white. Today's is
// light glass. A bar in the content is made what the launcher makes the bars in
// the guest's windows; see guestPopoverContents.
//
// The content carries kIos32PopoverContent while it is up, so that the
// presentation hook in bindClasses leaves it a popover instead of making it
// the full screen every other guest presentation is.
static char kIos32PopoverContent;
static NSMutableArray<UIViewController*>* g_ios32_popover_contents = nil;
//
// An appearance container, as UIPopoverController was: an app may dress its bar
// buttons with -appearanceWhenContainedIn:[UIPopoverController class], and
// UIKit raises that a stand-in which is not one "does not conform to the
// UIAppearanceContainer protocol" out of the guest's
// -application:didFinishLaunchingWithOptions:, which ends its launch there. The
// protocol has nothing to implement; it is a promise about the class.
@interface Ios32PopoverController
    : NSObject <UIPopoverPresentationControllerDelegate, UIAppearanceContainer> {
    UIViewController* _content;
    NSArray* _passthrough;
    UIColor* _tint;
    CGSize _size;
    // The scale its content is drawn at while it is up, the size asked for the
    // content and what the content was given for it.
    CGFloat _scale;
    CGSize _asked, _given;
    // The content's own preferredContentSize, which it is given back.
    CGSize _own;
    // While it is up: the page on top, weakly, whose size it was last given, and
    // what looks for another once a turn of the loop.
    id _page;
    CFRunLoopObserverRef _looks;
    BOOL _fitting;
    NSUInteger _arrow;
    // Held from the presentation to the dismissal: a guest may let go of its
    // reference the moment the popover is up, and the delegate is told about
    // a dismissal that can come at any time after.
    BOOL _visible;
    // The delegate, weakly, as the dialogues name theirs: see
    // Ios32NameDelegate, whose switch it is not under -- it never kept its
    // delegate for life. `_delegateKept` is always NO.
    id _delegate;
    BOOL _delegateKept;
}
// Weak, as UIPopoverController's is in the SDK's header and in the runtime.
@property(nonatomic, assign) id delegate;
@property(nonatomic, assign) UIEdgeInsets popoverLayoutMargins;
@property(nonatomic, assign) Class popoverBackgroundViewClass;
@end

static UIViewController* Ios32PageOnTop(UIViewController* content) {
    UIViewController* top = content;
    for (int i = 0; i < 4; ++i) {
        UIViewController* in = nil;
        if ([top isKindOfClass:UINavigationController.class])
            in = ((UINavigationController*)top).topViewController;
        else if ([top isKindOfClass:UITabBarController.class])
            in = ((UITabBarController*)top).selectedViewController;
        if (!in) break;
        top = in;
    }
    return top;
}

// Whether what a popover shows scrolls down: a scroll view that has most of the
// height of the screen on top of the content's controllers.
static bool Ios32PopoverScrolls(UIViewController* content) {
    UIView* const page = Ios32PageOnTop(content).view;
    NSMutableArray<UIView*>* look = [NSMutableArray arrayWithObject:page];
    for (NSUInteger i = 0; i < look.count && i < 64; ++i) {
        UIView* const v = look[i];
        if (v.hidden) continue;
        if ([v isKindOfClass:UIScrollView.class] &&
            (v == page || v.bounds.size.height >= page.bounds.size.height * 0.6))
            return true;
        [look addObjectsFromArray:v.subviews];
    }
    return false;
}

@interface Ios32PopoverController ()
- (void)ios32AskAgain;
@end

// The popovers that are up, which are held while they are.
static NSMutableArray<Ios32PopoverController*>* g_ios32_popovers = nil;

// What a guest's controller says of its size reaches a popover that is up
// before UIKit takes it: the newer property through UIKit's own word to the
// presentation controller, the older one, which nothing in UIKit hears today, as
// it is set.
static void Ios32HearContentSizes(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        auto after = [](Class where, SEL sel, id (^made)(IMP)) {
            Method const m = class_getInstanceMethod(where, sel);
            if (!m) return;
            IMP const now = imp_implementationWithBlock(made(method_getImplementation(m)));
            if (!class_addMethod(where, sel, now, method_getTypeEncoding(m))) method_setImplementation(m, now);
        };
        void (^ask)(void) = ^{
            for (Ios32PopoverController* each in [[g_ios32_popovers copy] autorelease]) [each ios32AskAgain];
        };
        SEL const told = @selector(preferredContentSizeDidChangeForChildContentContainer:);
        after([UIPopoverPresentationController class], told, ^id(IMP was) {
            return [[^(id self, id content) {
                ask();
                ((void (*)(id, SEL, id))was)(self, told, content);
            } copy] autorelease];
        });
        SEL const set = NSSelectorFromString(@"setContentSizeForViewInPopover:");
        after([UIViewController class], set, ^id(IMP was) {
            return [[^(id self, CGSize size) {
                ((void (*)(id, SEL, CGSize))was)(self, set, size);
                if (NSThread.isMainThread) ask();
            } copy] autorelease];
        });
    });
}

static CGSize Ios32SizeByItsOlderName(UIViewController* vc) {
    return ((CGSize (*)(id, SEL))objc_msgSend)(vc, NSSelectorFromString(@"contentSizeForViewInPopover"));
}

// The height a page had that named none: as much as the screen gave it.
static const CGFloat kIos32PopoverOpenHeight = 1100;

@implementation Ios32PopoverController

// UIKit's own refusal, kept for a guest told it is not on an iPad. An
// iPhone of iOS 9 raises here (tools/devprobe,
// ownership.UIPopoverController.delegate.released), as every iPhone did since
// the class came in iOS 3.2, and a guest that runs on a phone was written
// against that: a universal app asks the idiom before it makes one, and one
// that does not catches the raise or never ran on a phone. Taken here, the
// stand-in made a popover on a phone for a guest that asked for one where
// the device would have said no -- a guest that tries the class and takes
// the iPhone's way on the raise was put on the iPad's. A guest told it is on
// an iPad -- an iPad-only app, or a universal one on an iPad; see guestIsPad
// -- is made its popover, whatever the device under it. Before anything of
// the object is set up; what +alloc made is left as it was.
- (id)initWithContentViewController:(UIViewController*)content {
    if (!ios32::guestIsPad()) {
        [NSException raise:NSInvalidArgumentException
                    format:@"-[UIPopoverController initWithContentViewController:] called when "
                           @"not running under UIUserInterfaceIdiomPad."];
    }
    if (!(self = [super init])) return nil;
    _content = [content retain];
    _arrow = UIPopoverArrowDirectionUnknown;
    return self;
}

- (void)ios32LetGoOfItsOwn {
    Ios32DropDelegate(&_delegate, &_delegateKept);
    [_content release];
    _content = nil;
    [_passthrough release];
    _passthrough = nil;
    [_tint release];
    _tint = nil;
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}

// Named weakly, not retained; see Ios32NameDelegate.
- (void)setDelegate:(id)delegate {
    Ios32NameDelegate(&_delegate, &_delegateKept, delegate, false);
}
- (id)delegate {
    return Ios32DelegateNow(&_delegate);
}
// The session is over with this one up: off the lists of those that are, which
// the process keeps. Its content left there was a corpse as the next session's
// bars were settled, and the launcher ended on it.
- (void)ios32ForgetDelegate {
    Ios32ForgetDelegate(&_delegate, &_delegateKept);
    [self ios32Gone];
}

- (UIViewController*)contentViewController { return _content; }
- (void)setContentViewController:(UIViewController*)content {
    [self setContentViewController:content animated:NO];
}
// Taken for the next presentation. One already on screen keeps what it has.
- (void)setContentViewController:(UIViewController*)content animated:(BOOL)animated {
    if (content == _content) return;
    [content retain];
    [_content release];
    _content = content;
}

- (CGSize)popoverContentSize {
    return _size.width > 0 && _size.height > 0 ? _size : [self ios32SizeOfThePage];
}
- (void)setPopoverContentSize:(CGSize)size { [self setPopoverContentSize:size animated:NO]; }
- (void)setPopoverContentSize:(CGSize)size animated:(BOOL)animated {
    _size = size;
    [self ios32AskAgain];
}

// The size the content asks for, whichever of the two names it says it by. A
// navigation controller asks for its top page's, with its bar on top.
- (CGSize)ios32SizeOfThePage {
    const bool one_property = ios32::guestLinkedSdkTold() < 7.0;
    const CGSize older = Ios32SizeByItsOlderName(_content);
    CGSize newer = _content.preferredContentSize;
    UIViewController* const top = [_content isKindOfClass:UINavigationController.class]
                                      ? ((UINavigationController*)_content).topViewController
                                      : nil;
    const CGFloat bar = top ? fmax(older.height - Ios32SizeByItsOlderName(top).height, 0) : 0;
    // What this object put there is not the guest's word.
    if (_scale > 0 && CGSizeEqualToSize(newer, _given))
        newer = _own.height > 0 ? CGSizeMake(_own.width, _own.height + bar) : CGSizeZero;
    const CGSize page = top ? top.preferredContentSize : CGSizeZero;
    if (page.width > 0 && page.height > 0) newer = CGSizeMake(page.width, page.height + bar);
    for (const CGSize size : {one_property ? older : newer, one_property ? newer : older}) {
        if (size.width > 0 && size.height > 0) return size;
    }
    return CGSizeMake(320, kIos32PopoverOpenHeight);
}

// The height a navigation controller adds for its bar to the size it is given.
- (CGFloat)ios32BarOver:(CGSize)size {
    const BOOL fitting = _fitting;
    _fitting = YES;
    _content.preferredContentSize = size;
    _fitting = fitting;
    const CGFloat bar = _content.preferredContentSize.height - size.height;
    return bar > 0 && [_content isKindOfClass:UINavigationController.class] ? bar : 0;
}
- (CGSize)ios32SizeWithoutItsBar {
    const CGSize said = _content.preferredContentSize;
    if (!(said.width > 0 && said.height > 0)) return CGSizeZero;
    const CGFloat bar = [self ios32BarOver:said];
    return CGSizeMake(said.width, fmax(said.height - bar, 0));
}

- (void)ios32AskAgain {
    if (_fitting || ![self isPopoverVisible]) return;
    const CGSize size = self.popoverContentSize;
    objc_storeWeak(&_page, Ios32PageOnTop(_content));
    const bool as_given = CGSizeEqualToSize(_content.preferredContentSize, _given);
    if (as_given && CGSizeEqualToSize(size, _asked)) return;
    if (!as_given) _own = [self ios32SizeWithoutItsBar];
    UIPopoverPresentationController* const pop = _content.popoverPresentationController;
    pop.permittedArrowDirections = [self ios32FitTo:size
                                               from:pop.sourceRect
                                             arrows:pop.permittedArrowDirections];
}

// Gives the content the size the guest asked for, scaled where the screen has
// no room for that, and answers the arrows it may have. Beside what it points
// at there is less room than the screen has: content that can be larger without
// an arrow has none, and UIKit puts it over the middle of that.
- (NSUInteger)ios32FitTo:(CGSize)size from:(CGRect)at arrows:(NSUInteger)arrows {
    if (!(size.width > 0 && size.height > 0)) return arrows;
    _asked = size;
    _fitting = YES;
    const CGFloat bar = [self ios32BarOver:size];
    // A size of the popover's own was the page's and a bar of 44 points; the bar
    // is taller today, and the page keeps what it had.
    if (bar > 44 && CGSizeEqualToSize(size, _size)) size.height += bar - 44;
    // While it is up, the controller that can present is its own content.
    UIView* const host = _content.popoverPresentationController.sourceView ?: Ios32HostPresenter().view;
    const UIEdgeInsets safe = host.safeAreaInsets;
    const CGFloat margin = 28, arrow = 14;  // UIKit's, measured
    const CGRect free = UIEdgeInsetsInsetRect(
        host.bounds, UIEdgeInsetsMake(fmax(safe.top, margin), fmax(safe.left, margin),
                                      fmax(safe.bottom, margin), fmax(safe.right, margin)));
    const bool scrolls = size.height >= kIos32PopoverOpenHeight || Ios32PopoverScrolls(_content);
    auto scaleIn = [&](CGFloat across, CGFloat down) -> CGFloat {
        if (!(across > 0) || !(down > 0)) return 0;
        return ios32::popoverContentScale(size.width, size.height, across, down, scrolls);
    };
    const CGFloat scale = scaleIn(free.size.width, free.size.height);
    if (scale < 1 || (!scrolls && arrows)) {
        const CGFloat across = free.size.width, down = free.size.height;
        const struct { NSUInteger way; CGFloat across, down; } beside[] = {
            {UIPopoverArrowDirectionUp, across, CGRectGetMaxY(free) - CGRectGetMaxY(at) - arrow},
            {UIPopoverArrowDirectionDown, across, CGRectGetMinY(at) - CGRectGetMinY(free) - arrow},
            {UIPopoverArrowDirectionLeft, CGRectGetMaxX(free) - CGRectGetMaxX(at) - arrow, down},
            {UIPopoverArrowDirectionRight, CGRectGetMinX(at) - CGRectGetMinX(free) - arrow, down},
        };
        NSUInteger as_large = 0;
        for (const auto& b : beside)
            if ((arrows & b.way) && scaleIn(b.across, b.down) >= scale) as_large |= b.way;
        arrows = as_large;
    }
    if (scale < 1 || (_scale > 0 && _scale < 1))
        _content.view.transform = CGAffineTransformMakeScale(scale, scale);
    _scale = scale;
    _content.preferredContentSize = CGSizeMake(size.width * scale, size.height * scale - bar);
    _given = _content.preferredContentSize;
    _fitting = NO;
    static std::atomic<uint32_t> said{0};
    if (scale < 1 && said.fetch_add(1, std::memory_order_relaxed) < 4) {
        NSLog(@"ios32: the popover of %s, %.0fx%.0f, is drawn at %.2f of that: the screen has "
              @"room for %.0fx%.0f",
              object_getClassName(_content), size.width, size.height, scale, free.size.width,
              free.size.height);
    }
    return arrows;
}

// Asked of the content rather than kept: a guest's content may dismiss itself,
// and that is a road this object never hears about.
- (BOOL)isPopoverVisible { return _visible && _content.presentingViewController != nil; }
- (BOOL)popoverVisible { return [self isPopoverVisible]; }
- (UIPopoverArrowDirection)popoverArrowDirection {
    return [self isPopoverVisible] ? _arrow : UIPopoverArrowDirectionUnknown;
}

- (NSArray*)passthroughViews { return _passthrough; }
- (void)setPassthroughViews:(NSArray*)views {
    [views retain];
    [_passthrough release];
    _passthrough = views;
}
- (UIColor*)backgroundColor { return _tint; }
- (void)setBackgroundColor:(UIColor*)color {
    [color retain];
    [_tint release];
    _tint = color;
    [self ios32LayTheGround];
}

- (void)presentPopoverFromRect:(CGRect)rect
                        inView:(UIView*)view
      permittedArrowDirections:(UIPopoverArrowDirection)arrows
                      animated:(BOOL)animated {
    [self ios32PresentFrom:view rect:rect item:nil arrows:arrows animated:animated];
}

// The item's own place, where it is on screen: the guest's bar is in the
// guest's window and this presents from another, and the presentation
// controller's barButtonItem looks for the item in its own. Its custom view
// where it has one, and otherwise where Ios32BarItemFrameIn finds it.
- (void)presentPopoverFromBarButtonItem:(UIBarButtonItem*)item
               permittedArrowDirections:(UIPopoverArrowDirection)arrows
                               animated:(BOOL)animated {
    UIView* view = item.customView;
    [self ios32PresentFrom:view rect:view.bounds item:view ? nil : item arrows:arrows animated:animated];
}

- (void)ios32PresentFrom:(UIView*)view
                    rect:(CGRect)rect
                    item:(UIBarButtonItem*)item
                  arrows:(NSUInteger)arrows
                animated:(BOOL)animated {
    if (_visible && !_content.presentingViewController) [self ios32Gone];
    if (!_content || _visible) return;
    UIViewController* presenter = Ios32HostPresenter();
    if (!presenter) {
        NSLog(@"ios32: nothing on screen can present the popover of %s",
              object_getClassName(_content));
        return;
    }
    UIView* host = presenter.view;
    _content.modalPresentationStyle = UIModalPresentationPopover;
    UIPopoverPresentationController* pop = _content.popoverPresentationController;
    // Where the guest pointed, carried across into this window -- through the
    // screen, so the guest window's own transform comes with it. Anchored to
    // the middle with no arrow when what it pointed at is not on screen, for
    // the reason the action sheet is.
    pop.sourceView = host;
    const CGRect item_at = item ? Ios32BarItemFrameIn(item, host) : CGRectNull;
    if (view.window || !CGRectIsNull(item_at)) {
        pop.sourceRect = view.window ? [view convertRect:rect toCoordinateSpace:host] : item_at;
        _arrow = arrows;
    } else {
        pop.sourceRect = CGRectMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds), 0, 0);
        arrows = 0;
        _arrow = UIPopoverArrowDirectionUnknown;
    }
    Ios32HearContentSizes();
    // A page may name its size only as it is loaded.
    (void)_content.view;
    _own = [self ios32SizeWithoutItsBar];
    pop.permittedArrowDirections = [self ios32FitTo:[self popoverContentSize]
                                               from:pop.sourceRect
                                             arrows:arrows];
    pop.passthroughViews = _passthrough;
    pop.delegate = self;
    objc_setAssociatedObject(_content, &kIos32PopoverContent, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    _visible = YES;
    [self retain];
    // Forgets its delegate if it is still up when the session ends; see
    // Ios32DismissAlerts.
    Ios32NoteLiveAlert(self);
    if (!g_ios32_popover_contents) g_ios32_popover_contents = [[NSMutableArray alloc] init];
    [g_ios32_popover_contents addObject:_content];
    if (!g_ios32_popovers) g_ios32_popovers = [[NSMutableArray alloc] init];
    [g_ios32_popovers addObject:self];
    objc_storeWeak(&_page, Ios32PageOnTop(_content));
    __block Ios32PopoverController* const me = self;
    _looks = CFRunLoopObserverCreateWithHandler(
        nullptr, kCFRunLoopBeforeWaiting, true, 0, ^(CFRunLoopObserverRef looks, CFRunLoopActivity) {
            if (!ios32::ObjCBridge::live()) {
                CFRunLoopObserverInvalidate(looks);
            } else if (objc_loadWeak(&me->_page) != Ios32PageOnTop(me->_content)) {
                [me ios32AskAgain];
            }
        });
    CFRunLoopAddObserver(CFRunLoopGetMain(), _looks, kCFRunLoopCommonModes);
    [presenter presentViewController:_content animated:animated completion:^{ [self ios32LayTheGround]; }];
    if (ios32::ObjCBridge* bridge = ios32::ObjCBridge::live()) bridge->settleGuestBarsSoon();
}

- (void)dismissPopoverAnimated:(BOOL)animated {
    if (!_visible) return;
    [_content.presentingViewController dismissViewControllerAnimated:animated completion:nil];
    [self ios32Gone];
}

// What every way down ends in, once.
- (void)ios32Gone {
    if (!_visible) return;
    _visible = NO;
    objc_setAssociatedObject(_content, &kIos32PopoverContent, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [g_ios32_popover_contents removeObject:_content];
    [g_ios32_popovers removeObject:self];
    objc_storeWeak(&_page, nil);
    if (_looks) {
        CFRunLoopObserverInvalidate(_looks);
        CFRelease(_looks);
        _looks = nullptr;
    }
    // The content is the guest's again, which may show it elsewhere.
    if (CGSizeEqualToSize(_content.preferredContentSize, _given)) _content.preferredContentSize = _own;
    if (_scale > 0 && _scale < 1) _content.viewIfLoaded.transform = CGAffineTransformIdentity;
    _scale = 0;
    [self autorelease];
}

// What shows through a page the app left clear: the colour the app gave the
// popover, or the era's dark blue. It goes on the view the content is in and not
// on the presentation controller, whose backgroundColor has today's UIKit run
// the content on under the arrow, with its top edge cut.
- (void)ios32LayTheGround {
    UIColor* const ground =
        _tint ?: ios32::guestLinkedSdkTold() < 7.0
            ? [UIColor colorWithRed:0.05 green:0.09 blue:0.17 alpha:1]
            : nil;
    if (_visible && ground) _content.viewIfLoaded.superview.backgroundColor = ground;
}

- (void)presentationController:(UIPresentationController*)controller
    willPresentWithAdaptiveStyle:(UIModalPresentationStyle)style
           transitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext>) {
        [self ios32LayTheGround];
    } completion:nil];
}

// A popover on a phone too. Without this a compact width turns it into a
// sheet, which is the presentation this class exists to avoid.
- (UIModalPresentationStyle)adaptivePresentationStyleForPresentationController:
    (UIPresentationController*)controller {
    return UIModalPresentationNone;
}
- (UIModalPresentationStyle)
    adaptivePresentationStyleForPresentationController:(UIPresentationController*)controller
                                       traitCollection:(UITraitCollection*)traits {
    return UIModalPresentationNone;
}

- (BOOL)presentationControllerShouldDismiss:(UIPresentationController*)controller {
    // Held for the length of the call; see Ios32NameDelegate.
    id d = Ios32DelegateRetained(&_delegate);
    BOOL should = YES;
    if ([d respondsToSelector:@selector(popoverControllerShouldDismissPopover:)]) {
        // A guest's BOOL, read as its byte; see guestBoolAsThisSides.
        should = ((ios32::GuestBOOL (*)(id, SEL, id))objc_msgSend)(
                     d, @selector(popoverControllerShouldDismissPopover:), self) != 0;
    }
    [d release];
    return should;
}

- (void)presentationControllerDidDismiss:(UIPresentationController*)controller {
    [self retain];
    [self ios32Gone];
    Ios32SayFromTheMainLoop(^{
        id d = Ios32DelegateRetained(&self->_delegate);
        if ([d respondsToSelector:@selector(popoverControllerDidDismissPopover:)]) {
            ((void (*)(id, SEL, id))objc_msgSend)(d, @selector(popoverControllerDidDismissPopover:),
                                                  self);
        }
        [d release];
    });
    [self release];
}

@end

// See objc_bridge.h.
void* ios32::guestPopoverContents() { return [[g_ios32_popover_contents copy] autorelease]; }

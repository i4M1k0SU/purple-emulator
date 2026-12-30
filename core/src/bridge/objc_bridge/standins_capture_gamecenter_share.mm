// Part of core/src/bridge/objc_bridge.mm: stand-in classes: the camera's capture shim and fake device, Game Center's notice and controller, the media picker, and the share sheet.
// The delegate AVFoundation is actually given.
//
// The guest's own cannot be it. AVFoundation calls back on a queue of its own
// choosing, and a guest method running there would be guest code on a host
// thread -- racing the guest heap, the handle table and the interpreter, the
// same reason ObjCBridge::createThread makes no host threads. So this stands
// in front and does the one thing that is safe from another thread: take the
// frame. The guest's delegate is called from the pump instead; see
// ObjCBridge::deliverCameraFrame.
@interface Ios32CaptureShim : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property(nonatomic, assign) ios32::ObjCBridge* objcBridge;
@end

@implementation Ios32CaptureShim
- (void)captureOutput:(AVCaptureOutput*)output
    didOutputSampleBuffer:(CMSampleBufferRef)sample
           fromConnection:(AVCaptureConnection*)connection {
    if (_objcBridge) _objcBridge->postCameraFrame(sample, connection);
}
@end

// A camera where the machine has none.
//
// The iOS Simulator has no AVCaptureDevice at all -- not a refused one, none:
// granting the camera privilege with `simctl privacy grant camera` and asking
// again still answers an empty list, because Apple does not put the Mac's
// camera behind the simulator's AVFoundation. So every app whose subject is the
// camera can only ever be tried on the phone, and one whose whole game is an AR
// skeleton tracker costs a device round trip per question.
//
// What the guest actually needs is not a device but frames arriving at its
// sample-buffer delegate, and that path already exists whole: postCameraFrame
// takes a CMSampleBuffer from any thread and deliverCameraFrame runs it into
// the guest on the pump. So this supplies the two objects the guest has to hold
// -- a device and an input -- and a timer that makes the frames. The session and
// the output stay the real ones the guest built; they simply never run.
//
// Every selector but the handful an app of this era asks is answered by
// forwarding to a zero: a stand-in that raises on the first thing it was not
// taught is a stand-in that has to be taught everything before it is worth
// anything, and nought is what "no torch, no focus, position unspecified"
// looks like in all of them.
@interface Ios32FakeCaptureDevice : NSObject
@end

@implementation Ios32FakeCaptureDevice
- (NSString*)uniqueID { return @"ios32.fake.camera"; }
- (NSString*)modelID { return @"ios32 synthetic camera"; }
- (NSString*)localizedName { return @"ios32 synthetic camera"; }
- (NSString*)manufacturer { return @"ios32"; }
// Front, because an AR tracker that frames a person expects the mirror.
- (NSInteger)position { return AVCaptureDevicePositionFront; }
- (BOOL)hasMediaType:(NSString*)type { return [type isEqualToString:AVMediaTypeVideo]; }
- (BOOL)supportsAVCaptureSessionPreset:(NSString*)preset { return YES; }
- (BOOL)isConnected { return YES; }
- (BOOL)lockForConfiguration:(NSError**)err {
    if (err) *err = nil;
    return YES;
}
- (void)unlockForConfiguration {}
- (NSMethodSignature*)methodSignatureForSelector:(SEL)sel {
    // One signature for everything unknown: no arguments, a word of return.
    // The invocation below never reads the arguments, and a word is wide
    // enough for the BOOLs and enumerations these questions are.
    NSMethodSignature* known = [super methodSignatureForSelector:sel];
    return known ?: [NSMethodSignature signatureWithObjCTypes:"q@:"];
}
- (void)forwardInvocation:(NSInvocation*)invocation {
    long long zero = 0;
    [invocation setReturnValue:&zero];
}
@end

// The input the guest hands its session. Nothing is ever asked of it -- the
// session it goes into never runs -- so it exists to be a distinct object the
// addInput: hook can recognise.
@interface Ios32FakeCaptureInput : NSObject
@end

@implementation Ios32FakeCaptureInput
- (NSMethodSignature*)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature* known = [super methodSignatureForSelector:sel];
    return known ?: [NSMethodSignature signatureWithObjCTypes:"q@:"];
}
- (void)forwardInvocation:(NSInvocation*)invocation {
    long long zero = 0;
    [invocation setReturnValue:&zero];
}
@end

// GKLeaderboardViewController and GKAchievementViewController, on top of
// something that can be closed.
//
// Both classes are still in the runtime on iOS 26 and both still present, so
// nothing fails on the way in -- the failure is a process away. What they show
// is the Game Center dashboard, and the moment a guest presents one the system
// log says "[GameKit:GameCenterOverlayService] Could not create endpoint for
// service name: com.apple.GameOverlayUI.dashboard-service". The sheet is
// presented regardless, empty, and no dashboard means nothing ever sends the
// guest its -...ViewControllerDidFinish:. The game goes on drawing underneath
// while every touch lands on the empty sheet, which is controls dead and no
// recovery.
//
// A working dashboard is not available to substitute. The scores live under
// the guest's own Game Center configuration and these guests run in the host's
// bundle, so there is nothing on Apple's side that would answer for them
// however the screen is opened -- GKGameCenterViewController included. What the
// guest is given instead is a view controller that says so and can be
// dismissed, dismissal being the part it cannot do without: that is what sends
// the delegate callback its state machine is waiting on.
//
// What it says it says in an alert. It was a sheet of its own first, a page
// with a sentence and a close button, and a page is the shape of the dashboard
// it was standing in for -- it read as Game Center having opened and being
// empty. There is nothing to look at and one thing to do, and that is an
// alert: the system's own way of saying a thing is not available, with one
// button and no other way out.

// The alert's way back to the stand-in that put it up.
//
// The alert is the host's, put up in the host's window rather than in the
// guest's, so its going never reaches the controller the guest presented.
// Its button is the one way out it has -- an alert cannot be dragged away the
// way the sheet before it could -- so the button's handler carries it back.
// Not by capturing the stand-in: a block copied by UIAlertAction retains what
// it captures, and the stand-in would then live as long as the alert, past a
// session torn down underneath it, to message a guest delegate that has gone.
// This is captured instead, and its pointer back is cut when the stand-in goes.
@interface Ios32GameCenterNotice : NSObject {
@public
    // Unretained, and safe because it is the other way round that owns: the
    // stand-in holds this and cuts the pointer before it goes.
    __unsafe_unretained id ios32_owner;
}
@end

@implementation Ios32GameCenterNotice
- (void)ios32Closed {
    Ios32SayFromTheMainLoop(^{ [self->ios32_owner performSelector:@selector(ios32NoticeClosed)]; });
}
@end

@interface Ios32GameCenterViewController : UIViewController {
    // Named weakly, not retained, as GameKit's and MediaPlayer's were: a
    // weak reference of the runtime's, and whether the stand-in retains it
    // as well (under the switch alone). See Ios32NameDelegate.
    id _delegate;
    BOOL _delegateKept;
    SEL _finished;
    UIAlertController* _alert;        // the message, while it is up on the host's side
    Ios32GameCenterNotice* _notice;   // and the way back from its button
    BOOL _shown;
    BOOL _told;
    // The notice's button was pressed: the screen comes down because of it,
    // and the delegate is told once it is down. See -viewDidDisappear:.
    BOOL _closed;
    NSString* _category;
    NSInteger _timeScope;
}
@end

using ios32::hostWords;

@implementation Ios32GameCenterViewController

// Which of the two screens was asked for is settled by the setter the guest
// uses, so one class can stand behind both classrefs.
- (void)ios32SetDelegate:(id)delegate finished:(SEL)finished {
    // See Ios32NameDelegate.
    Ios32NameDelegate(&_delegate, &_delegateKept, delegate);
    _finished = finished;
}

// The session is ending with the notice up; see Ios32ForgetDelegate.
- (void)ios32ForgetDelegate {
    Ios32ForgetDelegate(&_delegate, &_delegateKept);
}

- (void)setLeaderboardDelegate:(id)delegate {
    [self ios32SetDelegate:delegate
                  finished:@selector(leaderboardViewControllerDidFinish:)];
}

- (void)setAchievementDelegate:(id)delegate {
    [self ios32SetDelegate:delegate
                  finished:@selector(achievementViewControllerDidFinish:)];
}

// Which board, and over what span. Kept and not acted on, which is the whole
// of what this stand-in can honestly do: the message it puts up says Game
// Center is not here, and there is no board behind it to be the wrong one.
//
// Taken rather than left to fall through, because a selector this class does
// not answer is one the send fails on, and the send is the guest's *setup* --
// -[GKLeaderboardViewController setCategory:] comes before -presentModalViewController:
// in every app that uses one. Refused, the send stops there on an unknown
// selector, and what a person sees is a Game Center button that does nothing at
// all. A stand-in that refuses the setup never gets as far as saying why it
// cannot help.
- (void)setCategory:(NSString*)category {
    if (_category == category) return;
    [_category release];
    _category = [category copy];
}

- (NSString*)category { return _category; }

- (void)setTimeScope:(NSInteger)scope { _timeScope = scope; }

- (NSInteger)timeScope { return _timeScope; }

// Over the game rather than in place of it, and see-through, because the
// message itself is not here: it is put up on the host's side and this is only
// what the guest presented. The funnel rather than -init, so a guest that spells
// the nib arguments out reaches it too.
- (instancetype)initWithNibName:(NSString*)nib bundle:(NSBundle*)bundle {
    if (!(self = [super initWithNibName:nib bundle:bundle])) return nil;
    self.modalPresentationStyle = UIModalPresentationOverFullScreen;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
}

// Any way up, and never the reason to turn. A screen over the full screen
// does not turn the interface: it stands in whatever orientation the game
// under it is in. UIKit still checks it against the application's, and a
// landscape game drawn on its side in an upright launcher has an application
// that allows landscape while the scene is upright. Presenting this raised
// "Supported orientations has no common orientation with the application, and
// [Ios32GameCenterViewController shouldAutorotate] is returning YES", out
// through the guest's -presentModalViewController:. This controller draws
// nothing, so it has no orientation of its own to insist on.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}

- (BOOL)shouldAutorotate {
    return NO;
}

// The message, as an alert put up in the host's window. It is ours and not
// the guest's -- the launcher explaining itself -- and reading it inside the
// guest's scaled window meant reading it at the guest's resolution. See
// Ios32HostPresenter.
//
// Its words are the launcher's, so they are looked up in the launcher's own
// catalog (ios32/Localizable.xcstrings, under their English) and come in the
// language the launcher speaks: from the host's own bundle, which in a
// standalone app is not the main one (ios32/host_bundle.h).
- (UIAlertController*)ios32MakeAlert {
    UIAlertController* alert = [UIAlertController
        alertControllerWithTitle:hostWords(@"Game Center is not available")
                         message:hostWords(@"Game Center is tied to the app’s publisher and "
                                            "cannot be used from this emulator.")
                  preferredStyle:UIAlertControllerStyleAlert];
    // A local, because a block captures a local by value and retains what it
    // holds, and an ivar it would reach through self -- which is the retain of
    // the stand-in this object exists to avoid.
    Ios32GameCenterNotice* notice = _notice;
    [alert addAction:[UIAlertAction actionWithTitle:hostWords(@"OK")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction*) {
                                                [notice ios32Closed];
                                            }]];
    return alert;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self ios32PutUpNotice];
}

// The message, once, over whatever the guest has on screen.
- (void)ios32PutUpNotice {
    if (_shown) return;
    _shown = YES;
    UIViewController* presenter = Ios32HostPresenter();
    if (!presenter) {
        // Nothing on screen to present from. The guest is waiting on a delegate
        // callback with nothing behind it but this screen, so it is told now
        // rather than left holding a dashboard that never opened.
        NSLog(@"ios32: nothing on screen can present %s's notice",
              object_getClassName(self));
        [self ios32Finish];
        return;
    }
    _notice = [[Ios32GameCenterNotice alloc] init];
    _notice->ios32_owner = self;
    _alert = [[self ios32MakeAlert] retain];
    // Forgets its delegate if the notice is still up when the session ends;
    // see Ios32DismissAlerts.
    Ios32NoteLiveAlert(self);
    [presenter presentViewController:_alert animated:YES completion:nil];
}

// The alert's button was pressed, and UIKit has taken the alert down.
- (void)ios32NoticeClosed {
    _closed = YES;
    // Autoreleased rather than released: this is called by the notice itself,
    // and neither it nor the alert is to go underneath a call it is making.
    _notice->ios32_owner = nil;
    [_notice autorelease];
    _notice = nil;
    [_alert autorelease];
    _alert = nil;
    [self ios32Unwind];
}

// This controller comes off the guest's own modal stack, and only then is the
// guest told.
- (void)ios32Unwind {
    if (self.presentingViewController) {
        // Not animated: this controller is see-through, so there is nothing to
        // watch fade, and the alert has just done the animating.
        [self dismissViewControllerAnimated:NO
                                 completion:^{ Ios32SayFromTheMainLoop(^{ [self ios32Finish]; }); }];
    } else {
        [self ios32Finish];
    }
}

// The one place the guest is answered: the notice's button, which is the
// screen's own Done (the picker's Cancel), or the notice that could not go up
// at all, which answers in its place. The flag makes it exactly once, which
// is the part the screen exists for: this is the callback the guest's state
// machine is waiting on, and it is the whole reason a dashboard that cannot
// open still opens.
- (void)ios32Finish {
    if (_told || !_finished) return;
    _told = YES;
    // Read now, and held for the length of the call: one freed while the
    // screen was up is told nothing. See Ios32NameDelegate.
    id d = Ios32DelegateRetained(&_delegate);
    if ([d respondsToSelector:_finished]) {
        ((void (*)(id, SEL, id))objc_msgSend)(d, _finished, self);
    }
    [d release];
}

// Over without a word to the delegate: the flag is set as -ios32Finish sets
// it, so that nothing tells it later.
- (void)ios32FinishUntold {
    _told = YES;
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    // Covered rather than closed -- see the same guard on the share stand-in.
    if (self.presentedViewController) return;
    // Moved rather than closed. A guest may hang the screen's view on a window
    // that has no root controller; the launcher makes this one its root, and
    // UIKit says the view it took out is gone when it is back in the window
    // already. The notice went with the word, before anyone could read it, and
    // the guest waited for a cancel that never came.
    if (self.viewIfLoaded.window && !self.isBeingDismissed) return;
    // Coming down because the notice's button was pressed: the unwind tells
    // the delegate, once this is down (Game Center's) or before it went (the
    // picker's).
    if (_closed) return;
    // Taken down by the guest itself, and not by the screen's own button. A
    // delegate of the era heard -leaderboardViewControllerDidFinish: (or the
    // achievements' or -mediaPickerDidCancel:) only from the screen's Done or
    // Cancel, and took the screen down there; one that dismissed the screen
    // itself was told nothing, by GameKit or by MediaPlayer. Here it was told
    // as if the person had pressed Done, and a delegate that dismisses the
    // screen in that callback -- every one does -- dismissed whatever its
    // controller presented by then instead.
    //
    // The notice may still be up in the host's window, where nothing else
    // would ever close it: it is taken down, told not to report back.
    if (_alert) {
        _notice->ios32_owner = nil;
        [_notice release];
        _notice = nil;
        UIAlertController* orphan = _alert;
        _alert = nil;
        [orphan dismissViewControllerAnimated:YES completion:nil];
        [orphan release];
    }
    [self ios32FinishUntold];
}

- (void)ios32LetGoOfItsOwn {
    Ios32DropDelegate(&_delegate, &_delegateKept);
    // Normally already nil. Held for a session torn down while the notice is
    // still up, which is the one way nothing ever presses its button -- and
    // the alert's action can outlive this, because the presentation holds the
    // alert too, so the way back is cut before the thing it points at goes.
    // Only where there is one: an ivar write through nil is not a message, and
    // it faulted at 0x3f0 when a leaderboard went with the session.
    if (_notice) _notice->ios32_owner = nil;
    [_notice release];
    _notice = nil;
    [_alert release];
    _alert = nil;
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}

@end

// MPMediaPickerController, on top of the same notice.
//
// What it lists is the person's music library, which the launcher does not ask
// for -- see Ios32MediaLibrary, which answers the library itself as empty and
// denied. The real controller is still in the runtime, and nothing about it
// works for a guest here: its list is drawn by a system extension, which the
// simulator does not have ("要求されたアプリ機能拡張が見つかりませんでした"
// in an alert of its own), and it is a phone's picker under a guest that was
// written for the iPad's. The phone's allows no landscape at all, so a landscape
// game that hangs one on its window has UIKit raise "Supported orientations
// has no common orientation with the application" out of -addSubview:. The
// raise ends the guest's frame before it can note that the picker is up, so it
// hangs it again the next frame, and every frame after ends the same way.
//
// So the guest gets the Game Center stand-in's shape: a see-through
// controller, any way up, that says in an alert that there is nothing to pick
// from, and whose button is the cancel the picker would have had.
// -mediaPickerDidCancel: is what a person pressing Cancel sent, and it is the
// one answer that is true: nothing was chosen.
//
// Two ways on screen, because an app of this age used both: presented as a
// modal, or its view hung on the window by hand with a transform of the
// guest's own. The first gets its -viewDidAppear: and the second nothing at
// all, so the view says when it reaches a window.
@interface Ios32MediaPickerView : UIView {
@public
    // Unretained: the controller owns this view and cuts the pointer before
    // it goes.
    __unsafe_unretained UIViewController* ios32_picker;
}
@end

@implementation Ios32MediaPickerView
- (void)didMoveToWindow {
    [super didMoveToWindow];
    // A presentation says so in -viewDidAppear:, once its transition is done.
    if (self.window && ios32_picker && !ios32_picker.presentingViewController) {
        [ios32_picker performSelector:@selector(ios32PutUpNotice)];
    }
}
@end

@interface Ios32MediaPickerController : Ios32GameCenterViewController {
    NSUInteger _mediaTypes;
    NSString* _prompt;
    BOOL _multiple;
    BOOL _cloud;
    BOOL _protected;
}
@end

@implementation Ios32MediaPickerController

- (instancetype)initWithMediaTypes:(NSUInteger)types {
    if (!(self = [self initWithNibName:nil bundle:nil])) return nil;
    _mediaTypes = types;
    // The real picker's defaults.
    _cloud = YES;
    _protected = YES;
    return self;
}

// MPMediaTypeAny, which is what the real -init asks for.
- (instancetype)init {
    return [self initWithMediaTypes:NSUIntegerMax];
}

- (NSUInteger)mediaTypes { return _mediaTypes; }

// The picker's delegate is told one thing here: that the person cancelled.
- (void)setDelegate:(id)delegate {
    [self ios32SetDelegate:delegate finished:@selector(mediaPickerDidCancel:)];
}

- (id)delegate { return Ios32DelegateNow(&_delegate); }

- (BOOL)allowsPickingMultipleItems { return _multiple; }
- (void)setAllowsPickingMultipleItems:(BOOL)multiple { _multiple = multiple; }
- (BOOL)showsCloudItems { return _cloud; }
- (void)setShowsCloudItems:(BOOL)cloud { _cloud = cloud; }
- (BOOL)showsItemsWithProtectedAssets { return _protected; }
- (void)setShowsItemsWithProtectedAssets:(BOOL)shows { _protected = shows; }

- (NSString*)prompt { return _prompt; }

- (void)setPrompt:(NSString*)prompt {
    if (_prompt == prompt) return;
    [_prompt release];
    _prompt = [prompt copy];
}

- (void)loadView {
    Ios32MediaPickerView* view =
        [[Ios32MediaPickerView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    view->ios32_picker = self;
    // It draws nothing and has nothing to press: the alert takes the touches
    // while it is up, and a guest that leaves the view on its window after
    // the cancel leaves nothing in the way of its game.
    view.userInteractionEnabled = NO;
    self.view = view;
    [view release];
}

- (UIAlertController*)ios32MakeAlert {
    UIAlertController* alert = [UIAlertController
        alertControllerWithTitle:hostWords(@"The music library is not available")
                         message:hostWords(@"The emulator does not ask for access to the music "
                                            "library, so no song can be chosen.")
                  preferredStyle:UIAlertControllerStyleAlert];
    // The words from the launcher's catalog, and the notice as a local, for
    // the reasons the Game Center alert gives.
    Ios32GameCenterNotice* notice = _notice;
    [alert addAction:[UIAlertAction actionWithTitle:hostWords(@"OK")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction*) {
                                                [notice ios32Closed];
                                            }]];
    return alert;
}

// The guest first, and the dismissal its own. A picker's delegate takes the
// picker down itself in -mediaPickerDidCancel: -- that is what the method is
// for -- and one taken down ahead of it would have the guest's
// -dismissModalViewControllerAnimated: land on a controller with nothing
// presented, which dismisses that controller instead. Only a picker the guest
// left up is taken down here: it is see-through and over the game.
- (void)ios32Unwind {
    [self ios32Finish];
    if (self.presentingViewController && !self.isBeingDismissed) {
        [self dismissViewControllerAnimated:NO completion:nil];
    }
}

- (void)dealloc {
    UIView* view = self.viewIfLoaded;
    if ([view isKindOfClass:[Ios32MediaPickerView class]]) {
        ((Ios32MediaPickerView*)view)->ios32_picker = nil;
    }
    [_prompt release];
    [super dealloc];
}

@end

// TWTweetComposeViewController and SLComposeViewController, on top of the
// share sheet.
//
// Both are still in the runtime and neither can post. Twitter.framework is
// still a framework on iOS 26 -- its .tbd exports TWRequest and
// TWTweetComposeViewController, as shims over Social's SLRequest and
// SLComposeViewController -- so every message on the way in succeeds and the
// guest has no way to tell that the service behind them went. It went in two
// steps: Twitter's own v1 API, which is the URL the era's code holds, was shut
// off in 2013, and Apple took the system Twitter account out of Settings in
// iOS 11, since when +isAvailableForServiceType: has answered NO for every app
// on the phone. A guest that presents the composer gets its completion handler
// back milliseconds later, before anything has been on screen at all.
//
// The share sheet is what this API became: the same question -- here is some
// text, where would you like it to go -- asked in the terms the OS still
// answers. Nothing is posted anywhere by this code and nothing can be:
// UIActivityViewController hands what it is given to whatever the person
// picks, and the picking is theirs. The account-based half of the era's
// Twitter support is deliberately not substituted for the same reason. An
// ACAccountStore that answered with an account would send the guest down its
// own TWRequest path, which signs a POST to api.twitter.com and sends it, and
// this project has no business doing that on anyone's behalf; left alone, that
// store answers "no accounts", which is both true and the branch the guest
// already has a message for.
//
// The guest is told what the era's enum could say: Done where the sheet
// reported an activity completed, Cancelled otherwise. Honest in both
// directions -- the text really did go somewhere, or it really did not -- and
// it is the answer the guest's own state machine was written to unwind on.
// That machine is why an unanswered composer is a dead game rather than a lost
// feature: a guest may start an indicator before it presents the composer, take
// no touches while the indicator is up, and take the indicator down only from
// the last line of the completion handler. There is no timeout anywhere on that
// chain. Miss the callback and every touch in the game is dropped for the rest
// of the session.
@interface Ios32ShareViewController : UIViewController {
    NSString* _text;
    NSMutableArray* _extras;  // images and URLs, in the order they were added
    void (^_handler)(int);
    UIViewController* _sheet;  // the activity controller, while it is up
    BOOL _shown;
    BOOL _told;
    int _result;
}
@end

@implementation Ios32ShareViewController

// What an app of either era asks before it builds one. Both answer YES: what
// they are really asking is whether there is anywhere to send text, and there
// is -- it is just not the account they had in mind.
+ (BOOL)canSendTweet {
    return YES;
}

+ (BOOL)isAvailableForServiceType:(NSString*)service {
    return YES;
}

// Social's way in. Twitter.framework's is plain alloc/init, which needs
// nothing here.
+ (instancetype)composeViewControllerForServiceType:(NSString*)service {
    return [[[self alloc] init] autorelease];
}

- (instancetype)init {
    if (!(self = [super initWithNibName:nil bundle:nil])) return nil;
    _extras = [[NSMutableArray alloc] init];
    _result = 0;  // Cancelled, until the sheet says otherwise
    // Over the game rather than in place of it. The guest presents this
    // controller and the sheet comes up on top of it, so anything opaque here
    // is a blank screen behind the sheet for as long as it is open -- and the
    // game underneath is what the score being shared is about.
    self.modalPresentationStyle = UIModalPresentationOverFullScreen;
    return self;
}

- (void)dealloc {
    [_text release];
    [_extras release];
    [_handler release];
    // Normally already nil -- the sheet is let go the moment it closes. Held
    // here for the case where nothing ever closed it, so that a session torn
    // down mid-share does not leave a UIActivityViewController behind it.
    [_sheet release];
    [super dealloc];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
}

// Any way up, and never the reason to turn: over the full screen, like the
// Game Center stand-in, and for the same reason -- see its
// -supportedInterfaceOrientations. A landscape game in an upright launcher
// otherwise raises on the way up.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}

- (BOOL)shouldAutorotate {
    return NO;
}

// The composer's content, which both eras spell the same way and both answer
// with whether it fitted. It always fits here: the 140 characters the old
// answer was about are Twitter's rule, and the sheet does not have one.
- (BOOL)setInitialText:(NSString*)text {
    if (![text isKindOfClass:NSString.class]) return NO;
    [_text release];
    _text = [text copy];
    return YES;
}

- (BOOL)addImage:(UIImage*)image {
    if (![image isKindOfClass:UIImage.class]) return NO;
    [_extras addObject:image];
    return YES;
}

- (BOOL)removeAllImages {
    NSUInteger before = _extras.count;
    for (NSInteger i = (NSInteger)before - 1; i >= 0; --i) {
        if ([_extras[(NSUInteger)i] isKindOfClass:UIImage.class]) {
            [_extras removeObjectAtIndex:(NSUInteger)i];
        }
    }
    return before != _extras.count;
}

- (BOOL)addURL:(NSURL*)url {
    if (![url isKindOfClass:NSURL.class]) return NO;
    [_extras addObject:url];
    return YES;
}

// What this keeps is the wrapper, and what the wrapper stands for is a copy of
// the guest's literal rather than the frame it was built in -- see blockFor,
// which is the whole of why the guest gets its callback at all. `copy` here is
// the runtime's: of the stack block a send hands over (scopedBlockFor), a heap
// copy that holds the guest's copy until it is released below; of a global
// wrapper of blockFor's, the same wrapper back.
- (void)setCompletionHandler:(void (^)(int))handler {
    if (_handler == handler) return;
    [_handler release];
    _handler = [handler copy];
}

- (void (^)(int))completionHandler {
    return _handler;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_shown) return;
    _shown = YES;

    NSMutableArray* items = [NSMutableArray array];
    if (_text.length) [items addObject:_text];
    [items addObjectsFromArray:_extras];
    // An activity controller with nothing to share raises on the way up. A
    // guest that set no text still meant to share something, and the empty
    // composer is what it would have been shown.
    if (items.count == 0) [items addObject:@""];

    UIActivityViewController* sheet =
        [[UIActivityViewController alloc] initWithActivityItems:items
                                         applicationActivities:nil];
    // From the host's window and not from here, which is the whole of why the
    // sheet is legible. This controller is the guest's -- the guest presented
    // it through its own -presentModalViewController:animated:, so it lives
    // inside a window carrying the guest's scale transform, and a sheet
    // presented from it is laid out for 320 points and magnified. The sheet is
    // the launcher's own interface as far as the person using it is concerned,
    // so it is drawn where the launcher's interface is drawn. See
    // Ios32HostPresenter.
    UIViewController* presenter = Ios32HostPresenter();
    if (!presenter) {
        // Nothing on screen to present from, and the guest is waiting on a
        // callback with no timeout behind it. Cancelled is the truth: the text
        // went nowhere.
        NSLog(@"ios32: nothing on screen can present the share sheet");
        [sheet release];
        [self ios32Finish];
        return;
    }
    // The popover this is put in raises unless it is anchored to something,
    // and on iOS 26 that is not only an iPad: UIActivityViewController comes up
    // as UIModalPresentationPopover on iPhone as well, so the anchor is
    // load-bearing on both. Anchored to the middle of the presenting view, with
    // no arrow, because there is nothing to point at: the button the guest drew
    // is its own pixels inside the GL surface underneath, and nothing here
    // knows where it is. It follows the presenter -- an anchor left pointing
    // into this controller's view is a view in another window, which is the
    // one thing a popover cannot be tied to.
    UIPopoverPresentationController* pop = sheet.popoverPresentationController;
    pop.sourceView = presenter.view;
    pop.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds),
                                CGRectGetMidY(presenter.view.bounds), 0, 0);
    pop.permittedArrowDirections = 0;
    _sheet = [sheet retain];
    sheet.completionWithItemsHandler =
        ^(UIActivityType type, BOOL completed, NSArray* returned, NSError* err) {
            // SLComposeViewControllerResultDone and ...Cancelled, which is
            // what the guest's handler was compiled to switch on.
            self->_result = completed ? 1 : 0;
            // Already off screen: UIKit takes the activity controller down
            // itself and calls this afterwards.
            [self->_sheet release];
            self->_sheet = nil;
            // And now this controller, which is still sitting in the guest's
            // window where the guest put it. Dismissing it is what the guest's
            // own modal stack expects and what fires -viewDidDisappear: below,
            // so it is also how the guest gets told.
            if (self.presentingViewController) {
                [self dismissViewControllerAnimated:YES
                                         completion:^{ [self ios32Finish]; }];
            } else {
                // Never presented by anyone, so no way out will ever fire.
                [self ios32Finish];
            }
        };
    [presenter presentViewController:sheet animated:YES completion:nil];
    [sheet release];
}

// The one place the guest is answered, and the only thing that may call the
// handler. Whichever way the sheet was closed -- picked an activity, cancelled,
// swiped down, or the guest dismissing this controller from somewhere else
// entirely -- every one of those roads ends here, and the flag makes it exactly
// once. That guarantee is not a nicety: a guest can clear, as it shares, the
// flag every touch it takes is tested against, and set it back only from this
// callback, with no timeout anywhere on the chain -- so a second call is
// harmless and a missing one is a dead guest.
- (void)ios32Finish {
    if (_told) return;
    _told = YES;
    // Straight through, on whatever terms every other framework callback gets:
    // the trampoline behind the block takes the guest turn itself, and takes it
    // recursively, so this runs either way -- as a run-loop callout with the
    // turn free, or from inside the guest's own send if the guest is what
    // dismissed this controller.
    //
    // As an int, not an NSInteger. The closure was built from the guest
    // literal's own "v8@?0i4", so the width is the guest's.
    if (_handler) _handler(_result);
}

// Told on the way out rather than from the sheet, so the guest unwinds the same
// way however the screen was closed.
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    // Covered rather than closed. This controller is see-through and the guest
    // is entitled to present something else over it, which takes it off screen
    // where that presentation is full-screen -- and that is the question being
    // asked, not the answer coming back.
    if (self.presentedViewController) return;
    // Nor one moved within its window: see Ios32GameCenterViewController's.
    if (self.viewIfLoaded.window && !self.isBeingDismissed) return;
    // Taken out from under the sheet: the guest dismissed this controller while
    // the sheet was still up in the host's window, and nothing else would ever
    // close it. The completion handler above will not run for a sheet dismissed
    // this way, which is why the guest is told here rather than from it.
    if (_sheet) {
        UIViewController* orphan = _sheet;
        _sheet = nil;
        [orphan dismissViewControllerAnimated:YES completion:nil];
        [orphan release];
    }
    [self ios32Finish];
}

@end

// A replay recorder's share screen, on top of the share sheet.
//
// Kamcord's KCShareViewController has a button per service -- Facebook,
// Twitter, YouTube, mail -- and a "share replay" button under them. None of
// them uses the system's composer. A service button signs in first: Twitter
// through ACAccountStore's system account, which iOS 11 took out of Settings,
// so the store answers "no accounts" and the SDK says to sign in under
// Settings > Twitter, a page no phone has had since. The share button then
// uploads the recording to the SDK's own servers and posts a link to it
// through the account; those servers no longer answer. On a phone today every
// one of those buttons ends in an alert or a spinner.
//
// What the person pressing one wants is the replay sent somewhere, and the
// share sheet is how the OS asks where: the recording is a movie file on disk,
// which the sheet takes as it is -- to X, LINE, Messages, Photos, Files,
// whatever the phone has. So every one of those buttons opens the sheet with
// the recording and the title the person typed. Nothing is posted by this
// code and nothing is uploaded; the sheet hands the file to what the person
// picks, as in Ios32ShareViewController above.
//
// Matched by the class's own name and the actions its nib sends, which only
// that SDK's share screen has; an action the class does not have is left
// alone, so another version of the SDK keeps whatever it does.
static NSURL* ios32KamcordRecording(id video) {
    auto send = [](id to, const char* name) -> id {
        SEL s = sel_registerName(name);
        if (!to || ![to respondsToSelector:s]) return nil;
        return ((id (*)(id, SEL))objc_msgSend)(to, s);
    };
    auto onDisk = [](id u) -> NSURL* {
        if (![u isKindOfClass:NSURL.class] || ![(NSURL*)u isFileURL]) return nil;
        // Through any link the path was made under: a share extension runs in
        // a process of its own and is handed the file, not this process's view
        // of the file system.
        NSURL* real = [(NSURL*)u URLByResolvingSymlinksInPath];
        return [NSFileManager.defaultManager fileExistsAtPath:real.path] ? real : nil;
    };
    // The finished movie where there is one: converted, then merged -- the
    // clips put together, with the sound. A single clip only where neither
    // was made, which is a recording cut short.
    for (const char* name : {"convertedVideoLocalURL", "mergedVideoLocalURL"}) {
        if (NSURL* u = onDisk(send(video, name))) return u;
    }
    id clips = send(video, "videoClipLocalURLs");
    if ([clips isKindOfClass:NSArray.class]) {
        for (id u in (NSArray*)clips) {
            if (NSURL* f = onDisk(u)) return f;
        }
    }
    return nil;
}

static void ios32KamcordShareSheet(id self, SEL _cmd) {
    UIViewController* screen = (UIViewController*)self;
    if (screen.isViewLoaded) [screen.view endEditing:YES];
    UIViewController* presenter = Ios32HostPresenter();
    // A second press while the sheet is up.
    if ([presenter.presentedViewController isKindOfClass:UIActivityViewController.class]) return;

    NSMutableArray* items = [NSMutableArray array];
    SEL title_sel = sel_registerName("titleTextView");
    id title_view = [self respondsToSelector:title_sel]
                        ? ((id (*)(id, SEL))objc_msgSend)(self, title_sel)
                        : nil;
    NSString* title = [title_view isKindOfClass:UITextView.class]
                          ? [(UITextView*)title_view text]
                          : nil;
    if (title.length) [items addObject:title];
    SEL video_sel = sel_registerName("video");
    id video = [self respondsToSelector:video_sel]
                   ? ((id (*)(id, SEL))objc_msgSend)(self, video_sel)
                   : nil;
    NSURL* file = ios32KamcordRecording(video);
    if (!file || !presenter) {
        NSLog(@"ios32: %s on a replay's share screen: %s; no share sheet", sel_getName(_cmd),
              !file ? "no recording on disk" : "nothing on screen to present from");
        return;
    }
    [items addObject:file];
    // What went in, by what was read: a title field that was not found, or
    // was empty, says so rather than reading as a title sent.
    NSLog(@"ios32: %s on a replay's share screen opens the share sheet with %@ and %@",
          sel_getName(_cmd), file.lastPathComponent,
          title.length ? [NSString stringWithFormat:@"a title of %lu characters",
                                                    (unsigned long)title.length]
          : !title_view ? @"no title (no title field)"
          : ![title_view isKindOfClass:UITextView.class]
              ? [NSString stringWithFormat:@"no title (the title field is a %s)",
                                           object_getClassName(title_view)]
              : @"no title (the field is empty)");

    UIActivityViewController* sheet =
        [[UIActivityViewController alloc] initWithActivityItems:items
                                         applicationActivities:nil];
    // Anchored as Ios32ShareViewController anchors its sheet, and for the same
    // reasons: a popover on iOS 26 even on a phone, and nothing here knows
    // where the button is in the window the guest drew it in.
    UIPopoverPresentationController* pop = sheet.popoverPresentationController;
    pop.sourceView = presenter.view;
    pop.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds),
                                CGRectGetMidY(presenter.view.bounds), 0, 0);
    pop.permittedArrowDirections = 0;
    [presenter presentViewController:sheet animated:YES completion:nil];
    [sheet release];
}

// From materialiseClass, with the guest's own name for the class, once its
// methods are on it -- each launch, since a class kept from an earlier one has
// them put back.
static void ios32RewireReplayShareScreen(Class cls, const std::string& name) {
    if (name != "KCShareViewController") return;
    int took = 0;
    for (const char* action : {"mediaButton1Pressed", "mediaButton2Pressed", "mediaButton3Pressed",
                               "mediaButton4Pressed", "shareButtonPressed"}) {
        SEL s = sel_registerName(action);
        if (!class_getInstanceMethod(cls, s)) continue;
        class_replaceMethod(cls, s, (IMP)ios32KamcordShareSheet, "v@:");
        ++took;
    }
    if (took) {
        NSLog(@"ios32: %s: %d share buttons open the share sheet with the replay",
              class_getName(cls), took);
    }
}

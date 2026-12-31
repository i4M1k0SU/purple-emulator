// Part of core/src/bridge/objc_bridge.mm: stand-in classes: MPMoviePlayerController and its view controller, on AVPlayer.
namespace ios32 {
// Defined much further down, next to the state they read. Declared here
// because what needs them is a plain Objective-C class, which cannot be
// written inside the namespace.
uint64_t bridgeGeneration();
ObjCBridge* bridgeOfGeneration(uint64_t generation);
}  // namespace ios32

// MPMoviePlayerController, rebuilt on AVPlayer, because the real one no longer
// shows a picture.
//
// The class still resolves and every call still succeeds. What comes back from
// -view is a _MPMoviePlayerProxyView, which is what is left of the thing after
// the implementation behind it was taken out: it takes a frame, it takes a
// background colour, it draws nothing, and -play plays nothing. An opening film
// is a black rectangle for exactly as long as the film lasts, and the log of
// the run reads as a complete success --
//
//   [NSURL fileURLWithPath:] / [MPMoviePlayerController initWithContentURL:]
//   [NSNotificationCenter addObserver:selector:name:object:]
//   [MPMoviePlayerController view] / [_MPMoviePlayerProxyView setFrame:]
//   [MPMoviePlayerController view] / [UIWindow addSubview:]
//   [MPMoviePlayerController play]
//
// -- with no error anywhere in it. Nothing this side can ask would have told
// the difference; the picture is the only evidence.
//
// So the class is substituted at the bind site, the same way UIWebView is
// below, and this is what the guest gets instead. Fifteen of the staged apps
// reach for it, four of them among the ones reported black.
//
// The surface here is counted out of those binaries rather than guessed at:
// view, stop, setBackgroundColor:, play, pause, duration, backgroundColor,
// initWithContentURL:, setControlStyle:, prepareToPlay, setScalingMode:,
// setMovieControlMode:, setShouldAutoplay:, setInitialPlaybackTime:,
// playbackState, setUseApplicationAudioSession:, setRepeatMode:, scalingMode,
// currentPlaybackTime, shouldAutoplay, setContentURL:, loadState, controlStyle,
// useApplicationAudioSession, setMovieSourceType:, movieControlMode,
// isPreparedToPlay, isFullscreen, setCurrentPlaybackTime:, setControlMode:,
// repeatMode and contentURL, plus the four notifications and the one userInfo
// key any of them names.
//
// What is deliberately not rebuilt: the transport controls. Every control
// style draws nothing, because the controls were MediaPlayer's own interface
// and there is no honest way to put them back -- an app that asked for them
// gets a picture with no buttons over it rather than a lie about which
// buttons. All but the way out: a tap on a film whose controls had Done
// brings up a Done, which ends the film as the user leaving it did. See
// -ios32Tapped:. And the 2.0 spelling, where -play put the film full-screen in a
// window of MediaPlayer's own, is rebuilt for the guests built for it: see
// -ios32PutUpOwnWindow.
@interface NSObject (Ios32MovieAutoplay)
- (void)ios32SurfaceReachedWindow;
- (void)ios32SurfaceLeftItsWindow;
@end

@class Ios32MoviePlayerViewController;
@class Ios32MovieHolderView;

@interface Ios32MovieSurface : UIView {
@public
    // Unretained: the player owns this view, and clears this when it goes.
    __unsafe_unretained id ios32_player;
}
@property(nonatomic, readonly) AVPlayerLayer* ios32Layer;
@end

@implementation Ios32MovieSurface
+ (Class)layerClass { return [AVPlayerLayer class]; }
- (AVPlayerLayer*)ios32Layer { return (AVPlayerLayer*)self.layer; }
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) [ios32_player ios32SurfaceReachedWindow];
    else [ios32_player ios32SurfaceLeftItsWindow];
}
@end

@interface Ios32MoviePlayer : NSObject {
    AVPlayer* _player;
    // What the film is drawn in: the guest's word for the view as well, but for
    // a film controller's player. See -view.
    Ios32MovieSurface* _view;
    // A film controller's player has the controller's view for its own. The
    // controller, unretained -- it owns this player, and says when it goes --
    // and the view, once either was asked for it.
    __unsafe_unretained Ios32MoviePlayerViewController* _controller;
    Ios32MovieHolderView* _holder;
    NSURL* _url;
    UIColor* _backgroundColor;
    NSInteger _scalingMode;
    NSInteger _controlStyle;
    NSInteger _controlMode;
    NSInteger _repeatMode;
    NSInteger _sourceType;
    NSInteger _playbackState;
    NSInteger _loadState;
    // What the film was found to hold, 0 before; and that its source was found
    // and not named by the guest.
    NSInteger _mediaTypes;
    BOOL _sourceFound;
    BOOL _shouldAutoplay;
    BOOL _useApplicationAudioSession;
    BOOL _observingItem;
    BOOL _allowsAirPlay;
    // The film has played out or been stopped, and nothing has started it
    // again since. See the presentation hook.
    BOOL _ended;
    // And its playhead is still where that left it: played again, it begins at
    // its beginning, where an AVPlayer at its end plays nothing.
    BOOL _rewinds;
    // Whether the app stopped it, so that it is opened again as it is next played.
    BOOL _closed;
    // What was last said of -readyForDisplay.
    BOOL _saidReady;
    // Whether anything has started this film, which is what autoplay asks.
    BOOL _everPlayed;
    double _initialPlaybackTime;
    UIView* _backgroundView;
    // The window the film plays in for a guest built for iPhone OS 3.1 or
    // earlier, while it is up. See -ios32PutUpOwnWindow.
    UIWindow* _ownWindow;
    // What -setOrientation:animated: last named; see there.
    NSInteger _orientation;
    // The tap that brings up Done, the Done while it is up, and which showing
    // of it this is, for the timer that takes it down. See -ios32Tapped:.
    UITapGestureRecognizer* _tap;
    UIButton* _done;
    uint32_t _doneShowing;
    // Fullscreen, for a guest built for 3.2 or later: that its last word
    // was yes, said with the view in a window, that the film is up in _ownWindow for it, and that this side
    // is the one moving the view. Then where the guest had the view, to put
    // it back: its superview, held weakly and by its address, its place
    // among that view's subviews and its shape there. See
    // -setFullscreen:animated:.
    BOOL _fullscreenAsked;
    BOOL _fullscreen;
    BOOL _movingFilm;
    NSHashTable* _putIn;
    NSUInteger _putAt;
    CGPoint _putCenter;
    CGRect _putBounds;
    CGAffineTransform _putTransform;
    UIViewAutoresizing _putMask;
}
- (UIView*)ios32Surface;
- (void)ios32IsOfController:(Ios32MoviePlayerViewController*)controller;
- (void)ios32PutUpOwnWindow;
- (void)ios32TakeDownOwnWindow;
- (void)ios32GoFullscreenIfDue;
- (BOOL)ios32LeaveFullscreen;
- (void)ios32SayFullscreen:(const char*)symbol;
- (void)ios32AutoplayIfDue;
- (void)ios32OfferDone;
- (void)ios32HideDone;
@end

// The names the guest observes under. Read out of MediaPlayer rather than
// written down here, because what has to match is the string the guest's own
// import gave it, and a constant this side spelled by hand would only look
// like it matched. The framework is opened for the read: the substitution
// means the guest may never instantiate anything of MediaPlayer's, so nothing
// else is guaranteed to have brought it in. All but iPhone OS 3.1's preload
// notification, which no MediaPlayer of today exports to read; see where it
// is posted.
static NSString* Ios32MovieNotification(const char* symbol) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer",
               RTLD_LAZY);
    });
    NSString* const* slot = (NSString* const*)dlsym(RTLD_DEFAULT, symbol);
    // The fallback is the name itself, which is what every one of these
    // constants is equal to. Reached only if MediaPlayer will not open at all,
    // in which case the guest's own import of the same symbol failed too and
    // it is observing under whatever the bridge gave it.
    return slot && *slot ? *slot : @(symbol);
}

// The view a film is laid out upright in; see its implementation below.
@interface Ios32MovieHolderView : UIView {
@public
    // Unretained: the controller's player owns this view, and clears this when
    // the controller goes (see its -dealloc): a window of the guest's may hold
    // the view for longer.
    __unsafe_unretained Ios32MoviePlayerViewController* ios32_controller;
    // The turn the last layout found, in degrees and never 0, for the log
    // alone; 0 before the first. See -layoutSubviews.
    int ios32_found;
    // The film lies as the view does and is not turned upright on the display: the
    // guest has had the view from the player alone, so no controller has it for
    // UIKit to turn. See -layoutSubviews.
    BOOL ios32_asPlaced;
}
@end

// A film named by a bare path. The era's player took
// `[NSURL URLWithString:@"/path/to/film.m4v"]` -- a URL with no scheme, which
// is how a C string of the bundle's path came across -- and played the file;
// AVPlayer opens nothing from it and never says so, so the film's window
// stayed black over the guest for as long as anyone watched. Read as the file
// it names.
static NSURL* Ios32MovieURL(NSURL* url) {
    if (url && !url.scheme.length && [url.path hasPrefix:@"/"])
        return [NSURL fileURLWithPath:url.path];
    return url;
}

// The turn a guest gives the film's own window, kept and laid over the
// launcher's fit.
//
// The window a film of iPhone OS 3.1 or earlier plays in (see
// -ios32PutUpOwnWindow) was MediaPlayer's on a device: a window of the
// upright screen like the app's own, the key one while the film ran, and an
// app that wanted the film or what it laid over the film another way up
// turned that window. A guest can send it a half turn right after -play and
// add its skip button to it, placed and turned for a window that has that
// half turn. Here the window carries the launcher's fit -- a scale, and a
// quarter turn for a guest that turns its own world -- in the same transform,
// so the guest's -setTransform: replaced the fit, the film's window was the
// guest's 320x480 unscaled and a quarter out until the launcher's next settle
// wrote the fit back over it, and from then on the half turn was gone and the
// button upside down in the opposite corner.
//
// So what the guest sets on such a window is its turn in the window's own
// terms, as it was on the device, and what the window is given is that turn
// and then the fit, as it is for every window of the guest's: see
// window_places.mm. The film itself is upright on the display either way: its
// holder turns it back by whatever the window's turn comes to.
// IOS32_FILM_WINDOW_TURN=0 sets what the guest sent, as before.
static std::atomic<int> g_ios32_film_windows{0};
// A film's window, from the moment it is made.
static void Ios32MarkFilmWindow(UIWindow* window) {
    [window.layer setValue:@YES forKey:@"ios32FilmWindow"];
    g_ios32_film_windows.fetch_add(1, std::memory_order_relaxed);
}

// And from the moment it has come down. A guest that notes the key window with
// a film up notes this one, and shows it again once the film is over. A
// device's had nothing in it by then, was clear, and went with the player
// (tools/devprobe's fw_film_windows): the guest's picture was seen, and played.
// Here the handle keeps the window, and it came back black over a game that ran.
static std::atomic<bool> g_ios32_film_window_went{false};
static void Ios32FilmWindowWentDown(UIWindow* window) {
    g_ios32_film_windows.fetch_sub(1, std::memory_order_relaxed);
    [window.layer setValue:@YES forKey:@"ios32FilmWindowDown"];
    g_ios32_film_window_went.store(true, std::memory_order_relaxed);
}

// Whether `window` is one of those. A UIWindow, or one of a class below it.
static bool Ios32IsAFilmsWindowThatWent(UIWindow* window) {
    return [window.layer valueForKey:@"ios32FilmWindowDown"] != nil;
}

@implementation Ios32MoviePlayer

- (id)initWithContentURL:(NSURL*)url {
    if (!(self = [super init])) return nil;
    _url = [Ios32MovieURL(url) retain];
    _scalingMode = 1;   // MPMovieScalingModeAspectFit, which was the default
    _controlStyle = 1;  // MPMovieControlStyleEmbedded
    _shouldAutoplay = YES;
    _useApplicationAudioSession = YES;
    _initialPlaybackTime = -1;  // the film's own beginning
    _backgroundColor = [[UIColor blackColor] retain];
    [self ios32Rebuild];
    return self;
}

- (id)init { return [self initWithContentURL:nil]; }

// Builds the player around whatever URL is current. Separate because
// -setContentURL: replaces the film under a player the guest already holds,
// and four of these apps do that rather than making a second one.
- (void)ios32Rebuild {
    [self ios32StopObservingItem];
    [_player release];
    _player = _url ? [[AVPlayer alloc] initWithURL:_url] : nil;
    // A film is seen and not heard in a crawl; see audio_mute.h.
    if (ios32::guestAudioMuted()) _player.muted = YES;
    _loadState = 0;
    _playbackState = 0;
    _mediaTypes = 0;
    if (_sourceFound) _sourceType = 0;
    _sourceFound = NO;
    _ended = NO;
    _rewinds = NO;
    _closed = NO;
    _everPlayed = NO;
    if (_player.currentItem) {
        [_player.currentItem addObserver:self
                              forKeyPath:@"status"
                                 options:0
                                 context:NULL];
        _observingItem = YES;
        [NSNotificationCenter.defaultCenter
            addObserver:self
               selector:@selector(ios32ItemFinished:)
                   name:AVPlayerItemDidPlayToEndTimeNotification
                 object:_player.currentItem];
    }
    if (_view) _view.ios32Layer.player = _player;
    [self ios32ApplyScaling];
}

- (void)ios32StopObservingItem {
    if (_observingItem && _player.currentItem) {
        [_player.currentItem removeObserver:self forKeyPath:@"status"];
        [NSNotificationCenter.defaultCenter
            removeObserver:self
                      name:AVPlayerItemDidPlayToEndTimeNotification
                    object:_player.currentItem];
    }
    _observingItem = NO;
}

- (void)ios32LetGoOfItsOwn {
    if (_view) {
        _view->ios32_player = nil;
        [_view.ios32Layer removeObserver:self forKeyPath:@"readyForDisplay"];
    }
    [_tap removeTarget:self action:NULL];
    [_done removeTarget:self action:NULL forControlEvents:UIControlEventAllEvents];
    [_done removeFromSuperview];
    [_done release];
    _done = nil;
    [_tap release];
    _tap = nil;
    [self ios32TakeDownOwnWindow];
    [_putIn release];
    _putIn = nil;
    [self ios32StopObservingItem];
    [_player pause];
    [_player release];
    _player = nil;
    [_view release];
    _view = nil;
    [_holder release];
    _holder = nil;
    [_backgroundView release];
    _backgroundView = nil;
    [_url release];
    _url = nil;
    [_backgroundColor release];
    _backgroundColor = nil;
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}

// The last one takes a window down, which UIKit wants on the main thread, and a
// game whose loop is a thread of its own lets go of its film there.
- (oneway void)release {
    if ([NSThread isMainThread]) {
        [super release];
        return;
    }
    __block Ios32MoviePlayer* const me = self;  // not held by the block
    dispatch_async(dispatch_get_main_queue(), ^{ [me release]; });
}

// `act` on the film so many seconds from now, if anything still holds it then.
// Held for the wait itself, a film the app had let go of stood over the app for
// the rest of the seconds.
static void Ios32FilmAfter(Ios32MoviePlayer* film, int64_t seconds, void (^act)(Ios32MoviePlayer*)) {
    id* const slot = static_cast<id*>(calloc(1, sizeof(id)));
    objc_storeWeakOrNil(slot, film);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        Ios32MoviePlayer* const still = (Ios32MoviePlayer*)objc_loadWeakRetained(slot);
        objc_storeWeakOrNil(slot, nil);
        free(slot);
        if (still) act(still);
        [still release];
    });
}

// The guest's word for the view. A film controller's player and the controller
// have one view between them (tools/devprobe, fw_movie_controller): a guest puts
// the controller's into its window and, when the film is over, takes the player's
// out. The film here lies in a view of its own inside the one the controller has,
// which turns it upright (Ios32MovieHolderView), and that inner view was what the
// player answered: it went, and the controller's stayed, black, over a game that
// drew on under it for good. A player by itself has the film's view.
- (UIView*)view {
    if (_holder || !_controller) return _holder ?: [self ios32Surface];
    _holder = [[Ios32MovieHolderView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    _holder->ios32_controller = _controller;
    _holder->ios32_asPlaced = YES;  // until the controller has it for its view
    _holder.backgroundColor = UIColor.blackColor;
    UIView* film = [self ios32Surface];
    film.frame = _holder.bounds;
    film.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_holder addSubview:film];
    return _holder;
}

// The controller this player is of, and nil as that goes. The view stays the
// player's: a guest may keep the player and let go of the controller.
- (void)ios32IsOfController:(Ios32MoviePlayerViewController*)controller {
    _controller = controller;
    if (_holder) _holder->ios32_controller = controller;
}

- (UIView*)ios32Surface {
    if (!_view) {
        _view = [[Ios32MovieSurface alloc] initWithFrame:CGRectZero];
        _view->ios32_player = self;
        _view.backgroundColor = _backgroundColor;
        _view.ios32Layer.player = _player;
        [_view.ios32Layer addObserver:self forKeyPath:@"readyForDisplay" options:0 context:NULL];
        [self ios32ApplyScaling];
        // The tap a film with full-screen controls answered; see
        // -ios32Tapped:. It takes no touch away from the guest's own views.
        _tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                       action:@selector(ios32Tapped:)];
        _tap.cancelsTouchesInView = NO;
        _tap.delaysTouchesEnded = NO;
        [_view addGestureRecognizer:_tap];
        [self ios32OfferDone];
    }
    return _view;
}

// Done, for a film a person could leave.
//
// On a device a tap on a playing film with full-screen controls brought the
// controls up for a few seconds, Done among them, and Done ended the film:
// MPMoviePlayerPlaybackDidFinishNotification with the reason "user exited".
// It was the only way past an opening film the app gave no skip of its own,
// and the films can be long -- more than a minute -- and with nothing drawn
// over them here neither a person nor the walker had anything to press until
// they ran out. So the tap is answered
// with that one control and no other, top left where it was, for five
// seconds; the rest of the controls stay undrawn, for the reason at the top
// of this file.
//
// Only for a film that had Done on a device -- which styles is
// ios32::filmTapShowsDone -- and only while it is playing or paused. The
// recognizer is enabled for exactly that long, so a film without controls
// offers nothing to tap.
- (BOOL)ios32HasDone {
    return ios32::filmTapShowsDone(_controlStyle, _controlMode, _ownWindow != nil) &&
           !_ended && _playbackState != 0;
}

- (void)ios32OfferDone {
    const BOOL offered = [self ios32HasDone];
    _tap.enabled = offered;
    if (!offered) [self ios32HideDone];
}

- (void)ios32HideDone {
    ++_doneShowing;
    _done.hidden = YES;
}

- (void)ios32Tapped:(UITapGestureRecognizer*)tap {
    if (!_view || ![self ios32HasDone]) return;
    // A second tap puts the controls away again, as it did.
    if (_done && !_done.hidden) {
        [self ios32HideDone];
        return;
    }
    if (!_done) {
        _done = [[UIButton buttonWithType:UIButtonTypeSystem] retain];
        NSString* title = [[NSBundle bundleForClass:[UIApplication class]]
            localizedStringForKey:@"Done" value:@"Done" table:nil];
        [_done setTitle:title forState:UIControlStateNormal];
        [_done setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        _done.titleLabel.font = [UIFont boldSystemFontOfSize:15];
        _done.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
        _done.layer.cornerRadius = 6;
        _done.contentEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 12);
        _done.autoresizingMask =
            UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
        _done.accessibilityIdentifier = @"ios32.film.done";
        [_done addTarget:self
                  action:@selector(ios32DonePressed:)
        forControlEvents:UIControlEventTouchUpInside];
    }
    [_done sizeToFit];
    CGRect frame = _done.frame;
    frame.origin = CGPointMake(8, 8);
    _done.frame = frame;
    if (_done.superview != _view) [_view addSubview:_done];
    [_view bringSubviewToFront:_done];
    _done.hidden = NO;
    const uint32_t showing = ++_doneShowing;
    Ios32FilmAfter(self, 5, ^(Ios32MoviePlayer* film) {
        if (film->_doneShowing == showing) [film ios32HideDone];
    });
}

- (void)ios32DonePressed:(id)sender {
    if (![self ios32HasDone]) return;
    // A guest's finish handler may let go of the player, and with it the
    // button this is the action of.
    [[self retain] autorelease];
    NSLog(@"ios32: Done was pressed over a film; it ends as one the user left");
    [_player pause];
    [self ios32FinishWithReason:2];  // MPMovieFinishReasonUserExited
}

- (void)ios32ApplyScaling {
    if (!_view) return;
    // MPMovieScalingModeNone is no scaling at all, which an AVPlayerLayer
    // cannot do; aspect-fit is the nearest thing that shows the whole frame.
    NSString* gravity = AVLayerVideoGravityResizeAspect;
    if (_scalingMode == 2) gravity = AVLayerVideoGravityResizeAspectFill;
    else if (_scalingMode == 3) gravity = AVLayerVideoGravityResize;
    _view.ios32Layer.videoGravity = gravity;
}

- (void)ios32Say:(const char*)symbol {
    [NSNotificationCenter.defaultCenter postNotificationName:Ios32MovieNotification(symbol)
                                                      object:self];
}

- (void)ios32SayReadiness {
    const BOOL ready = self.readyForDisplay;
    if (_saidReady == ready) return;
    _saidReady = ready;
    [self ios32Say:"MPMoviePlayerReadyForDisplayDidChangeNotification"];
}

// A film the app stops is not open any more, and an app is told so: it is read
// again as it is next played or prepared, with everything said over that was said
// the first time. The AVPlayer keeps what it has read.
- (void)ios32CloseTheFilm {
    if (!_loadState) return;
    [self retain];
    _closed = YES;
    _loadState = 0;
    [self ios32Say:"MPMoviePlayerLoadStateDidChangeNotification"];
    [self ios32SayReadiness];
    [self release];
}

- (void)ios32OpenAgain {
    if (!_closed) return;
    _closed = NO;
    AVPlayerItem* const item = _player.currentItem;
    Ios32SayFromTheMainLoop(^{
        if (_player.currentItem == item && !_loadState && !_closed &&
            item.status == AVPlayerItemStatusReadyToPlay)
            [self ios32SayWhatIsKnownOf:item];
    });
}

- (void)ios32SetPlaybackState:(NSInteger)state {
    if (_playbackState == state) return;
    _playbackState = state;
    [self ios32OfferDone];
    [self ios32Say:"MPMoviePlayerPlaybackStateDidChangeNotification"];
}

// The reasons a film can end, as MediaPlayer gives them: it reached its end or the
// guest stopped it, 0; it could not be played, 1, with the error beside it; the
// user pressed Done, 2.
//
// The finish is said first and the state change after it, with the state
// already stopped for anyone who asks in between. A guest's finish handler is
// where it takes its observers down, and a state handler of the era treats a
// stop it hears about first as an interruption: one answers a stop by playing
// its film again, and where that film is a path with no file behind it, it
// fails, stops, and is played again -- for ever, on a black screen.
- (void)ios32FinishWithReason:(NSInteger)reason {
    _ended = YES;
    _rewinds = YES;
    // A film that was fullscreen leaves it as it ends: its window comes down
    // and its view is back where the guest put it before the guest hears of
    // the finish, which is where a finish handler takes that view out, and
    // puts its own into what it takes for the key window. That it left
    // fullscreen is said after the finish; see -setFullscreen:animated:. A
    // handler may let go of the player; it is kept until the last word.
    if (_fullscreen) [self retain];
    const BOOL was_fullscreen = [self ios32LeaveFullscreen];
    // The era's own window went when its film did, before anyone was told.
    [self ios32TakeDownOwnWindow];
    const BOOL changed = _playbackState != 0;
    _playbackState = 0;
    [self ios32OfferDone];
    NSString* key =
        Ios32MovieNotification("MPMoviePlayerPlaybackDidFinishReasonUserInfoKey");
    NSMutableDictionary* why = [NSMutableDictionary dictionaryWithObject:@(reason) forKey:key];
    if (reason == 1)
        why[@"error"] = _player.currentItem.error
                            ?: [NSError errorWithDomain:NSURLErrorDomain
                                                   code:NSURLErrorCannotOpenFile
                                               userInfo:nil];
    [NSNotificationCenter.defaultCenter
        postNotificationName:Ios32MovieNotification(
                                 "MPMoviePlayerPlaybackDidFinishNotification")
                      object:self
                    userInfo:why];
    if (changed)
        [NSNotificationCenter.defaultCenter
            postNotificationName:Ios32MovieNotification(
                                     "MPMoviePlayerPlaybackStateDidChangeNotification")
                          object:self];
    if (was_fullscreen) {
        [self ios32SayFullscreen:"MPMoviePlayerWillExitFullscreenNotification"];
        [self ios32SayFullscreen:"MPMoviePlayerDidExitFullscreenNotification"];
        [self release];
    }
}

- (void)ios32ItemFinished:(NSNotification*)note {
    // MPMovieRepeatModeOne. The film starts again and no one is told it ended,
    // which is what a guest looping a background film expects.
    if (_repeatMode == 1) {
        [_player seekToTime:kCMTimeZero];
        [_player play];
        return;
    }
    AVPlayerItem* const item = _player.currentItem;
    Ios32SayFromTheMainLoop(^{
        // Not one the app has stopped, or given another film, meanwhile.
        if (_player.currentItem == item && !_ended) [self ios32FinishWithReason:0];  // MPMovieFinishReasonPlaybackEnded
    });
}

- (void)observeValueForKeyPath:(NSString*)path
                      ofObject:(id)object
                        change:(NSDictionary*)change
                       context:(void*)context {
    // The player is held by what is given to the loop: a handler of the app's
    // may let go of it.
    if ([path isEqualToString:@"readyForDisplay"]) {
        Ios32SayFromTheMainLoop(^{ [self ios32SayReadiness]; });
        return;
    }
    if (![path isEqualToString:@"status"]) return;
    AVPlayerItem* const item = (AVPlayerItem*)object;
    const AVPlayerItemStatus status = item.status;
    if (status != AVPlayerItemStatusReadyToPlay && status != AVPlayerItemStatusFailed) return;
    Ios32SayFromTheMainLoop(^{
        if (_player.currentItem != item) return;
        if (status == AVPlayerItemStatusReadyToPlay) {
            [self ios32SayWhatIsKnownOf:item];
        } else {
            _loadState = 0;
            [self ios32FinishWithReason:1];  // MPMovieFinishReasonPlaybackError
        }
    });
}

// The film is open. A device told that in a notification for each thing it had
// come to know, in this order (tools/devprobe's fw_movie): where the film comes
// from, what it holds, how long it is, that it is the one now playing; that it
// begins, where it does by itself; that it can be played, how large it is, that it
// is prepared, and that it is read in. An app waits for whichever it likes, and
// one that asks -movieMediaTypes for sound alone waits for the second.
- (void)ios32SayWhatIsKnownOf:(AVPlayerItem*)item {
    // A handler may let go of the player, or give it another film.
    [self retain];
    const auto say = ^(const char* symbol) {
        if (_player.currentItem == item) [self ios32Say:symbol];
    };
    if (!_sourceType) {
        _sourceType = [_url.pathExtension.lowercaseString hasPrefix:@"m3u"] ? 2 : 1;  // a stream, a file
        _sourceFound = YES;
    }
    say("MPMovieSourceTypeAvailableNotification");
    // Video and audio, which iOS 9 says of a film without sound too.
    _mediaTypes = 1 | 2;
    say("MPMovieMediaTypesAvailableNotification");
    say("MPMovieDurationAvailableNotification");
    say("MPMoviePlayerNowPlayingMovieDidChangeNotification");
    if (_player.currentItem == item) {
        // Playable and PlaythroughOK together, which is what a local file was
        // always reported as once it opened.
        _loadState = 1 | 2;
        [self ios32AutoplayIfDue];
    }
    say("MPMoviePlayerLoadStateDidChangeNotification");
    say("MPMovieNaturalSizeAvailableNotification");
    // MPMediaPlayback's own, which says -isPreparedToPlay has just become YES. A
    // guest may set its view's alpha to 0, send -prepareToPlay, and only then
    // start listening for this one, with a handler that puts its film on the
    // screen, plays it and gives the view its alpha back. Never posted, such a
    // guest stays transparent over a black window for good.
    say("MPMediaPlaybackIsPreparedToPlayDidChangeNotification");
    // And the one an app written for iPhone OS 3.1 waits for. Spelled here rather
    // than read out of MediaPlayer: no MediaPlayer of today exports it, so the
    // read always fell back to the name, which is its value. The bind of a
    // guest's import of it answers the same string.
    if (_player.currentItem == item)
        [NSNotificationCenter.defaultCenter
            postNotificationName:@"MPMoviePlayerContentPreloadDidFinishNotification"
                          object:self];
    if (_player.currentItem == item) [self ios32SayReadiness];
    [self release];
}

- (void)play {
    if (!_player) return;
    if (_initialPlaybackTime > 0) {
        [_player seekToTime:CMTimeMakeWithSeconds(_initialPlaybackTime,
                                                  NSEC_PER_SEC)];
        _initialPlaybackTime = 0;
    } else if (_rewinds) {
        [_player seekToTime:kCMTimeZero];
    }
    _rewinds = NO;
    [self ios32OpenAgain];
    [_player play];
    _ended = NO;
    _everPlayed = YES;
    [self ios32PutUpOwnWindow];
    // And one asked to be fullscreen while it was over.
    [self ios32GoFullscreenIfDue];
    [self ios32SetPlaybackState:1];  // MPMoviePlaybackStatePlaying
}

- (BOOL)ios32Ended { return _ended; }
- (BOOL)ios32EverPlayed { return _everPlayed; }

- (void)pause {
    [_player pause];
    [self ios32SetPlaybackState:2];  // MPMoviePlaybackStatePaused
}

// The SDK the guest was built against, as major * 100 + minor -- 302 for
// "iphoneos3.2" -- or 0 when its Info.plist names none, which is older still.
static int Ios32GuestSdk() {
    const long tenths = std::lround(ios32::guestLinkedSdkTold() * 10);
    return static_cast<int>(tenths / 10 * 100 + tenths % 10);
}

- (void)stop {
    if (_playbackState == 0) {
        if (_ended) [self ios32CloseTheFilm];
        return;
    }
    [_player pause];
    // A film that has already ended is only stopped. Its finish was said once,
    // and a guest's finish handler is exactly where -stop is sent: a
    // -moviePlayBackDidFinish: that sends -pause, which left the state paused,
    // then -stop, which posted the finish again into the same handler -- until
    // every call slice was taken.
    [self retain];
    if (_ended) {
        [self ios32SetPlaybackState:0];
        [self ios32CloseTheFilm];
        [self release];
        return;
    }
    // And a film the app stops itself is only stopped on iPhone OS 3.2, the
    // one system whose player said a film had finished when it reached its
    // end, failed, or the user left it -- never for a -stop of the app's own.
    // The 3.1 player, full-screen and gone once stopped, had answered -stop
    // with a finish, and so did 4.0's again. An app built for 3.2 finished by
    // hand: one's skip sends -stop and then its own finish handler, so a finish
    // posted here as well ran that handler twice, and the second run faulted.
    // An app built for 4.x waits for the finish, and finishes by hand on 3.2
    // alone: one built with SDK 4.2 compares -systemVersion with "3.2" after
    // its -stop, and without a finish its intro, tapped, stood stopped and
    // black for good. Each is answered as the system it was built for answered
    // it.
    const int sdk = Ios32GuestSdk();
    if (sdk >= 302 && sdk < 400) {
        [_player seekToTime:kCMTimeZero];  // -stop leaves the film at its start
        // No finish is said, and nothing else would take a fullscreen film's
        // window down: it is left here, as at a finish.
        if (_fullscreen)
            [self ios32SayFullscreen:"MPMoviePlayerWillExitFullscreenNotification"];
        const BOOL was_fullscreen = [self ios32LeaveFullscreen];
        [self ios32SetPlaybackState:0];
        if (was_fullscreen)
            [self ios32SayFullscreen:"MPMoviePlayerDidExitFullscreenNotification"];
        [self ios32CloseTheFilm];
        [self release];
        return;
    }
    // Not "user exited", which is Done's alone.
    [self ios32FinishWithReason:0];  // MPMovieFinishReasonPlaybackEnded
    [self ios32CloseTheFilm];
    [self release];
}

// The film in a window of its own, for a guest built for iPhone OS 3.1 or
// earlier. That player had no -view: -play put the film full-screen in a
// window of MediaPlayer's, over the app's, and took the window away again
// when the film was over. An app laid its controls over the film by adding
// them to that window, found as the key window or as the second of
// -[UIApplication windows] -- and found nothing here, so a guest that read the
// second raised "index 1 beyond bounds [0 .. 0]" the moment its intro started.
// So the window is made, over the app's topmost one and the size of the app's
// world, and listed and key while it is up; see ObjCBridge::putUpSystemWindow.
//
// And made where the app has no window of its own at all, which is the same
// player seen earlier: a publisher's opening film is played from the first
// lines of the launch callback, before the app has made anything, and its
// skip overlay is added to `[[app windows] objectAtIndex:0]` on the next line.
// On the device that was the film's window, the only one there was. Here the
// list was empty and the launch raised "index 0 beyond bounds for empty
// array". With nothing of the app's to be over, the window is the size of the
// screen the guest is told it has and one level above where its own will go,
// so that a window the app makes while the film runs comes up under it, as it
// did.
//
// Not for a guest that has already put the film's view somewhere, and not for
// one built for 3.2 or later, whose player showed nothing until its view was
// placed.
static CGRect Ios32GuestScreenRect() {
    unsigned w = 0, h = 0;
    const char* spec = ios32::screenOverride();
    if (spec && sscanf(spec, "%ux%u", &w, &h) == 2 && w && h) return CGRectMake(0, 0, w, h);
    return UIScreen.mainScreen.bounds;
}

- (void)ios32PutUpOwnWindow {
    if (_ownWindow || (_view && _view.window)) return;
    const int sdk = Ios32GuestSdk();
    if (sdk >= 302) return;
    ios32::ObjCBridge* bridge = ios32::ObjCBridge::live();
    if (!bridge) return;
    UIWindow* over = nil;
    for (void* w : bridge->guestWindows()) over = (UIWindow*)w;
    // The size of the app's world: its topmost window's, or the screen it is
    // told it has while it has made no window yet.
    _ownWindow = [[UIWindow alloc] initWithFrame:over ? over.bounds : Ios32GuestScreenRect()];
    _ownWindow.backgroundColor = UIColor.blackColor;
    // A turn the guest gives it is kept over the launcher's fit; see
    // Ios32FilmWindowTurn.
    Ios32MarkFilmWindow(_ownWindow);
    [_ownWindow.layer setValue:@(_orientation) forKey:@"ios32FilmOrientation"];
    _ownWindow.windowLevel = (over ? over.windowLevel : UIWindowLevelNormal) + 1;
    Ios32MovieHolderView* holder = [[Ios32MovieHolderView alloc] initWithFrame:_ownWindow.bounds];
    holder.backgroundColor = UIColor.blackColor;
    holder.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UIView* film = [self ios32Surface];
    film.frame = holder.bounds;
    film.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [holder addSubview:film];
    [_ownWindow addSubview:holder];
    [holder release];
    bridge->putUpSystemWindow((void*)_ownWindow);
    [self ios32OfferDone];
    NSLog(@"ios32: the film plays in a window of its own %s, as the player of a guest "
          @"built %s did",
          over ? "over the app's" : "the size of the guest's screen, the app having none yet",
          sdk ? "for iPhone OS 3.1 or earlier" : "with no SDK named");
    // A film that never opens says so. AVPlayer can sit on an item it will
    // never read without ever reporting it failed, and the window it plays in
    // is over the whole game: the era's player ended a film it could not open
    // with an error, and its window with it.
    const void* const mine = _ownWindow;
    Ios32FilmAfter(self, 5, ^(Ios32MoviePlayer* film) {
        if (film->_ownWindow == mine && film->_loadState == 0 && !film->_ended) {
            NSLog(@"ios32: the film in its own window did not open in five seconds; it ends "
                  @"with an error, as the era's player ended one it could not open");
            Ios32SayFromTheMainLoop(^{ [film ios32FinishWithReason:1]; });  // MPMovieFinishReasonPlaybackError
        }
    });
}

// shouldAutoplay, for the player alone. From iPhone OS 3.2 the player
// prepared itself as soon as it was made and, told to play automatically --
// the default -- started once it could, with its view in a window: an app
// could set the URL, put the view up and never send -play. Here only
// -prepareToPlay and the film controller's own view started it, so a
// cocos2d guest that put the bare player's view over its window and waited
// for the film to finish before starting its director waited for good.
//
// Not a film the guest has played, paused or stopped already, and not before
// the next turn of the run loop, so that a guest that turns autoplay off
// right after placing the view is heard first.
- (void)ios32SurfaceReachedWindow {
    [self ios32AutoplayIfDue];
    [self ios32FullscreenFollowsTheView];
}

- (void)ios32SurfaceLeftItsWindow { [self ios32FullscreenFollowsTheView]; }

- (BOOL)ios32AutoplayDue {
    return _shouldAutoplay && !_everPlayed && !_ended && _playbackState == 0 &&
           _view.window != nil && _player != nil;
}

- (void)ios32AutoplayIfDue {
    if (![self ios32AutoplayDue] || Ios32GuestSdk() < 302) return;
    Ios32SayFromTheMainLoop(^{
        if ([self ios32AutoplayDue]) {
            NSLog(@"ios32: the film starts by itself, its view in a window and "
                  @"shouldAutoplay set");
            [self play];
        }
    });
}

- (void)ios32TakeDownOwnWindow {
    if (!_ownWindow) return;
    // Out of the window first, so that a film played again goes into a new one.
    [_view removeFromSuperview];
    if (ios32::ObjCBridge* bridge = ios32::ObjCBridge::live())
        bridge->takeDownSystemWindow((void*)_ownWindow);
    Ios32FilmWindowWentDown(_ownWindow);
    [_ownWindow release];
    _ownWindow = nil;
    [self ios32OfferDone];
}

// The 3.x player's private pair, which games of the day sent because the
// public interface had no way to say which way up a film should be: the
// full-screen player drew landscape unless told otherwise. A guest can send
// -setOrientation:animated: from its frame, every frame; unanswered, each
// send raised and the frame it was sent from was abandoned.
//
// Recorded, and heard on an upright host alone (ios32::filmTurnInItsWindow). On
// one in a landscape the film in its own window is already laid out for the
// display, whichever way the launcher has turned the guest, which is what the
// guest was turning it for; a second turn by the number named here would put it
// on its side for every guest whose own idea of left and right is the other way
// round from the launcher's.
- (void)setOrientation:(NSInteger)orientation animated:(BOOL)animated {
    if (_orientation == orientation) return;
    _orientation = orientation;
    if (!_ownWindow) return;
    [_ownWindow.layer setValue:@(orientation) forKey:@"ios32FilmOrientation"];
    ios32::layFilmsOutAgain();
}

// And the view the film is drawn in, which that player kept inside its own
// window and a subclass reached by -performSelector: to lay its controls over
// the picture. The same view -view answers.
- (UIView*)movieView { return [self view]; }

// And its own name for the playhead, before 3.2's MPMediaPlayback called it
// currentPlaybackTime: a guest that sets its intro film back to the start as
// the film fades out raised there, and the fade it was sent from was
// abandoned with the film's view still over the guest.
- (NSTimeInterval)currentTime { return [self currentPlaybackTime]; }
- (void)setCurrentTime:(NSTimeInterval)time { [self setCurrentPlaybackTime:time]; }

- (void)prepareToPlay {
    // AVPlayer loads on its own as soon as it has an item; there is nothing to
    // ask for. Answered so that a guest that waits on -isPreparedToPlay after
    // calling this is not waiting on nothing.
    [self ios32OpenAgain];
    if (_shouldAutoplay) [self play];
}

- (BOOL)isPreparedToPlay { return _loadState != 0; }

- (NSTimeInterval)duration {
    if (!_player.currentItem) return 0;
    const CMTime d = _player.currentItem.duration;
    if (CMTIME_IS_INDEFINITE(d) || !CMTIME_IS_VALID(d)) return 0;
    return CMTimeGetSeconds(d);
}

- (NSTimeInterval)playableDuration { return [self duration]; }

- (NSTimeInterval)currentPlaybackTime {
    if (!_player) return 0;
    const CMTime t = _player.currentTime;
    return CMTIME_IS_VALID(t) ? CMTimeGetSeconds(t) : 0;
}

- (void)setCurrentPlaybackTime:(NSTimeInterval)time {
    [_player seekToTime:CMTimeMakeWithSeconds(time, NSEC_PER_SEC)];
    _rewinds = NO;
}

- (NSURL*)contentURL { return _url; }

- (void)setContentURL:(NSURL*)url {
    if (url == _url) return;
    const BOOL was_on = _playbackState != 0, was_open = _loadState != 0;
    [_url release];
    _url = [Ios32MovieURL(url) retain];
    [self ios32Rebuild];
    // The film that was there is stopped and no longer open.
    [self retain];
    if (was_on) [self ios32Say:"MPMoviePlayerPlaybackStateDidChangeNotification"];
    if (was_open) [self ios32Say:"MPMoviePlayerLoadStateDidChangeNotification"];
    [self ios32SayReadiness];
    [self release];
}

- (UIColor*)backgroundColor { return _backgroundColor; }

- (void)setBackgroundColor:(UIColor*)color {
    [_backgroundColor release];
    _backgroundColor = [color retain];
    _view.backgroundColor = color;
}

- (NSInteger)scalingMode { return _scalingMode; }

- (void)setScalingMode:(NSInteger)mode {
    if (_scalingMode == mode) return;
    _scalingMode = mode;
    [self ios32ApplyScaling];
    [self ios32Say:"MPMoviePlayerScalingModeDidChangeNotification"];
}

- (NSInteger)playbackState { return _playbackState; }
- (NSInteger)loadState { return _loadState; }
- (NSInteger)controlStyle { return _controlStyle; }
- (void)setControlStyle:(NSInteger)style {
    _controlStyle = style;
    [self ios32OfferDone];
}
- (NSInteger)movieControlMode { return _controlMode; }
- (void)setMovieControlMode:(NSInteger)mode {
    _controlMode = mode;
    [self ios32OfferDone];
}
- (void)setControlMode:(NSInteger)mode {
    _controlMode = mode;
    [self ios32OfferDone];
}
- (NSInteger)repeatMode { return _repeatMode; }
- (void)setRepeatMode:(NSInteger)mode { _repeatMode = mode; }
- (NSInteger)movieSourceType { return _sourceType; }
- (void)setMovieSourceType:(NSInteger)type {
    _sourceType = type;
    _sourceFound = NO;
}
- (NSInteger)movieMediaTypes { return _mediaTypes; }
- (BOOL)shouldAutoplay { return _shouldAutoplay; }
- (void)setShouldAutoplay:(BOOL)autoplay { _shouldAutoplay = autoplay; }
- (BOOL)useApplicationAudioSession { return _useApplicationAudioSession; }
- (void)setUseApplicationAudioSession:(BOOL)use {
    _useApplicationAudioSession = use;
}
- (NSTimeInterval)initialPlaybackTime { return _initialPlaybackTime; }
- (void)setInitialPlaybackTime:(NSTimeInterval)time {
    _initialPlaybackTime = time;
}
// Fullscreen, which came with the player's view in iPhone OS 3.2.
//
// The view is placed by the guest and the film is there until the guest asks
// for fullscreen; then MediaPlayer showed it over everything, the way up the
// interface was, and put it back when the guest asked for that or the user
// pressed Done. For a long time both setters here were empty, on the
// reasoning that the view lives where the guest put it.
//
// So a film asked to be fullscreen is put up in a window of its own over the
// guest's, in a holder that lays it out upright on the display -- the window
// and the holder -ios32PutUpOwnWindow makes for the player of 3.1, listed
// and key while it is up, as the device's was (tools/devprobe's
// fw_film_windows), and marked as a film's window. Where the view was is
// written down first -- which view held it, at which place among that
// view's subviews, and its centre, bounds, transform and autoresizing mask
// -- and it is put back there, as it was, when fullscreen is left: when the
// guest asks for no fullscreen, when the film finishes for any reason, and
// when the guest stops it. A guest's finish handler is where it takes the
// player's view out of its window, and it finds it there.
//
// Only while the view is in a window. Asked for before that, MediaPlayer did
// nothing, neither then nor once the view was in one (fw_film_asked_early): the
// film played where the guest put it. It was kept here and acted on later, for
// a guest whose film lay a quarter out in its window; that was the turn given to
// its controller's view, which is the player's own (fw_film_out_of_its_controller).
// And it cost another its game: it asks as it makes the player, plays the film
// in a window of its own, notes the key window just then, and shows that
// again when the film is over. The film's window was up by then, and was noted.
//
// MediaPlayer left a film that played out, or was stopped, in fullscreen until
// the guest asked for none or let go of the player. The window is taken down
// here all the same: a guest that keeps its player would keep a black window
// over its picture, where the user of a device had Done to press.
//
// Not for a film in a holder -- a film controller's, presented or placed,
// which lays it out upright already; a second copy over it would be the same
// picture twice -- nor for a guest built before 3.2, whose player had no
// such property. Which films is ios32::filmTakesTheScreen;
// IOS32_FILM_FULLSCREEN=0 leaves every film where the guest put it, as
// before.
//
// The four notifications are posted around the two moves: will-enter and
// did-enter about going up, and will-exit and did-exit about coming down
// where the guest asked for that. Where the film's end is what took it
// down, both follow the finish: finish, will-exit, did-exit. That is the
// order remembered of a film that played out in fullscreen, and no device
// here has been asked about it. It is also the one that costs a guest
// least if it is wrong: a finish handler is where a guest stops listening,
// and one that takes a film leaving fullscreen for the user pressing Done
// would otherwise act on that first and on the finish after. Nothing is
// animated, and they carry no animation keys.
- (BOOL)isFullscreen { return _fullscreen; }

- (void)setFullscreen:(BOOL)full { [self setFullscreen:full animated:NO]; }

- (void)setFullscreen:(BOOL)full animated:(BOOL)animated {
    if (![NSThread isMainThread]) {
        // A window is put up, and a view moved, on the main thread.
        [self retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setFullscreen:full animated:animated];
            [self release];
        });
        return;
    }
    if (full) {
        if (!_view.window) return;
        _fullscreenAsked = YES;
        [self ios32GoFullscreenIfDue];
        return;
    }
    [self retain];
    if (_fullscreen) [self ios32SayFullscreen:"MPMoviePlayerWillExitFullscreenNotification"];
    // Asked again: an observer of that may have taken the film away.
    if ([self ios32LeaveFullscreen])
        [self ios32SayFullscreen:"MPMoviePlayerDidExitFullscreenNotification"];
    _fullscreenAsked = NO;
    [self release];
}

- (void)ios32SayFullscreen:(const char*)symbol {
    [NSNotificationCenter.defaultCenter postNotificationName:Ios32MovieNotification(symbol)
                                                      object:self];
}

// Whether the film's view is in a film controller's holder. By the classes
// themselves: the views between may be the guest's, and are not messaged.
- (BOOL)ios32FilmIsHeld {
    for (UIView* v = _view.superview; v; v = v.superview)
        for (Class c = object_getClass(v); c; c = class_getSuperclass(c))
            if (c == [Ios32MovieHolderView class]) return YES;
    return NO;
}

// Puts the film up over the guest's window, if it is asked for and the view
// is in a window. See -setFullscreen:animated:.
- (void)ios32GoFullscreenIfDue {
    if (!_view || !_view.window || _ended || _movingFilm) return;
    if (!ios32::filmTakesTheScreen(Ios32GuestSdk(), _fullscreenAsked, [self ios32FilmIsHeld],
                                   _ownWindow != nil))
        return;
    ios32::ObjCBridge* bridge = ios32::ObjCBridge::live();
    if (!bridge) return;
    // A guest's observer may let go of the player.
    [self retain];
    UIView* film = _view;
    UIView* was_in = film.superview;
    // By its address, and weakly: nothing here is to ask a guest view's
    // -hash, or to keep one the guest lets go of. Named in a pool of its own:
    // the table grows as it takes its first entry and reads it back, a retain
    // and an autorelease, which in the guest's pool kept the guest's view (see
    // g_ios32LiveWebViews).
    [_putIn release];
    _putIn = [[NSHashTable alloc] initWithOptions:NSPointerFunctionsWeakMemory |
                                                  NSPointerFunctionsObjectPointerPersonality
                                         capacity:1];
    @autoreleasepool {
        if (was_in) [_putIn addObject:was_in];
    }
    _putAt = was_in ? [was_in.subviews indexOfObjectIdenticalTo:film] : 0;
    _putCenter = film.center;
    _putBounds = film.bounds;
    _putTransform = film.transform;
    _putMask = film.autoresizingMask;
    [self ios32SayFullscreen:"MPMoviePlayerWillEnterFullscreenNotification"];
    // The observer may have taken the view out, or asked for no fullscreen.
    if (!_fullscreenAsked || _ownWindow || film.superview != was_in || !film.window) {
        [self release];
        return;
    }
    UIWindow* over = nil;
    for (void* w : bridge->guestWindows()) over = (UIWindow*)w;
    // The size of the app's world, as the 3.1 player's window is.
    _ownWindow = [[UIWindow alloc] initWithFrame:over ? over.bounds : Ios32GuestScreenRect()];
    _ownWindow.backgroundColor = UIColor.blackColor;
    Ios32MarkFilmWindow(_ownWindow);
    _ownWindow.windowLevel = (over ? over.windowLevel : UIWindowLevelNormal) + 1;
    Ios32MovieHolderView* holder = [[Ios32MovieHolderView alloc] initWithFrame:_ownWindow.bounds];
    holder.backgroundColor = UIColor.blackColor;
    holder.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // The holder first, so that the view goes from one window to another
    // and is never seen to have left its window.
    [_ownWindow addSubview:holder];
    _movingFilm = YES;
    _fullscreen = YES;
    film.transform = CGAffineTransformIdentity;
    film.frame = holder.bounds;
    film.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [holder addSubview:film];
    _movingFilm = NO;
    [holder release];
    bridge->putUpSystemWindow((void*)_ownWindow);
    [self ios32OfferDone];
    NSLog(@"ios32: the guest asked for its film fullscreen; it is put up in a window of its "
          @"own over the app's, upright on the display, from a %s where it was %@",
          was_in ? object_getClassName(was_in) : "view",
          NSStringFromCGRect(CGRectMake(_putCenter.x - _putBounds.size.width / 2,
                                        _putCenter.y - _putBounds.size.height / 2,
                                        _putBounds.size.width, _putBounds.size.height)));
    [self ios32SayFullscreen:"MPMoviePlayerDidEnterFullscreenNotification"];
    [self release];
}

// Takes a fullscreen film's window down and puts its view back where the
// guest had it. Answers whether the film was fullscreen; nothing is said
// here: the caller says will-exit and did-exit, about this where the guest
// asked for it and after the finish where the film's end did, and keeps the
// player until it has.
- (BOOL)ios32LeaveFullscreen {
    if (!_fullscreen) return NO;
    // First, so that the view's moves below are not taken for the guest's.
    _fullscreen = NO;
    _fullscreenAsked = NO;
    _movingFilm = YES;
    UIView* film = _view;
    [self ios32TakeDownOwnWindow];
    // Read in a pool of its own and held across the move instead: the table
    // hands its entry back autoreleased, into the guest's pool otherwise.
    UIView* back = nil;
    @autoreleasepool {
        back = [[_putIn anyObject] retain];
    }
    if (film && back) {
        film.autoresizingMask = _putMask;
        film.transform = CGAffineTransformIdentity;
        film.bounds = _putBounds;
        film.center = _putCenter;
        film.transform = _putTransform;
        [back insertSubview:film atIndex:MIN(_putAt, back.subviews.count)];
    }
    _movingFilm = NO;
    NSLog(@"ios32: the film leaves fullscreen; its window comes down and its view is %s",
          film && back ? "back where the guest had it" : "in no view, the one it was in "
                                                         "having gone");
    [back release];
    [_putIn release];
    _putIn = nil;
    return YES;
}

// The film's view has moved, or been taken out, and not by this side.
//
// On the next turn of the main queue, like the autoplay: this is called from
// inside UIKit's own move of the view. A fullscreen film whose
// view is no longer in its window is one the guest took away -- out of every
// view, or into one of its own -- where a skip of the guest's own neither
// stops the film nor asks for no fullscreen: the window comes down, and the
// view is left where the guest has put it.
- (void)ios32FullscreenFollowsTheView {
    if (_movingFilm || !_fullscreen) return;
    [self retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (_fullscreen && _ownWindow && _view.window != _ownWindow) {
            NSLog(@"ios32: the guest took a fullscreen film's view %s; the film's window "
                  @"comes down",
                  _view.window ? "into a view of its own" : "out of its window");
            _fullscreen = NO;
            _fullscreenAsked = NO;
            [_putIn release];
            _putIn = nil;
            UIWindow* gone = _ownWindow;
            _ownWindow = nil;
            if (ios32::ObjCBridge* bridge = ios32::ObjCBridge::live())
                bridge->takeDownSystemWindow((void*)gone);
            Ios32FilmWindowWentDown(gone);
            [gone release];
            [self ios32OfferDone];
        }
        [self release];
    });
}

// The rest of the 6.0 header, not only what the staged apps were counted to
// use: a guest can ask -naturalSize in its load-state observer, and an unknown
// selector there takes the observer with it.
//
// The film's own size, which MediaPlayer had by the time it said the load
// state changed, and zero before, as it was.
- (CGSize)naturalSize {
    AVPlayerItem* item = _player.currentItem;
    if (!item || item.status != AVPlayerItemStatusReadyToPlay) return CGSizeZero;
    return item.presentationSize;
}

- (BOOL)readyForDisplay {
    return _loadState != 0 && (!_view || _view.ios32Layer.readyForDisplay);
}

// -1 is "the film's own end", which is what an item with no forward end time
// plays to.
- (NSTimeInterval)endPlaybackTime {
    const CMTime t = _player.currentItem.forwardPlaybackEndTime;
    return CMTIME_IS_VALID(t) && !CMTIME_IS_INDEFINITE(t) ? CMTimeGetSeconds(t) : -1;
}

- (void)setEndPlaybackTime:(NSTimeInterval)time {
    _player.currentItem.forwardPlaybackEndTime =
        time < 0 ? kCMTimeInvalid : CMTimeMakeWithSeconds(time, NSEC_PER_SEC);
}

- (float)currentPlaybackRate { return _player.rate; }
- (void)setCurrentPlaybackRate:(float)rate { _player.rate = rate; }

// Seeking is scanning at twice the rate, the way the transport buttons did it,
// and states 4 and 5 while it lasts.
- (void)beginSeekingForward {
    if (!_player) return;
    _player.rate = 2.0f;
    [self ios32SetPlaybackState:4];  // MPMoviePlaybackStateSeekingForward
}

- (void)beginSeekingBackward {
    if (!_player || !_player.currentItem.canPlayReverse) return;
    _player.rate = -2.0f;
    [self ios32SetPlaybackState:5];  // MPMoviePlaybackStateSeekingBackward
}

- (void)endSeeking {
    if (_playbackState != 4 && _playbackState != 5) return;
    _player.rate = 1.0f;
    [self ios32SetPlaybackState:1];
}

- (BOOL)allowsAirPlay { return _allowsAirPlay; }
- (void)setAllowsAirPlay:(BOOL)allows { _allowsAirPlay = allows; }
- (BOOL)isAirPlayVideoActive { return NO; }

// A view the guest can dress, which a device drew behind the film. Not placed
// anywhere: a subview of the surface would draw over the film, not behind
// it, and the surface's own background colour is what shows around the
// picture either way.
- (UIView*)backgroundView {
    if (!_backgroundView) _backgroundView = [[UIView alloc] initWithFrame:CGRectZero];
    return _backgroundView;
}

- (UIImage*)thumbnailImageAtTime:(NSTimeInterval)time timeOption:(NSInteger)option {
    AVAsset* asset = _player.currentItem.asset;
    if (!asset) return nil;
    AVAssetImageGenerator* gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    gen.appliesPreferredTrackTransform = YES;
    // MPMovieTimeOptionExact is 1; nearest keyframe is the default.
    if (option == 1) {
        gen.requestedTimeToleranceBefore = kCMTimeZero;
        gen.requestedTimeToleranceAfter = kCMTimeZero;
    }
    CGImageRef cg = [gen copyCGImageAtTime:CMTimeMakeWithSeconds(time, NSEC_PER_SEC)
                                actualTime:NULL
                                     error:NULL];
    if (!cg) return nil;
    UIImage* image = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return image;
}

// One notification per time, on the main thread, as MediaPlayer posted them.
- (void)requestThumbnailImagesAtTimes:(NSArray*)times timeOption:(NSInteger)option {
    for (NSNumber* time in times) {
        if (![time isKindOfClass:[NSNumber class]]) continue;
        const NSTimeInterval at = time.doubleValue;
        UIImage* image = [self thumbnailImageAtTime:at timeOption:option];
        NSMutableDictionary* info = [NSMutableDictionary dictionary];
        info[Ios32MovieNotification("MPMoviePlayerThumbnailTimeKey")] = @(at);
        if (image) info[Ios32MovieNotification("MPMoviePlayerThumbnailImageKey")] = image;
        [self retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter
                postNotificationName:Ios32MovieNotification(
                                         "MPMoviePlayerThumbnailImageRequestDidFinishNotification")
                              object:self
                            userInfo:info];
            [self release];
        });
    }
}

- (void)cancelAllThumbnailImageRequests { }
- (id)accessLog { return nil; }
- (id)errorLog { return nil; }
- (NSArray*)timedMetadata { return nil; }

// iAd's pre-roll, MediaPlayer's iAdAdditions of iOS 7. iAd is gone, so there
// is never an ad to prepare or play: the completion is told so at once, with
// the error iAd gave when it had nothing to show, and an app that plays its
// content from that handler -- the usual shape -- plays it. A guest may ask
// for the preparation at launch.
+ (void)preparePrerollAds { }
- (void)playPrerollAdWithCompletionHandler:(void (^)(NSError*))completion {
    if (!completion) return;
    NSError* none = [NSError errorWithDomain:@"ADErrorDomain"
                                        code:3  // ADErrorInventoryUnavailable
                                    userInfo:nil];
    dispatch_async(dispatch_get_main_queue(), ^{ completion(none); });
}
- (void)cancelPreroll { }

@end

// The film player's controller, rebuilt on the same player.
//
// MediaPlayer still has the class and it is no better off than the player it
// wraps: its -view is an _MPMoviePlayerProxyView with nothing behind it, and
// its -moviePlayer never loads. GameSalad's iPad intro waits for
// MPMoviePlayerLoadStateDidChangeNotification before it presents the controller
// and only leaves the intro when the film says it has finished, so the guest ran
// its first frames behind a white intro screen that never went away. A guest
// can also put the controller's view straight into its own window and wait the
// same way.
//
// So -moviePlayer is an Ios32MoviePlayer, which loads as soon as it is made and
// says so. The film starts when the view reaches a window, which is what
// shouldAutoplay meant for this controller whether it was presented or placed,
// and it goes away by itself when it was put up with
// -presentMoviePlayerViewControllerAnimated:, as it did.
//
// A guest that presented it as an ordinary modal usually takes it down itself,
// from its finish observer, and a second dismissal from here would take the
// guest's own controller down with it: GameSalad's intro dismisses its film
// there and then its intro controller. But not every guest does. One built with
// SDK 3.2 can present its subclass with -presentModalViewController:animated:,
// stop the film from its skip button, and have its handler only release the
// controller -- on an iPad of the day the film went away -- so here the black
// holder stayed over the guest for good, the guest's own view taken out of the
// window by the presentation. So a film that is over and whose controller the
// guest has left up after its handlers have run is taken down from here; see
// -ios32TakeDownIfLeftUp.
@interface Ios32MoviePlayerViewController : UIViewController {
@public
    BOOL ios32_presentedForMovie;
}
- (void)ios32ViewMovedToWindow:(UIWindow*)window;
- (void)ios32PresentingOverWindow:(UIWindow*)window;
- (void)ios32KeepLaterViewsAbove:(UIView*)holder;
@end


// The holders that are in a window, none of them kept, and the way to have
// them laid out again.
//
// A holder turns its film back by the turn its window has when UIKit lays the
// holder out, and UIKit lays it out when its own bounds change -- not when its
// window is turned. A window is turned after that: the launcher fits a guest's
// window with a transform (GuestTransition.place), and a guest turns the
// film's window itself. A guest of iPhone OS 2 can send its key window -- the
// film's own, see -ios32PutUpOwnWindow -- a half turn right after -play; the
// holder was laid out in that half turn, the launcher's next settle put its
// quarter turn back on the window a tenth of a second later, and the film
// stayed as the half turn had left it: on its side, in a band across the
// middle of the screen. Which way round that came out was the order of two
// things in one turn of the run loop.
//
// So a holder is listed for as long as it is in a window, and is laid out
// again whenever that window's transform is set (see the -setTransform: put
// on UIWindow in bindClasses) and once the launcher has settled the guest's
// windows, which is where a view between the holder and its window is turned
// or has a turn taken off (ios32::layFilmsOutAgain).
static NSHashTable* Ios32MovieHolders() {
    static NSHashTable* holders;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ holders = [[NSHashTable weakObjectsHashTable] retain]; });
    return holders;
}

// `window` nil is every holder there is.
static void Ios32LayFilmsOutAgain(UIWindow* window) {
    // A view is laid out, and let go of, on the main thread.
    if (![NSThread isMainThread]) return;
    NSHashTable* holders = Ios32MovieHolders();
    @synchronized(holders) {
        // Nearly always: no film is up.
        if (!holders.count) return;
    }
    // The table hands its holders out autoreleased; not into a pool of the
    // guest's, which may outlive the film by any length of time.
    @autoreleasepool {
        NSArray* now;
        @synchronized(holders) { now = holders.allObjects; }
        for (UIView* h in now)
            if (h.window && (!window || h.window == window)) [h setNeedsLayout];
    }
}

namespace ios32 {
void layFilmsOutAgain() { Ios32LayFilmsOutAgain(nil); }
}  // namespace ios32

// The film among what lies in a holder. The guest may have laid views of its own
// in there, beneath the film too; they are not messaged.
static UIView* Ios32FilmIn(UIView* holder) {
    for (UIView* v in holder.subviews)
        for (Class c = object_getClass(v); c; c = class_getSuperclass(c))
            if (c == [Ios32MovieSurface class]) return v;
    return nil;
}

@implementation Ios32MovieHolderView
- (void)didMoveToWindow {
    [super didMoveToWindow];
    NSHashTable* holders = Ios32MovieHolders();
    // In a pool of its own: UIKit moves the holder inside the guest's send,
    // and the table reads the holders it names as it adds one or takes one
    // off, this one included. See g_ios32LiveWebViews.
    @autoreleasepool {
        @synchronized(holders) {
            if (self.window) [holders addObject:self];
            else [holders removeObject:self];
        }
    }
    [self setNeedsLayout];
    [ios32_controller ios32KeepLaterViewsAbove:self];
    [ios32_controller ios32ViewMovedToWindow:self.window];
}

// The film is laid out upright on the display, not in the window. A guest
// window that is turned a quarter is a landscape game drawing its own world
// turned inside the portrait fiction; a film presented in it was laid out in
// that portrait and came out on its side. On the device a controller which only
// answers YES for landscape was turned by UIKit to match; nothing turns it now,
// so the film inside is turned back here, every time UIKit lays the holder out.
//
// By the turn between the holder and the display, which is the window's and
// the holder's own together. UIKit does turn some holders itself: where a guest
// adds its MPMoviePlayerViewController's view straight to its window, the
// holder came out with landscape bounds in a portrait frame, and turning the
// film back by the window's turn alone put it on its side a second time, in a
// strip down the middle of the screen.
//
// Upright on the display for every film but one kind: in a film's own window,
// the film of a guest linked before iPhone OS 3.2 is upright to LandscapeRight --
// on a host in a landscape only for one linked before 3.0 -- and turned as the
// guest turned the window.
//
// And not where UIKit would have turned nothing: a guest can put the view it has from
// its film controller's player into its window and never ask the controller for its
// view. No controller has that view, and it lies as the guest has it, as the game
// around it does: one such game's film is on its side in the file, for a window
// that is upright under a picture that is not.
- (void)layoutSubviews {
    [super layoutSubviews];
    UIView* film = Ios32FilmIn(self);
    if (!film) return;
    const CGRect b = self.bounds;
    const CGAffineTransform t = self.window ? self.window.transform
                                            : CGAffineTransformIdentity;
    // The holder's x axis in its window's coordinates.
    CGFloat inner = 0;
    if (self.window) {
        const CGPoint o = [self convertPoint:CGPointZero toView:nil];
        const CGPoint x = [self convertPoint:CGPointMake(1, 0) toView:nil];
        inner = atan2(x.y - o.y, x.x - o.x);
    }
    CGFloat angle = atan2(t.b, t.a) + inner;
    // Upright on the display is not where every film was. In a film's own
    // window the player drew for LandscapeRight whatever the bar said, and the
    // guest's turn of that window turned the film with it: the film is laid out
    // that far from upright, which is nought for every other film. See
    // ios32::filmTurnInItsWindow.
    CGFloat from_upright = 0;
    if (self.window && [self.window.layer valueForKey:@"ios32FilmWindow"]) {
        NSValue* turned = [self.window.layer valueForKey:@"ios32GuestTurn"];
        const CGAffineTransform g =
            turned ? turned.CGAffineTransformValue : CGAffineTransformIdentity;
        from_upright = ios32::filmTurnInItsWindow(
                           Ios32GuestSdk(), (int)self.window.windowScene.interfaceOrientation,
                           atan2(g.b, g.a) * 180 / M_PI,
                           [[self.window.layer valueForKey:@"ios32FilmOrientation"] intValue]) *
                       M_PI / 180;
    }
    angle -= from_upright;
    if (ios32_asPlaced) angle = 0;
    while (angle > M_PI) angle -= 2 * M_PI;
    while (angle <= -M_PI) angle += 2 * M_PI;
    const bool quarter = fabs(fabs(angle) - M_PI_2) < 0.01;
    // Said for the first few layouts, because what a film looks like is the
    // only other evidence of what this decided. A layout that finds the turn
    // this holder's last one found says nothing: a holder is laid out again
    // at every settle of the guest's windows, and would use the lines up.
    static std::atomic<int> said{0};
    const int found = (int)lround(angle * 180 / M_PI) + 361;
    const bool news = ios32_found != found;
    ios32_found = found;
    if (news && said.fetch_add(1, std::memory_order_relaxed) < 12) {
        NSLog(@"ios32: a film laid out in %@ (window turn %.3f %.3f, holder turned %.0f "
              @"degrees in it; %s%s)",
              NSStringFromCGRect(b), t.a, t.b, inner * 180 / M_PI,
              ios32_asPlaced ? "as the guest has placed it" : quarter ? "turned back" : "upright",
              from_upright != 0 ? ", to the landscape right the player before 3.2 drew for "
                                  "and the guest's turn of its window, not to the display"
                                : "");
    }
    // A half turn is upside down, and the bounds stay as they are.
    const bool half = fabs(fabs(angle) - M_PI) < 0.01;
    film.autoresizingMask = UIViewAutoresizingNone;
    if (quarter) {
        film.transform = CGAffineTransformMakeRotation(-angle);
        film.bounds = CGRectMake(0, 0, b.size.height, b.size.width);
    } else {
        film.transform = half ? CGAffineTransformMakeRotation(M_PI)
                              : CGAffineTransformIdentity;
        film.bounds = CGRectMake(0, 0, b.size.width, b.size.height);
    }
    film.center = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));
}
@end

// The guest's modal changes that are under way or waiting their turn, kept
// with the queue they wait in; see g_modal_queues.
namespace ios32 {
namespace {
bool modalChangeUnderWay(UIViewController* me);
bool modalChangeWaiting(UIViewController* me);
}  // namespace
}  // namespace ios32

@implementation Ios32MoviePlayerViewController {
    Ios32MoviePlayer* _moviePlayer;
    BOOL _autoplayed;
    BOOL _takeDownAsked;
    // The window this was presented over and the views it held as the guest
    // asked, none of them kept; see -ios32PresentingOverWindow:.
    NSHashTable* _underAtPresent;
}

- (id)initWithContentURL:(NSURL*)url {
    if (!(self = [super initWithNibName:nil bundle:nil])) return nil;
    _moviePlayer = [[Ios32MoviePlayer alloc] initWithContentURL:url];
    [_moviePlayer ios32IsOfController:self];
    // MPMovieControlStyleFullscreen, this controller's default.
    [_moviePlayer setControlStyle:2];
    // Observed under this controller, as MediaPlayer's own was, so that a
    // guest removing the controller as an observer of its player's finish --
    // the era's way of keeping it up after the film -- reaches this.
    [NSNotificationCenter.defaultCenter
        addObserver:self
           selector:@selector(ios32MovieFinished:)
               name:Ios32MovieNotification("MPMoviePlayerPlaybackDidFinishNotification")
             object:_moviePlayer];
    // And its stops, for the one no finish is said for: a guest built for
    // iPhone OS 3.2 stopping the film itself (see -[Ios32MoviePlayer stop]).
    [NSNotificationCenter.defaultCenter
        addObserver:self
           selector:@selector(ios32MovieStopped:)
               name:Ios32MovieNotification("MPMoviePlayerPlaybackStateDidChangeNotification")
             object:_moviePlayer];
    return self;
}

- (instancetype)initWithNibName:(NSString*)nib bundle:(NSBundle*)bundle {
    return [self initWithContentURL:nil];
}

- (id)init { return [self initWithContentURL:nil]; }

// The holder outlives this where the guest put it into a window of its own
// instead of presenting -- [window addSubview:controller.view], and a release
// of the controller once the film is over -- and a holder that is moved or
// taken out of its window after that messages what its pointer names. So the
// pointer goes with the controller.
- (void)ios32LetGoOfItsOwn {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_moviePlayer ios32IsOfController:nil];
    [_moviePlayer release];
    _moviePlayer = nil;
    [_underAtPresent release];
    _underAtPresent = nil;
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}

- (id)moviePlayer { return _moviePlayer; }

// What the window held when the guest asked for the film to be presented, so
// that what the guest adds afterwards can be told from it.
//
// On the guest's system the presentation's container went into the window
// during the present call, so a view the guest added to its window on the next
// line was above the film: one engine puts a clear view there whose touch
// stops the film, which is how its intro is skipped. Today's UIKit puts the
// container in later, above everything the window holds by then, and the
// tap landed on the film. The window is remembered here and put right when
// the holder reaches it; see -ios32KeepLaterViewsAbove:.
- (void)ios32PresentingOverWindow:(UIWindow*)window {
    [_underAtPresent release];
    _underAtPresent = nil;
    if (!window) return;
    // By their addresses, and weakly: nothing here is to ask a guest view's
    // -hash, or to keep one the guest lets go of. Named in a pool of its own,
    // since the table reads back what it holds each time it grows: from the
    // guest's present, that kept the guest's views in the guest's pool (see
    // g_ios32LiveWebViews).
    _underAtPresent =
        [[NSHashTable alloc] initWithOptions:NSPointerFunctionsWeakMemory |
                                             NSPointerFunctionsObjectPointerPersonality
                                    capacity:0];
    @autoreleasepool {
        [_underAtPresent addObject:window];
        for (UIView* v in window.subviews) [_underAtPresent addObject:v];
    }
}

// The holder has reached a window: the views the guest added to that window
// after it asked for the presentation go back above the presentation's
// container, in their own order. Once, and only for the window the film was
// presented over. UIKit's own furniture is left where UIKit put it.
- (void)ios32KeepLaterViewsAbove:(UIView*)holder {
    UIWindow* window = holder.window;
    if (!window || !_underAtPresent) return;
    // In a pool of its own: each -containsObject: reads back the view it
    // finds, a retain and an autorelease, and the holder reaches its window
    // inside the guest's send. See g_ios32LiveWebViews.
    @autoreleasepool {
        NSHashTable* under = [_underAtPresent autorelease];
        _underAtPresent = nil;
        if (![under containsObject:window]) return;
        // The container: what of the window's own holds the holder.
        UIView* container = holder;
        while (container.superview && container.superview != window)
            container = container.superview;
        if (container.superview != window) return;
        NSMutableArray* later = [NSMutableArray array];
        for (UIView* v in window.subviews) {
            if (v == container) break;
            if ([under containsObject:v]) continue;
            // UIKit's furniture by its classes' names, which the SDK does not
            // declare; why by name, see isPresentationFurniture in
            // run_loop_chrome.mm.
            const char* name = object_getClassName(v);
            if (!strncmp(name, "UITransitionView", 16) || !strncmp(name, "UIDropShadowView", 16) ||
                !strncmp(name, "_UI", 3))
                continue;
            [later addObject:v];
        }
        for (UIView* v in later) [window bringSubviewToFront:v];
        if (later.count) {
            static std::atomic<int> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
                NSLog(@"ios32: %lu view(s) the guest added to its window after presenting a "
                      @"film (the first a %s) are kept above the presentation, as they were "
                      @"when the container went in during the present call",
                      (unsigned long)later.count, object_getClassName(later.firstObject));
            }
        }
    }
}

// The player's view, whichever of the two is asked for it first.
- (void)loadView {
    Ios32MovieHolderView* const holder = (Ios32MovieHolderView*)[_moviePlayer view];
    if (!holder) return [super loadView];  // let go of its player already
    holder->ios32_asPlaced = NO;
    [holder setNeedsLayout];
    self.view = holder;
}

// Shown by presentation, the film plays whatever shouldAutoplay says: a
// presented MPMoviePlayerViewController started its film as it came up. A
// guest can turn autoplay off, wait for the film to load, present the
// controller and wait for the film's end without ever sending -play; here
// the film stood on its first frame, a white one, and the guest behind it
// waited for good. A controller whose view the guest placed in a window
// itself is not being presented, and follows shouldAutoplay as before.
- (BOOL)ios32ShownByPresentation {
    return self.presentingViewController != nil || self.isBeingPresented;
}

- (void)ios32ViewMovedToWindow:(UIWindow*)window {
    if (!window || _autoplayed) return;
    if (![self ios32ShownByPresentation] && ![_moviePlayer shouldAutoplay]) return;
    _autoplayed = YES;
    // A guest that started the film itself has had its answer already. One
    // that only paused it has not: a guest may pause each film as it makes it,
    // drive the one without controls itself, and leave the one with full-screen
    // controls to start as it is presented, which it did. Asked "is it
    // stopped", that film stays paused on a black screen and the guest waits for
    // its end.
    if (![_moviePlayer ios32EverPlayed]) [_moviePlayer play];
}

// And asked again once it is up, for a view that reached its window before
// UIKit had said who presents it.
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self ios32ViewMovedToWindow:self.viewIfLoaded.window];
}

- (void)ios32MovieFinished:(NSNotification*)note {
    if (!ios32_presentedForMovie) {
        [self ios32TakeDownIfLeftUp];
        return;
    }
    ios32_presentedForMovie = NO;
    UIViewController* by = self.presentingViewController;
    if (by && by.presentedViewController == self) {
        // Where the presenter's view came back is said here as it is where
        // a film left up is taken down: this is the way most films end, and
        // a view that came back level where the guest had turned it showed
        // only in the pictures. See Ios32SayHowAPresenterCameBack.
        [by dismissViewControllerAnimated:YES completion:^{
            Ios32SayHowAPresenterCameBack("the film's presenter view", by);
        }];
    }
}

- (void)ios32MovieStopped:(NSNotification*)note {
    // Only a stop that no finish was said for. One that was is the finish's,
    // and a guest that took this controller off its finish to keep it up has
    // said what it wants.
    if ([_moviePlayer playbackState] != 0 || [_moviePlayer ios32Ended]) return;
    [self ios32TakeDownIfLeftUp];
}

// A film that is over, in a controller the guest presented as an ordinary
// modal. Looked at again half a second on, from the main queue, so the guest's
// own handlers have run and any dismissal of its own has begun or waits in the
// modal queue. A controller still presented then, its film still stopped, has
// been left up, and is taken down the way MediaPlayer's would have gone.
//
// Not while a modal change is under way or waiting its turn for the controller
// that presented it, nor while this one is still arriving or has something up
// over it: those are looked at again a little later, a few times, because a
// film that fails at once ends inside its own presentation. Not after the
// session either: the controller that presented it belongs to a guest that
// has gone.
- (void)ios32TakeDownIfLeftUp {
    ios32::ObjCBridge* bridge = ios32::ObjCBridge::live();
    if (_takeDownAsked || !bridge) return;
    _takeDownAsked = YES;
    [self ios32LookAgainIn:NSEC_PER_SEC / 2 tries:8 bridge:bridge];
}

- (void)ios32LookAgainIn:(int64_t)wait tries:(int)tries bridge:(ios32::ObjCBridge*)bridge {
    [self retain];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, wait), dispatch_get_main_queue(), ^{
        UIViewController* by = self.presentingViewController;
        const bool same = ios32::ObjCBridge::live() == bridge && !bridge->isShutDown() &&
                          !bridge->isDead();
        const bool leftUp = same && by && by.presentedViewController == self &&
                            !self.isBeingDismissed && [_moviePlayer playbackState] == 0;
        const bool busy = leftUp && (self.isBeingPresented || self.presentedViewController ||
                                     ios32::modalChangeUnderWay(by) ||
                                     ios32::modalChangeWaiting(by));
        if (busy && tries > 1) {
            [self ios32LookAgainIn:NSEC_PER_SEC / 4 tries:tries - 1 bridge:bridge];
        } else {
            _takeDownAsked = NO;
            if (leftUp && !busy) {
                NSLog(@"ios32: a %s whose film is over was left up by the guest; taken down",
                      object_getClassName(self));
                [by dismissViewControllerAnimated:YES completion:^{
                    Ios32SayHowAPresenterCameBack("the film's presenter view", by);
                }];
            }
        }
        [self release];
    });
}

- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return YES;
}

@end

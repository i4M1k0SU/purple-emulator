// What UIKit does with the storyboard the Info.plist names (device): whose window the
// first scene goes into, when it is shown, and what becomes of it where the delegate
// puts a window of its own in its place.
//
//   fw.board.plain    a delegate with a `window` and nothing else
//   fw.board.own      -didFinishLaunching gives `window` one of the app's own and shows it
//   fw.board.unshown  ...and does not show it
//   fw.board.held     ...shows it, and holds the first one as well
//   fw.board.beside   the app's own is shown and `window` is left as it was
//   fw.board.given    `window` answers one of the app's own from the start
//   fw.board.none     a delegate without a `window`
//   fw.board.dropped  -didFinishLaunching sets `window` to nil
//   fw.board.unkeyed  ...gives it one of the app's own that it only takes out of hiding
//   fw.board.both     ...shows the one that is there, and then one of the app's own
//   fw.board.asked    a delegate that has -window alone, which answers nil
//   fw.board.told     a delegate that has -setWindow: alone
//
// Each is a launch of its own, asked for by Documents/devprobe-only, of a copy of the
// bundle whose Info.plist has FWMain for UIMainStoryboardFile; without that key the
// answer is called <name>.unnamed.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#import "devprobe.h"
#import "runner.h"

static NSMutableArray *boardSaid;
static void said(NSString *what) {
    if (!boardSaid) boardSaid = [NSMutableArray new];
    if (boardSaid.count < 80) [boardSaid addObject:what];
}

@interface FWBoardWindow : UIWindow
@end
@implementation FWBoardWindow
@end

@interface FWBoardController : UIViewController
@end
@implementation FWBoardController
- (instancetype)initWithCoder:(NSCoder *)coder {
    said(@"controller made");
    return [super initWithCoder:coder];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    said(@"viewDidLoad");
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    said([@"viewDidAppear in " stringByAppendingString:NSStringFromClass([self.view.window class])]);
}
@end

// Says that what holds it has gone.
@interface FWBoardWitness : NSObject
@property(copy) NSString *of;
@end
@implementation FWBoardWitness
- (void)dealloc { said([self.of stringByAppendingString:@" gone"]); }
@end

static NSString *windowNamed(UIWindow *w) {
    if (!w) return @"nil";
    if ([w isKindOfClass:[FWBoardWindow class]]) return @"own";
    return [w.rootViewController isKindOfClass:[FWBoardController class]] ? @"board's" : @"another";
}

static void watchWindows(void) {
    static NSMutableArray *held;
    held = [NSMutableArray new];
    for (NSString *name in @[UIWindowDidBecomeVisibleNotification, UIWindowDidBecomeHiddenNotification,
                             UIWindowDidBecomeKeyNotification, UIWindowDidResignKeyNotification,
                             UIApplicationDidFinishLaunchingNotification, UIApplicationDidBecomeActiveNotification])
        [held addObject:[[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
            NSString *what = [[name stringByReplacingOccurrencesOfString:@"Notification" withString:@""]
                stringByReplacingOccurrencesOfString:@"UIWindowDid" withString:@""];
            BOOL const window = [n.object isKindOfClass:[UIWindow class]];
            if (window && [windowNamed(n.object) isEqual:@"another"]) return;
            said(window ? [NSString stringWithFormat:@"%@ %@", windowNamed(n.object), what] : what);
        }]];
}

@interface FWBoardApplication : UIApplication
@end
@implementation FWBoardApplication
- (instancetype)init {
    watchWindows();
    return [super init];
}
@end

static UIWindow *ownWindow(void) {
    UIWindow *w = [[FWBoardWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    w.rootViewController = [[UIStoryboard storyboardWithName:@"FWMain" bundle:nil] instantiateInitialViewController];
    return w;
}

@interface FWBoardDelegate : UIResponder <UIApplicationDelegate>
@property(strong) UIWindow *beside;
- (void)launched;
@end
@implementation FWBoardDelegate
- (BOOL)application:(UIApplication *)app willFinishLaunchingWithOptions:(NSDictionary *)options {
    said(@"willFinishLaunching");
    return YES;
}
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    NSMutableArray *there = [NSMutableArray new];
    for (UIWindow *w in app.windows)
        [there addObject:[NSString stringWithFormat:@"%@%@", windowNamed(w), w.hidden ? @" hidden" : @""]];
    said([NSString stringWithFormat:@"didFinishLaunching with (%@)", [there componentsJoinedByString:@", "]]);
    [self launched];
    said(@"didFinishLaunching ends");
    return YES;
}
- (void)applicationDidBecomeActive:(UIApplication *)app { said(@"applicationDidBecomeActive:"); }
- (void)launched {}
@end

@interface FWBoardWindowDelegate : FWBoardDelegate {
  @public
    UIWindow *_window;
}
@property(strong, nonatomic) UIWindow *window;
@end
@implementation FWBoardWindowDelegate
- (UIWindow *)window {
    said([@"window is " stringByAppendingString:windowNamed(_window)]);
    return _window;
}
- (void)setWindow:(UIWindow *)w {
    said([@"setWindow: " stringByAppendingString:windowNamed(w)]);
    if (w && !objc_getAssociatedObject(w, "witness")) {
        FWBoardWitness *witness = [FWBoardWitness new];
        witness.of = windowNamed(w);
        objc_setAssociatedObject(w, "witness", witness, OBJC_ASSOCIATION_RETAIN);
    }
    _window = w;
}
@end

#define BOARD(NAME, SUPER, BODY)                                                     \
    @interface DPApplication_fw_board_##NAME : FWBoardApplication @end               \
    @implementation DPApplication_fw_board_##NAME @end                               \
    @interface DPDelegate_fw_board_##NAME : SUPER @end                               \
    @implementation DPDelegate_fw_board_##NAME BODY @end

static void whatTheBoardDid(DPCase *c, const char *name) {
    NSString *const wants = [@"DPApplication_" stringByAppendingString:DPAskedFor() ?: @""];
    if (![NSStringFromClass([UIApplication sharedApplication].class) isEqual:wants]) {
        DPSkip(c, name, "asked for by name in a launch of its own");
        return;
    }
    DPAfter(c, 1, ^{
        BOOL const named = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIMainStoryboardFile"] != nil;
        NSString *const n = [@(name) stringByAppendingString:named ? @"" : @".unnamed"];
        DPReport(c, n.UTF8String, YES, nil, DPJStr([boardSaid componentsJoinedByString:@"; "]));
        NSMutableArray *there = [NSMutableArray new];
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if ([windowNamed(w) isEqual:@"another"]) continue;
            [there addObject:[NSString stringWithFormat:@"%@ %@%@", windowNamed(w), NSStringFromCGRect(w.frame), w.hidden ? @" hidden" : @""]];
        }
        DPReport(c, [n stringByAppendingString:@".windows"].UTF8String, YES, nil, DPJStr([there componentsJoinedByString:@"; "]));
    });
}

BOARD(plain, FWBoardWindowDelegate, )
BOARD(own, FWBoardWindowDelegate,
      -(void)launched { self.window = ownWindow(); [self->_window makeKeyAndVisible]; })
BOARD(unshown, FWBoardWindowDelegate, -(void)launched { self.window = ownWindow(); })
BOARD(held, FWBoardWindowDelegate,
      -(void)launched { self.beside = self->_window; self.window = ownWindow(); [self->_window makeKeyAndVisible]; })
BOARD(beside, FWBoardWindowDelegate, -(void)launched { self.beside = ownWindow(); [self.beside makeKeyAndVisible]; })
BOARD(given, FWBoardWindowDelegate,
      -(UIWindow *)window { if (!self->_window) self->_window = [[FWBoardWindow alloc] initWithFrame:[UIScreen mainScreen].bounds]; return [super window]; })
BOARD(none, FWBoardDelegate, )
BOARD(dropped, FWBoardWindowDelegate, -(void)launched { self.window = nil; })
BOARD(unkeyed, FWBoardWindowDelegate,
      -(void)launched { self.window = ownWindow(); self->_window.hidden = NO; })
BOARD(both, FWBoardWindowDelegate,
      -(void)launched { [self->_window makeKeyAndVisible]; self.beside = ownWindow(); [self.beside makeKeyAndVisible]; })
BOARD(asked, FWBoardDelegate, -(UIWindow *)window { said(@"window is nil"); return nil; })
BOARD(told, FWBoardDelegate, -(void)setWindow:(UIWindow *)w { said(@"setWindow:"); self.beside = w; })

DP_CASE(fw_board_plain, device) { whatTheBoardDid(c, "fw.board.plain"); }
DP_CASE(fw_board_own, device) { whatTheBoardDid(c, "fw.board.own"); }
DP_CASE(fw_board_unshown, device) { whatTheBoardDid(c, "fw.board.unshown"); }
DP_CASE(fw_board_held, device) { whatTheBoardDid(c, "fw.board.held"); }
DP_CASE(fw_board_beside, device) { whatTheBoardDid(c, "fw.board.beside"); }
DP_CASE(fw_board_given, device) { whatTheBoardDid(c, "fw.board.given"); }
DP_CASE(fw_board_none, device) { whatTheBoardDid(c, "fw.board.none"); }
DP_CASE(fw_board_dropped, device) { whatTheBoardDid(c, "fw.board.dropped"); }
DP_CASE(fw_board_unkeyed, device) { whatTheBoardDid(c, "fw.board.unkeyed"); }
DP_CASE(fw_board_both, device) { whatTheBoardDid(c, "fw.board.both"); }
DP_CASE(fw_board_asked, device) { whatTheBoardDid(c, "fw.board.asked"); }
DP_CASE(fw_board_told, device) { whatTheBoardDid(c, "fw.board.told"); }

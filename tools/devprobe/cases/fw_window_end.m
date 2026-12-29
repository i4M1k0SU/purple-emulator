// What goes, and when, with a window the program made, showed and lets go of
// (device). A library of the era took its panel down that way: it released the
// window, and the controller of the view in it after that.
//   fw.window.end.root        the window's root controller, which only the
//                             window holds
//   fw.window.end.view        a controller whose view was added to the window,
//                             let go of by the program after the window
//   fw.window.end.view.first  ...and before it
//   fw.window.end.plain       a plain view added to the window
//   fw.window.end.not-key     the window shown with -setHidden:, never key
//   fw.window.end.hidden      hidden before it is let go of
//   fw.window.end.unshown     never shown
//   fw.window.end.own         a window of a class of the program's own
//   fw.window.end.kept        the view of the window kept by the program
//   fw.window.end.root.held   the root controller kept by the program
//   fw.window.end.view.held   ...and the one whose view was added
//   fw.window.end.root.hidden.held, fw.window.end.view.hidden.held
//                             those two, with the window hidden first
//   fw.window.end.presents    a controller presented on the root one, full screen
//   fw.window.end.drawn       let go of in an animation's block, as a panel that
//                             fades out is
//   fw.window.end.listed      the application's windows asked for just before,
//                             so that a list of them had it too
// "told" is what happened in order: the controller's messages, the -dealloc of
// each and, between bars, where the program was: "window|" once it has let go of
// the window, "controller|" of the controller, "pool|" with its pool drained and
// "later|" 0.4 s on. "weak" names what a weak variable still answered at the
// end, "windows" the application's windows before, with and after it.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableString *s_told;

static void fwEndSay(NSString *what) { [s_told appendFormat:@"%@%@", s_told.length ? @" " : @"", what]; }

@interface FWEndController : UIViewController
@end
@implementation FWEndController
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    fwEndSay(@"willGo");
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    fwEndSay(@"gone");
}
- (void)dealloc {
    fwEndSay(@"-controller");
}
@end

@interface FWEndView : UIView
@end
@implementation FWEndView
- (void)dealloc {
    fwEndSay(@"-view");
}
@end

@interface FWEndWindow : UIWindow
@end
@implementation FWEndWindow
- (void)dealloc {
    fwEndSay(@"-window");
}
@end

// What the program holds between the steps of a question.
static UIWindow *s_window;
static FWEndController *s_controller;
static FWEndView *s_kept;
static __weak UIWindow *s_weak_window;
static __weak FWEndController *s_weak_controller;
static __weak FWEndView *s_weak_view;
static NSUInteger s_before, s_with;

// The list holds the windows for as long as its pool does.
static NSUInteger fwEndWindows(void) {
    @autoreleasepool {
        return [UIApplication sharedApplication].windows.count;
    }
}

static void fwEndShow(NSString *how) {
    s_told = [NSMutableString new];
    s_before = fwEndWindows();
    @autoreleasepool {
        Class kind = [how isEqual:@"own"] ? [FWEndWindow class] : [UIWindow class];
        UIWindow *w = [[kind alloc] initWithFrame:[UIScreen mainScreen].bounds];
        FWEndView *v = [[FWEndView alloc] initWithFrame:w.bounds];
        v.backgroundColor = [UIColor blueColor];
        if ([how isEqual:@"plain"] || [how isEqual:@"kept"]) {
            [w addSubview:v];
            if ([how isEqual:@"kept"]) s_kept = v;
        } else {
            FWEndController *vc = [FWEndController new];
            vc.view = v;
            s_weak_controller = vc;
            if ([how hasPrefix:@"view"]) [w addSubview:v];
            else w.rootViewController = vc;
            if ([how hasPrefix:@"view"] || [how hasSuffix:@"held"]) s_controller = vc;
        }
        if ([how isEqual:@"not-key"]) w.hidden = NO;
        else if (![how isEqual:@"unshown"]) [w makeKeyAndVisible];
        if ([how isEqual:@"presents"])
            [w.rootViewController presentViewController:[FWEndController new] animated:NO completion:nil];
        s_weak_window = w;
        s_weak_view = v;
        s_window = w;
    }
}

static void fwEndLetGo(NSString *how) {
    if ([how isEqual:@"listed"]) (void)fwEndWindows();
    [s_told setString:@""];
    @autoreleasepool {
        if ([how isEqual:@"view.first"]) {
            s_controller = nil;
            fwEndSay(@"controller|");
        }
        if ([how rangeOfString:@"hidden"].length) {
            s_window.hidden = YES;
            fwEndSay(@"hidden|");
        }
        if ([how isEqual:@"drawn"]) {
            UIWindow *w = s_window;
            [UIView animateWithDuration:0.2 animations:^{ w.alpha = 0; } completion:^(BOOL done) { fwEndSay(@"faded|"); }];
        }
        s_window = nil;
        fwEndSay(@"window|");
        if ([how isEqual:@"view"]) {
            s_controller = nil;
            fwEndSay(@"controller|");
        }
    }
    fwEndSay(@"pool|");
}

static void fwEndTell(DPCase *c, NSString *how) {
    fwEndSay(@"later|");
    NSMutableArray *weak = [NSMutableArray new];
    @autoreleasepool {
        if (s_weak_window) [weak addObject:@"window"];
        if (s_weak_controller) [weak addObject:@"controller"];
        if (s_weak_view) [weak addObject:@"view"];
    }
    NSString *windows = [NSString stringWithFormat:@"%lu %lu %lu", (unsigned long)s_before, (unsigned long)s_with,
                                                   (unsigned long)fwEndWindows()];
    DPReport(c, [[@"fw.window.end." stringByAppendingString:how] UTF8String], YES, nil,
             DPJObject(@"told", DPJStr(s_told), @"weak", DPJStr([weak componentsJoinedByString:@" "]), @"windows",
                       DPJStr(windows), nil));
    s_kept = nil;
    s_controller = nil;
}

DP_CASE(fw_window_end, device) {
    NSArray *ways = @[ @"root", @"view", @"view.first", @"plain", @"not-key", @"hidden", @"unshown", @"own", @"kept",
                       @"root.held", @"view.held", @"root.hidden.held", @"view.hidden.held", @"presents", @"drawn",
                       @"listed" ];
    [ways enumerateObjectsUsingBlock:^(NSString *how, NSUInteger i, BOOL *stop) {
        DPAfter(c, 1.4 * i, ^{ fwEndShow(how); });
        DPAfter(c, 1.4 * i + 0.6, ^{ s_with = fwEndWindows(); });
        DPAfter(c, 1.4 * i + 0.8, ^{ fwEndLetGo(how); });
        DPAfter(c, 1.4 * i + 1.2, ^{ fwEndTell(c, how); });
    }];
}

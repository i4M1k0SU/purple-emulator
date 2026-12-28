// What reaches an app between the return of its
// -application:didFinishLaunchingWithOptions: and
// UIApplicationDidBecomeActiveNotification, and in what order (device: the
// moments are the system's own). A game makes its first state in the first
// tick of a timer it starts from -viewDidLoad and uses that state in
// -applicationDidBecomeActive:, so whichever comes first decides whether it
// starts at all.
//
// The launch case arms them -- a window of its own with a view that says its
// layout and its drawing, timers that are due when the launch returns and one
// that is not, a display link, a block on the main queue, performs, a
// run-loop block -- and fw_launch_order reports the list once the app is up.
// Lines fw.launch.<what>.

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *launchEvents;
static NSMutableDictionary *launchCounts;
static CFTimeInterval launchStart;
static UIWindow *launchWindow;
static NSMutableArray *launchTickers;

// Each event the first three times it comes, with the milliseconds since the
// launch case began.
static void say(NSString *what) {
    const NSUInteger n = [launchCounts[what] unsignedIntegerValue] + 1;
    launchCounts[what] = @(n);
    if (n > 3 || launchEvents.count >= 80) return;
    [launchEvents addObject:[NSString stringWithFormat:@"%@%@ +%.0f", what, n > 1 ? [NSString stringWithFormat:@".%lu", (unsigned long)n] : @"",
                                                       (CACurrentMediaTime() - launchStart) * 1000]];
}

@interface DPLaunchView : UIView
@end
@implementation DPLaunchView
- (void)layoutSubviews {
    [super layoutSubviews];
    say(@"layoutSubviews");
}
- (void)drawRect:(CGRect)r {
    say(@"drawRect");
}
@end

@interface DPLaunchController : UIViewController
@end
@implementation DPLaunchController
- (void)loadView {
    self.view = [[DPLaunchView alloc] initWithFrame:[UIScreen mainScreen].bounds];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    say(@"viewDidLoad");
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    say(@"viewWillAppear");
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    say(@"viewDidAppear");
}
@end

@interface DPLaunchTicker : NSObject
@end
@implementation DPLaunchTicker
- (void)fire:(NSTimer *)t {
    say(t.userInfo);
}
- (void)tick:(CADisplayLink *)link {
    say(@"CADisplayLink");
}
- (void)note:(NSString *)what {
    say(what);
}
- (void)posted:(NSNotification *)n {
    say([n.name stringByReplacingOccurrencesOfString:@"UIApplication" withString:@""]);
}
@end

DP_LAUNCH_CASE(fw_launch_order_armed, device) {
    launchEvents = [NSMutableArray array];
    launchCounts = [NSMutableDictionary dictionary];
    launchTickers = [NSMutableArray array];
    launchStart = CACurrentMediaTime();
    DPLaunchTicker *t = [DPLaunchTicker new];
    for (NSString *name in @[ UIApplicationDidFinishLaunchingNotification, UIApplicationDidBecomeActiveNotification,
                              UIApplicationWillEnterForegroundNotification, UIWindowDidBecomeKeyNotification ])
        [[NSNotificationCenter defaultCenter] addObserver:t selector:@selector(posted:) name:name object:nil];

    launchWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    launchWindow.rootViewController = [DPLaunchController new];
    [launchWindow makeKeyAndVisible];

    [launchTickers addObject:[NSTimer scheduledTimerWithTimeInterval:1 / 60.0 target:t selector:@selector(fire:)
                                                            userInfo:@"NSTimer:1/60, due" repeats:YES]];
    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:t selector:@selector(tick:)];
    [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:(__bridge NSString *)kCFRunLoopCommonModes];
    [launchTickers addObject:link];
    // What a game loads in its launch takes longer than a sixtieth.
    const CFTimeInterval until = CACurrentMediaTime() + 0.1;
    while (CACurrentMediaTime() < until) {}
    [launchTickers addObject:[NSTimer scheduledTimerWithTimeInterval:1 / 60.0 target:t selector:@selector(fire:)
                                                            userInfo:@"NSTimer:1/60, not due" repeats:YES]];
    [launchTickers addObject:[NSTimer scheduledTimerWithTimeInterval:0 target:t selector:@selector(fire:)
                                                            userInfo:@"NSTimer:0" repeats:NO]];
    [t performSelector:@selector(note:) withObject:@"performSelector:afterDelay:0" afterDelay:0];
    [t performSelectorOnMainThread:@selector(note:) withObject:@"performSelectorOnMainThread" waitUntilDone:NO];
    dispatch_async(dispatch_get_main_queue(), ^{ say(@"dispatch_async"); });
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ say(@"CFRunLoopPerformBlock"); });
    // The first turn's own moments: before its timers, before its sources,
    // before it waits.
    CFRunLoopObserverRef seen = CFRunLoopObserverCreateWithHandler(
        NULL, kCFRunLoopAllActivities, true, 0, ^(CFRunLoopObserverRef o, CFRunLoopActivity a) {
            say(a == kCFRunLoopEntry           ? @"loop:entry"
                : a == kCFRunLoopBeforeTimers  ? @"loop:beforeTimers"
                : a == kCFRunLoopBeforeSources ? @"loop:beforeSources"
                : a == kCFRunLoopBeforeWaiting ? @"loop:beforeWaiting"
                : a == kCFRunLoopAfterWaiting  ? @"loop:afterWaiting"
                                               : @"loop:exit");
        });
    CFRunLoopAddObserver(CFRunLoopGetMain(), seen, kCFRunLoopCommonModes);
    [launchTickers addObject:CFBridgingRelease(seen)];
    [launchTickers addObject:t];
    say(@"armed");
}

DP_CASE(fw_launch_order, device) {
    if (!launchEvents) {
        DPSkip(c, "fw.launch.order", "nothing was armed at the launch");
        return;
    }
    for (id one in launchTickers) {
        if ([one isKindOfClass:[NSTimer class]] || [one isKindOfClass:[CADisplayLink class]]) [one invalidate];
        else if ([one isKindOfClass:[DPLaunchTicker class]]) [[NSNotificationCenter defaultCenter] removeObserver:one];
        else CFRunLoopRemoveObserver(CFRunLoopGetMain(), (__bridge CFRunLoopObserverRef)one, kCFRunLoopCommonModes);
    }
    [launchTickers removeAllObjects];
    launchWindow.hidden = YES;
    launchWindow = nil;
    NSUInteger active = NSNotFound;
    for (NSUInteger i = 0; i < launchEvents.count && active == NSNotFound; i++)
        if ([launchEvents[i] hasPrefix:@"DidBecomeActiveNotification"]) active = i;
    NSMutableArray *ahead = [NSMutableArray array];
    for (NSUInteger i = 0; i < launchEvents.count && i < active; i++)
        [ahead addObject:[launchEvents[i] componentsSeparatedByString:@" +"].firstObject];
    DPReport(c, "fw.launch.order", active != NSNotFound, nil,
             DPJObject(@"beforeDidBecomeActive", FWJStrs(ahead), @"events", FWJStrs(launchEvents), nil));
    launchEvents = nil;
}

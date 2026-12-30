// What UIKit says to an application of the app's own where the delegate has no
// method for it (device). An app of iPhone OS 2 could be a UIApplication that hears
// of its launch itself, with a delegate in its main nib that is a bare NSObject.
//
//   fw.application.plain    the application has the older method of the launch, and
//                           every other a delegate may have
//   fw.application.options  ...and those of the launch with options too
//   fw.application.both     the delegate has the older method as well
//   fw.application.order    what the delegate hears against an observer of the
//                           notifications from before the launch, there and as the app is
//                           left and opened again, which whoever runs it does by hand,
//                           and as memory runs short
//
// Each is a launch of its own, asked for by Documents/devprobe-only: the class of
// the application is chosen before there is a URL to read (src/main.m).

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "devprobe.h"
#import "runner.h"

static NSMutableArray *heard;

static void hears(NSString *who, SEL sel) {
    if (!heard) heard = [NSMutableArray new];
    [heard addObject:[NSString stringWithFormat:@"%@ %@", who, NSStringFromSelector(sel)]];
}

#define HEARS(sig) -(void)sig { hears([self isKindOfClass:[UIApplication class]] ? @"app" : @"delegate", _cmd); }

@interface FWHearingApplication : UIApplication
@end
@implementation FWHearingApplication
HEARS(applicationDidFinishLaunching:(UIApplication *)app)
HEARS(applicationDidBecomeActive:(UIApplication *)app)
HEARS(applicationWillResignActive:(UIApplication *)app)
HEARS(applicationDidEnterBackground:(UIApplication *)app)
HEARS(applicationWillEnterForeground:(UIApplication *)app)
HEARS(applicationWillTerminate:(UIApplication *)app)
HEARS(applicationDidReceiveMemoryWarning:(UIApplication *)app)
HEARS(application:(UIApplication *)app willChangeStatusBarOrientation:(UIInterfaceOrientation)to duration:(NSTimeInterval)t)
HEARS(application:(UIApplication *)app didChangeStatusBarOrientation:(UIInterfaceOrientation)from)
HEARS(application:(UIApplication *)app willChangeStatusBarFrame:(CGRect)to)
HEARS(application:(UIApplication *)app didChangeStatusBarFrame:(CGRect)from)
@end

@interface DPApplication_fw_application_plain : FWHearingApplication
@end
@implementation DPApplication_fw_application_plain
@end

@interface DPApplication_fw_application_options : FWHearingApplication
@end
@implementation DPApplication_fw_application_options
- (BOOL)application:(UIApplication *)app willFinishLaunchingWithOptions:(NSDictionary *)options {
    hears(@"app", _cmd);
    return YES;
}
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    hears(@"app", _cmd);
    return YES;
}
@end

@interface DPApplication_fw_application_both : FWHearingApplication
@end
@implementation DPApplication_fw_application_both
@end
@interface DPDelegate_fw_application_both : NSObject
@end
@implementation DPDelegate_fw_application_both
HEARS(applicationDidFinishLaunching:(UIApplication *)app)
@end

// Observes from its -init, which is before UIKit has a delegate to tell.
@interface DPApplication_fw_application_order : UIApplication
@end
@implementation DPApplication_fw_application_order
- (instancetype)init {
    if ((self = [super init])) {
        static NSMutableArray *held;
        held = [NSMutableArray new];
        heard = [NSMutableArray new];
        for (NSString *name in @[UIApplicationDidFinishLaunchingNotification, UIApplicationDidBecomeActiveNotification,
                                 UIApplicationWillResignActiveNotification, UIApplicationDidEnterBackgroundNotification,
                                 UIApplicationWillEnterForegroundNotification, UIApplicationDidReceiveMemoryWarningNotification,
                                 UIApplicationSignificantTimeChangeNotification,
                                 UIApplicationWillChangeStatusBarOrientationNotification, UIApplicationDidChangeStatusBarOrientationNotification,
                                 UIApplicationWillChangeStatusBarFrameNotification, UIApplicationDidChangeStatusBarFrameNotification])
            [held addObject:[[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
                NSString *const told = [n.userInfo.allValues.firstObject description] ?: @"";
                [heard addObject:[NSString stringWithFormat:@"notification %@ %@", name, [name rangeOfString:@"Bar"].length ? told : @""]];
            }]];
    }
    return self;
}
@end
@interface DPDelegate_fw_application_order : NSObject
@end
@implementation DPDelegate_fw_application_order
HEARS(applicationDidFinishLaunching:(UIApplication *)app)
HEARS(applicationDidBecomeActive:(UIApplication *)app)
HEARS(applicationWillResignActive:(UIApplication *)app)
HEARS(applicationDidEnterBackground:(UIApplication *)app)
HEARS(applicationWillEnterForeground:(UIApplication *)app)
HEARS(applicationDidReceiveMemoryWarning:(UIApplication *)app)
HEARS(applicationSignificantTimeChange:(UIApplication *)app)
- (void)application:(UIApplication *)app willChangeStatusBarOrientation:(UIInterfaceOrientation)to duration:(NSTimeInterval)t {
    [heard addObject:[NSString stringWithFormat:@"delegate willChangeStatusBarOrientation: %d", (int)to]];
}
- (void)application:(UIApplication *)app didChangeStatusBarOrientation:(UIInterfaceOrientation)from {
    [heard addObject:[NSString stringWithFormat:@"delegate didChangeStatusBarOrientation: %d", (int)from]];
}
- (void)application:(UIApplication *)app willChangeStatusBarFrame:(CGRect)to {
    [heard addObject:[NSString stringWithFormat:@"delegate willChangeStatusBarFrame: %@ at %@", NSStringFromCGRect(to), NSStringFromCGRect(app.statusBarFrame)]];
}
- (void)application:(UIApplication *)app didChangeStatusBarFrame:(CGRect)from {
    [heard addObject:[NSString stringWithFormat:@"delegate didChangeStatusBarFrame: %@ at %@", NSStringFromCGRect(from), NSStringFromCGRect(app.statusBarFrame)]];
}
@end

static void whatWasHeard(DPCase *c, NSString *name) {
    if (![DPAskedFor() isEqual:[NSStringFromClass([UIApplication sharedApplication].class)
                                   stringByReplacingOccurrencesOfString:@"DPApplication_" withString:@""]]) {
        DPSkip(c, name.UTF8String, "asked for by name in a launch of its own");
        return;
    }
    __block NSUInteger from = 0;
    void (^says)(NSString *) = ^(NSString *when) {
        NSArray *now = [heard subarrayWithRange:NSMakeRange(from, heard.count - from)] ?: @[];
        from = heard.count;
        DPReport(c, [name stringByAppendingString:when].UTF8String, YES, nil, DPJStr([now componentsJoinedByString:@"; "]));
    };
    id delegate = [UIApplication sharedApplication].delegate;
    DPReport(c, [name stringByAppendingString:@".delegate"].UTF8String, YES, nil, DPJStr(NSStringFromClass([delegate class])));
    DPAfter(c, 1, ^{ says(@".launch"); });
    DPAfter(c, 1.5, ^{
        SEL const warn = NSSelectorFromString(@"_performMemoryWarning");
        UIApplication *const app = [UIApplication sharedApplication];
        if ([app respondsToSelector:warn]) ((void (*)(id, SEL))objc_msgSend)(app, warn);
    });
    DPAfter(c, 2.5, ^{ says(@".memory"); });
    DPAfter(c, 3, ^{ [[UIDevice currentDevice] setValue:@3 forKey:@"orientation"]; });
    DPAfter(c, 5, ^{ says(@".turned"); });
}

DP_CASE(fw_application_plain, device) { whatWasHeard(c, @"fw.application.plain"); }
DP_CASE(fw_application_options, device) { whatWasHeard(c, @"fw.application.options"); }
DP_CASE(fw_application_both, device) { whatWasHeard(c, @"fw.application.both"); }
DP_CASE(fw_application_order, device) {
    if (![DPAskedFor() isEqual:@"fw_application_order"]) {
        DPSkip(c, "fw.application.order", "asked for by name in a launch of its own");
        return;
    }
    UIApplication *const app = [UIApplication sharedApplication];
    void (^says)(NSString *) = ^(NSString *what) {
        DPReport(c, [@"fw.application.order" stringByAppendingString:what].UTF8String, YES, nil, DPJStr([heard componentsJoinedByString:@"; "]));
        [heard removeAllObjects];
    };
    DPAfter(c, 0.5, ^{ says(@".launch"); });
    DPAfter(c, 3.5, ^{
        SEL const warn = NSSelectorFromString(@"_performMemoryWarning");
        if ([app respondsToSelector:warn]) ((void (*)(id, SEL))objc_msgSend)(app, warn);
    });
    // Left as by the home button, and opened again from outside within the next seconds.
    DPAfter(c, 4, ^{
        says(@".memory");
        SEL const leave = NSSelectorFromString(@"suspend");
        if ([app respondsToSelector:leave]) ((void (*)(id, SEL))objc_msgSend)(app, leave);
    });
    DPAfter(c, 13, ^{
        says(@".left");
    });
}

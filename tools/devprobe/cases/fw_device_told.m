// What the device's own orientation does as an app sets it, which is how one turned itself
// without the device being turned: by the method every UIDevice has had, or by its key.
//
//   fw.device.told.<what is done>
//
// Each answer lists what was heard, in order, with "returned" where the call that set it came
// back. The application is the case's own (src/main.m), so it runs in a launch of its own.
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import "fw_common.h"
#import "runner.h"

static NSMutableArray *told;
static UIWindow *window;
static UIInterfaceOrientationMask allows = UIInterfaceOrientationMaskAllButUpsideDown;

static void say(NSString *what) {
    [told addObject:[NSString stringWithFormat:@"%@ (device %d, bar %d)", what, (int)[UIDevice currentDevice].orientation,
                     (int)[UIApplication sharedApplication].statusBarOrientation]];
}

@interface FWToldRoot : UIViewController
@end
@implementation FWToldRoot
- (BOOL)shouldAutorotate { return YES; }
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)to { return (allows >> to) & 1; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return allows; }
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)to duration:(NSTimeInterval)t {
    say([NSString stringWithFormat:@"willRotate %d", (int)to]);
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)from {
    say([NSString stringWithFormat:@"didRotate %d", (int)from]);
}
@end

@interface DPApplication_fw_device_told : UIApplication
@end
@implementation DPApplication_fw_device_told
@end
@interface DPDelegate_fw_device_told : NSObject
@end
@implementation DPDelegate_fw_device_told
- (void)applicationDidFinishLaunching:(UIApplication *)app {
    window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    window.rootViewController = [FWToldRoot new];
    [window makeKeyAndVisible];
}
@end

static void byKey(int to) { [[UIDevice currentDevice] setValue:@(to) forKey:@"orientation"]; }
static void byMethod(int to) {
    ((void (*)(id, SEL, NSInteger))objc_msgSend)([UIDevice currentDevice], NSSelectorFromString(@"setOrientation:"), to);
}

// As one whose compiler knew no such method wrote it.
static void byPerforming(int to) {
    ((void (*)(id, SEL, SEL, void *))objc_msgSend)([UIDevice currentDevice], @selector(performSelector:withObject:),
                                                  NSSelectorFromString(@"setOrientation:"), (void *)(intptr_t)to);
}
static void byInvoking(int to) {
    SEL const sets = NSSelectorFromString(@"setOrientation:");
    if (![[UIDevice currentDevice] respondsToSelector:sets]) { say(@"no such method"); return; }
    NSInvocation *sent = [NSInvocation invocationWithMethodSignature:[UIDevice instanceMethodSignatureForSelector:sets]];
    sent.selector = sets;
    sent.target = [UIDevice currentDevice];
    [sent setArgument:&to atIndex:2];
    [sent invoke];
}

static void each(DPCase *c, NSArray *steps, NSUInteger i, void (^next)(void)) {
    if (i >= steps.count) { next(); return; }
    told = [NSMutableArray new];
    ((void (^)(void))steps[i][1])();
    say(@"returned");
    DPAfter(c, 1.2, ^{
        say(@"later");
        DPReport(c, [@"fw.device.told." stringByAppendingString:steps[i][0]].UTF8String, YES, nil,
                 DPJStr([told componentsJoinedByString:@"; "]));
        each(c, steps, i + 1, next);
    });
}

DP_CASE(fw_device_told, device) {
    if (![DPAskedFor() isEqual:@"fw_device_told"]) {
        DPSkip(c, "fw.device.told", "asked for by name in a launch of its own");
        return;
    }
    static UIWindow *probes;
    probes = [UIApplication sharedApplication].keyWindow;
    probes.hidden = YES;
    [window makeKeyWindow];
    id const heard = [[NSNotificationCenter defaultCenter] addObserverForName:UIDeviceOrientationDidChangeNotification
        object:nil queue:nil usingBlock:^(NSNotification *n) { say(@"notification"); }];
    each(c, @[
        @[@"key 3", ^{ byKey(3); }],
        @[@"key 3 again", ^{ byKey(3); }],
        @[@"key 0, then 3", ^{ byKey(0); say(@"between"); byKey(3); }],
        @[@"method 4", ^{ byMethod(4); }],
        @[@"method 1", ^{ byMethod(1); }],
        @[@"key 2, which it does not turn to", ^{ byKey(2); }],
        @[@"key 5, lying flat", ^{ byKey(5); }],
        @[@"key 1", ^{ byKey(1); }],
        @[@"key 3, refused", ^{ allows = UIInterfaceOrientationMaskPortrait; byKey(3); }],
        @[@"allowed since, and asked again", ^{
            allows = UIInterfaceOrientationMaskAllButUpsideDown;
            [UIViewController attemptRotationToDeviceOrientation];
        }],
        @[@"refused since, and asked again", ^{
            allows = UIInterfaceOrientationMaskPortrait;
            [UIViewController attemptRotationToDeviceOrientation];
        }],
        @[@"key 1, with portrait alone", ^{ byKey(1); }],
        @[@"performed 4", ^{ allows = UIInterfaceOrientationMaskAllButUpsideDown; byPerforming(4); }],
        @[@"invoked 3", ^{ byInvoking(3); }],
        @[@"invoked 1", ^{ byInvoking(1); }],
    ], 0, ^{
        [[NSNotificationCenter defaultCenter] removeObserver:heard];
        probes.hidden = NO;
        [probes makeKeyWindow];
        window.hidden = YES;
        window.rootViewController = nil;
    });
}

// Whether an object of the program's own goes when what held it does: a
// container the program made and let go of, one a framework answered with, a
// notification, a plain view its parent, a controller in a stack.
//
// On a device the holder's end is the held object's, and programs rely on it:
// music stops, timers are invalidated and observers are taken off in a
// -dealloc. Purple Emulator names every object of a framework's to the program
// through a table, and what the table keeps keeps what it holds.
//
// Each question makes one object of the program's own (below UIResponder, so
// that it is made in place: see ownership.m), gives it to a holder and lets go
// of both. Lines fw.holders.<holder>: when the held object went.

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "devprobe.h"
#import "fw_common.h"

static NSString *s_stage;  // where the case is

@interface FWHeldNote : NSObject {
   @public
    NSString *went;  // where the case was when it went
}
@end
@implementation FWHeldNote
@end

@protocol FWHeldKind <NSObject>
@property (nonatomic, strong) FWHeldNote *note;
@end

#define FWHELD(name, super) \
    @interface name : super <FWHeldKind> \
    @end \
    @implementation name \
    @synthesize note; \
    -(void)dealloc { note->went = s_stage; } \
    @end
FWHELD(FWHeld, UIResponder)
FWHELD(FWHeldView, UIView)
FWHELD(FWHeldController, UIViewController)

@interface FWHeldEar : UIResponder
@end
@implementation FWHeldEar
- (void)heard:(NSNotification *)n {
}
- (void)fired:(NSTimer *)t {
}
- (void)takes:(id)a {
}
@end

// `hold` is given the held object and answers what is to be let go of, or nil.
typedef id (^FWHold)(id held);

static void FWHolder(DPCase *c, NSMutableArray *asked, Class kind, NSString *name, FWHold hold) {
    FWHeldNote *note = [[FWHeldNote alloc] init];
    @try {
        @autoreleasepool {
            s_stage = @"before it was let go of";
            __attribute__((objc_precise_lifetime)) id held = [[kind alloc] init];
            ((id<FWHeldKind>)held).note = note;
            __attribute__((objc_precise_lifetime)) id holder = hold(held);
            held = nil;
            s_stage = @"with its holder";
            holder = nil;
            s_stage = @"at the pool";
        }
    } @catch (NSException *e) {
        note->went = [@"raised " stringByAppendingString:e.name];
    }
    s_stage = @"later";
    [asked addObject:@[ name, note ]];
}

DP_CASE(fw_holders_end, behaviour) {
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    NSMutableArray *asked = [NSMutableArray array];
    Class const plain = [FWHeld class], view = [FWHeldView class], controller = [FWHeldController class];
    NSNotificationCenter *centre = [NSNotificationCenter defaultCenter];
    static FWHeldEar *ear;
    ear = [[FWHeldEar alloc] init];
    [centre addObserver:ear selector:@selector(heard:) name:@"FWHolders" object:nil];

    FWHolder(c, asked, plain, @"nothing", ^id(id o) { return nil; });
    // Containers the program made.
    FWHolder(c, asked, plain, @"array", ^id(id o) { return [[NSArray alloc] initWithObjects:o, nil]; });
    FWHolder(c, asked, plain, @"array.convenience", ^id(id o) { return [NSArray arrayWithObject:o]; });
    FWHolder(c, asked, plain, @"mutable-array", ^id(id o) {
        NSMutableArray *a = [[NSMutableArray alloc] init];
        [a addObject:o];
        return a;
    });
    FWHolder(c, asked, plain, @"dictionary", ^id(id o) {
        return [[NSDictionary alloc] initWithObjectsAndKeys:o, @"key", nil];
    });
    FWHolder(c, asked, plain, @"mutable-dictionary", ^id(id o) {
        NSMutableDictionary *d = [[NSMutableDictionary alloc] init];
        [d setObject:o forKey:@"key"];
        return d;
    });
    FWHolder(c, asked, plain, @"set", ^id(id o) { return [[NSSet alloc] initWithObjects:o, nil]; });
    FWHolder(c, asked, plain, @"cfarray", ^id(id o) {
        CFMutableArrayRef a = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        CFArrayAppendValue(a, (__bridge const void *)o);
        return CFBridgingRelease(a);
    });
    FWHolder(c, asked, plain, @"nested", ^id(id o) {
        return [[NSArray alloc] initWithObjects:[NSDictionary dictionaryWithObject:o forKey:@"key"], nil];
    });
    // What Foundation makes of a container.
    FWHolder(c, asked, plain, @"array.copy", ^id(id o) {
        NSMutableArray *a = [[NSMutableArray alloc] initWithObjects:o, nil];
        NSArray *b = [a copy];
        [a removeAllObjects];
        return b;
    });
    FWHolder(c, asked, plain, @"enumerator", ^id(id o) {
        NSArray *a = [[NSArray alloc] initWithObjects:o, nil];
        for (id one in [a reverseObjectEnumerator]) (void)one;
        return a;
    });
    FWHolder(c, asked, plain, @"all-values", ^id(id o) {
        NSDictionary *d = [[NSDictionary alloc] initWithObjectsAndKeys:o, @"key", nil];
        (void)[[d allValues] count];
        return d;
    });
    FWHolder(c, asked, plain, @"filtered", ^id(id o) {
        NSArray *a = [[NSArray alloc] initWithObjects:o, nil];
        return [a sortedArrayUsingComparator:^NSComparisonResult(id x, id y) { return NSOrderedSame; }];
    });
    // What Foundation hands a method of the program's.
    FWHolder(c, asked, plain, @"notification.object", ^id(id o) {
        [centre postNotificationName:@"FWHolders" object:o];
        return nil;
    });
    FWHolder(c, asked, plain, @"notification.user-info", ^id(id o) {
        [centre postNotificationName:@"FWHolders" object:nil userInfo:[NSDictionary dictionaryWithObject:o forKey:@"key"]];
        return nil;
    });
    FWHolder(c, asked, plain, @"timer.user-info", ^id(id o) {
        NSTimer *t = [NSTimer scheduledTimerWithTimeInterval:60 target:ear selector:@selector(fired:) userInfo:o repeats:NO];
        [t fire];
        return nil;
    });
    FWHolder(c, asked, plain, @"invocation", ^id(id o) {
        NSInvocation *i = [NSInvocation invocationWithMethodSignature:[ear methodSignatureForSelector:@selector(takes:)]];
        i.target = ear;
        i.selector = @selector(takes:);
        [i setArgument:&o atIndex:2];
        [i retainArguments];
        [i invoke];
        return i;
    });
    // Views and controllers of UIKit's.
    FWHolder(c, asked, view, @"view", ^id(id o) {
        UIView *p = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 40, 40)];
        [p addSubview:o];
        return p;
    });
    FWHolder(c, asked, view, @"view.shown", ^id(id o) {
        UIView *p = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 40, 40)];
        [p addSubview:o];
        [window addSubview:p];
        [p removeFromSuperview];
        return p;
    });
    FWHolder(c, asked, view, @"view.subviews", ^id(id o) {
        [window addSubview:o];
        (void)[window.subviews count];
        [o removeFromSuperview];
        return nil;
    });
    FWHolder(c, asked, controller, @"navigation", ^id(id o) {
        return [[UINavigationController alloc] initWithRootViewController:o];
    });
    FWHolder(c, asked, controller, @"navigation.popped", ^id(id o) {
        static UINavigationController *n;
        n = [[UINavigationController alloc] initWithRootViewController:[[UIViewController alloc] init]];
        [n pushViewController:o animated:NO];
        (void)[n.viewControllers count];
        (void)[[n popViewControllerAnimated:NO] isViewLoaded];
        return nil;
    });
    FWHolder(c, asked, controller, @"navigation.replaced", ^id(id o) {
        static UINavigationController *n;
        n = [[UINavigationController alloc] initWithRootViewController:o];
        [n setViewControllers:[NSArray arrayWithObject:[[UIViewController alloc] init]] animated:NO];
        (void)[n.viewControllers count];
        return nil;
    });
    FWHolder(c, asked, controller, @"tab-bar", ^id(id o) {
        UITabBarController *t = [[UITabBarController alloc] init];
        t.viewControllers = [NSArray arrayWithObject:o];
        return t;
    });

    DPAfter(c, 2, ^{
        for (NSArray *one in asked)
            DPReport(c, [@"fw.holders." stringByAppendingString:one[0]].UTF8String, YES, nil,
                     DPJStr(((FWHeldNote *)one[1])->went ?: @"not within two seconds"));
    });
}

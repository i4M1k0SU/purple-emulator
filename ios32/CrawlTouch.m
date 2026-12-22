// See CrawlTouch.h.
//
// Manual reference counting, like everything else in this target: the
// project builds with CLANG_ENABLE_OBJC_ARC = NO.

#import "CrawlTouch.h"

#import <dlfcn.h>
#import <mach/mach_time.h>
#import <objc/message.h>
#import <objc/runtime.h>

// IOKit's digitizer events, which UIKit reads a touch's provenance from. The
// signatures are the ones KIF has called since iOS 9; IOHIDFloat is a double
// on a 64-bit process and AbsoluteTime is eight bytes passed in one register.
typedef struct __IOHIDEvent* IOHIDEventRef;
typedef IOHIDEventRef (*DigitizerEventFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t,
                                          uint32_t, uint32_t, uint32_t, double, double,
                                          double, double, double, Boolean, Boolean,
                                          uint32_t);
typedef IOHIDEventRef (*FingerEventFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t,
                                       uint32_t, double, double, double, double, double,
                                       double, double, double, double, double, Boolean,
                                       Boolean, uint32_t);
typedef void (*AppendEventFn)(IOHIDEventRef, IOHIDEventRef, uint32_t);
typedef void (*SetIntegerFn)(IOHIDEventRef, uint32_t, CFIndex);

enum : uint32_t {
    kTransducerHand = 3,
    kEventRange = 1u << 0,
    kEventTouch = 1u << 1,
    kEventPosition = 1u << 2,
};
// kIOHIDEventFieldDigitizerIsDisplayIntegrated: field 25 of the digitizer
// event type, which is 11.
static const uint32_t kFieldIsDisplayIntegrated = (11u << 16) + 25;

static DigitizerEventFn sHand;
static FingerEventFn sFinger;
static AppendEventFn sAppend;
static SetIntegerFn sSetInteger;

static void loadIOKit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // UIKit has IOKit loaded already; the path is for a process that
        // somehow has not, and is resolved inside the simulator's root.
        void* handle = RTLD_DEFAULT;
        if (!dlsym(handle, "IOHIDEventCreateDigitizerEvent")) {
            handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        }
        if (!handle) return;
        sHand = (DigitizerEventFn)dlsym(handle, "IOHIDEventCreateDigitizerEvent");
        sFinger = (FingerEventFn)dlsym(handle, "IOHIDEventCreateDigitizerFingerEventWithQuality");
        sAppend = (AppendEventFn)dlsym(handle, "IOHIDEventAppendEvent");
        sSetInteger = (SetIntegerFn)dlsym(handle, "IOHIDEventSetIntegerValue");
    });
}

static SEL sel(NSString* name) { return NSSelectorFromString(name); }

// The UITouch setters a real touch needs. The three after them are set when
// they are there and are not worth refusing a touch over.
static NSArray<NSString*>* requiredTouchSetters(void) {
    return @[ @"setWindow:", @"setView:", @"setPhase:", @"setTapCount:",
              @"setTimestamp:", @"_setLocationInWindow:resetPrevious:",
              @"_setHidEvent:" ];
}

static UIEvent* touchesEvent(void) {
    UIApplication* app = UIApplication.sharedApplication;
    if (![app respondsToSelector:sel(@"_touchesEvent")]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(app, sel(@"_touchesEvent"));
}

static IOHIDEventRef hidEvent(CGPoint p, UITouchPhase phase) {
    const uint64_t now = mach_absolute_time();
    IOHIDEventRef hand = sHand(kCFAllocatorDefault, now, kTransducerHand, 0, 0, kEventTouch,
                               0, 0, 0, 0, 0, 0, false, false, 0);
    sSetInteger(hand, kFieldIsDisplayIntegrated, 1);
    const uint32_t mask =
        phase == UITouchPhaseMoved ? kEventPosition : (kEventRange | kEventTouch);
    const Boolean touching = phase != UITouchPhaseEnded && phase != UITouchPhaseCancelled;
    IOHIDEventRef finger = sFinger(kCFAllocatorDefault, now, 1, 2, mask, p.x, p.y, 0, 0, 0,
                                   5.0, 5.0, 1.0, 1.0, 1.0, touching, touching, 0);
    sSetInteger(finger, kFieldIsDisplayIntegrated, 1);
    sAppend(hand, finger, 0);
    CFRelease(finger);
    return hand;
}

static void setObject(id target, NSString* name, id value) {
    ((void (*)(id, SEL, id))objc_msgSend)(target, sel(name), value);
}

static void setInteger(id target, NSString* name, NSInteger value) {
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(target, sel(name), value);
}

static void setBoolIfThere(id target, NSString* name, BOOL value) {
    if (![target respondsToSelector:sel(name)]) return;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(target, sel(name), value);
}

static void stamp(UITouch* touch) {
    ((void (*)(id, SEL, NSTimeInterval))objc_msgSend)(
        touch, sel(@"setTimestamp:"), NSProcessInfo.processInfo.systemUptime);
}

// Where the touch is, said for every phase and not once for the touch: UIKit
// sets it from the HID event of each phase, and the touch is an object the
// guest holds in between. A guest that writes "locationInWindow" on it by
// key in its -touchesBegan:withEvent: (its own point, times its content
// scale) read that point back when the finger lifted, where a device had
// put the finger's there again, and every tap was a drag to twice the point.
// `fresh` is the first phase, which has no place before it.
static void place(UITouch* touch, CGPoint p, BOOL fresh) {
    ((void (*)(id, SEL, CGPoint, BOOL))objc_msgSend)(
        touch, sel(@"_setLocationInWindow:resetPrevious:"), p, fresh);
}

// One phase of the touch, through the application's own event.
static void deliver(UITouch* touch, UITouchPhase phase, CGPoint p) {
    IOHIDEventRef hid = hidEvent(p, phase);
    ((void (*)(id, SEL, IOHIDEventRef))objc_msgSend)(touch, sel(@"_setHidEvent:"), hid);
    UIEvent* event = touchesEvent();
    ((void (*)(id, SEL))objc_msgSend)(event, sel(@"_clearTouches"));
    ((void (*)(id, SEL, IOHIDEventRef))objc_msgSend)(event, sel(@"_setHIDEvent:"), hid);
    ((void (*)(id, SEL, id, BOOL))objc_msgSend)(event, sel(@"_addTouch:forDelayedDelivery:"),
                                               touch, NO);
    @try {
        [UIApplication.sharedApplication sendEvent:event];
    } @catch (NSException* e) {
        // Whatever the guest raised is the guest's to report, and the bridge
        // does; what reaches here came out of UIKit itself, and the crawl is
        // worth more than the launcher going down over it.
        NSLog(@"ios32: crawl: a synthesised touch raised %@: %@", e.name, e.reason);
    }
    CFRelease(hid);
}

// Run as a turn of the run loop rather than as a block on the main queue. A
// guest that answers a touch with a run loop of its own spins it inside
// whatever delivered the touch -- one Facebook button runs
// CFRunLoopRunInMode until its login dialog closes -- and a block on the main
// queue holds the queue for as long as it runs: nothing else queued there ran
// again, the walk included, and two games sat out the
// rest of their crawl as a stall. A device delivers a touch from a run loop
// source, and a run loop inside one still serves the main queue.
static void onRunLoop(NSTimeInterval after, void (^block)(void)) {
    NSTimer* timer = [NSTimer timerWithTimeInterval:after
                                            repeats:NO
                                              block:^(NSTimer* t) { block(); }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}

@implementation Ios32CrawlTouch

+ (NSArray<NSString*>*)missingPieces {
    loadIOKit();
    NSMutableArray<NSString*>* missing = [NSMutableArray array];
    if (!sHand) [missing addObject:@"IOHIDEventCreateDigitizerEvent"];
    if (!sFinger) [missing addObject:@"IOHIDEventCreateDigitizerFingerEventWithQuality"];
    if (!sAppend) [missing addObject:@"IOHIDEventAppendEvent"];
    if (!sSetInteger) [missing addObject:@"IOHIDEventSetIntegerValue"];
    for (NSString* name in requiredTouchSetters()) {
        if (![UITouch instancesRespondToSelector:sel(name)]) {
            [missing addObject:[NSString stringWithFormat:@"-[UITouch %@]", name]];
        }
    }
    UIEvent* event = touchesEvent();
    if (!event) {
        [missing addObject:@"-[UIApplication _touchesEvent]"];
    } else {
        for (NSString* name in @[ @"_clearTouches", @"_setHIDEvent:",
                                  @"_addTouch:forDelayedDelivery:" ]) {
            if (![event respondsToSelector:sel(name)]) {
                [missing addObject:[NSString stringWithFormat:@"-[%s %@]",
                                                              class_getName([event class]),
                                                              name]];
            }
        }
    }
    return missing;
}

+ (BOOL)tapAt:(CGPoint)point
     inWindow:(UIWindow*)window
         hold:(NSTimeInterval)hold
         done:(void (^)(void))done {
    if (!NSThread.isMainThread || !window || [self missingPieces].count) return NO;
    void (^finish)(void) = [[done copy] autorelease];
    [window retain];
    onRunLoop(0, ^{
        [self ios32Press:point inWindow:window hold:hold done:finish];
        [window release];
    });
    return YES;
}

+ (void)ios32Press:(CGPoint)point
          inWindow:(UIWindow*)window
              hold:(NSTimeInterval)hold
              done:(void (^)(void))done {
    // Hit tested here, the way UIKit would for a finger at this point: the
    // touch is delivered to the view under it and the view is part of what
    // the touch says about itself.
    UIView* hit = [window hitTest:point withEvent:nil] ?: window;

    UITouch* touch = [[UITouch alloc] init];
    setObject(touch, @"setWindow:", window);
    setInteger(touch, @"setTapCount:", 1);
    place(touch, point, YES);
    setObject(touch, @"setView:", hit);
    setInteger(touch, @"setPhase:", UITouchPhaseBegan);
    setBoolIfThere(touch, @"_setIsFirstTouchForView:", YES);
    setBoolIfThere(touch, @"setIsTap:", YES);
    if ([touch respondsToSelector:sel(@"setGestureView:")]) {
        setObject(touch, @"setGestureView:", hit);
    }
    stamp(touch);
    deliver(touch, UITouchPhaseBegan, point);

    // Lifted on a later turn of the run loop, never in the same one: a guest
    // that reads its input once a frame does not see a press that began and
    // ended between two of them (a guest's button can ignore four such
    // taps from the simulator tool and take the first one held for 0.25 s).
    //
    // The walk is told before the lift rather than after it, because the
    // lift is where a button's action runs and an action can be a run loop
    // that lasts until something else is pressed.
    void (^finish)(void) = [[done copy] autorelease];
    onRunLoop(hold, ^{
        if (finish) finish();
        place(touch, point, NO);
        setInteger(touch, @"setPhase:", UITouchPhaseEnded);
        stamp(touch);
        deliver(touch, UITouchPhaseEnded, point);
        [touch release];
    });
}

@end

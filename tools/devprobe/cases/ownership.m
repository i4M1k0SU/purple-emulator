// Who keeps an object alive: a dialogue's delegate, an object observing
// itself, a connection's delegate, an object a block on a queue captured.
//
// Each case lets go of its last reference to an object whose -dealloc is
// noted, and says when -dealloc ran: at the release itself, when the
// autorelease pool around the release drained, or only once the main thread
// had turned for a while -- and what the object was told before and after,
// as a list of events in the order they happened.
//
// Each case is asked twice, of two classes with the same methods and ivars
// (ownership_classes.h). One is below NSObject, as an app's own classes
// mostly are: today's clang can see every class from it up to NSObject, so it
// writes the offsets of its ivars into the code as constants, and Purple
// Emulator lays such an instance out the guest's way, behind a stand-in (see
// guestAllocWithZone). The other is below UIResponder, whose @implementation
// no app sees, so its ivars are read through their offset globals as the
// compilers of the era read every class's, and Purple Emulator makes it in
// place, as it makes an app's of that era. The second's names end in
// `.classic`.

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "devprobe.h"

// What says an object was freed, and outlives it.
@interface DPTomb : NSObject
@property (atomic) BOOL dead;
@end

@implementation DPTomb
@end

// An object that notes what it is sent, and its own end; and the same below
// UIResponder. Their methods are in ownership_classes.h.
@interface DPMortal : NSObject <UIAlertViewDelegate, UIActionSheetDelegate,
                                UIPopoverControllerDelegate, NSURLConnectionDataDelegate>
- (instancetype)initWithCase:(DPCase *)c tomb:(DPTomb *)tomb;
@end

@interface DPClassicMortal : UIResponder <UIAlertViewDelegate, UIActionSheetDelegate,
                                          UIPopoverControllerDelegate, NSURLConnectionDataDelegate>
- (instancetype)initWithCase:(DPCase *)c tomb:(DPTomb *)tomb;
@end

// When the object a case has just let go of was freed. atRelease is whether
// it was dead before the pool around the release drained.
static void watchDeath(DPCase *c, DPTomb *t, BOOL atRelease, void (^said)(NSString *when)) {
    if (atRelease) {
        said(@"at release");
        return;
    }
    if (t.dead) {
        said(@"when the pool drained");
        return;
    }
    DPAfter(c, 0.1, ^{
        if (t.dead) {
            said(@"within 0.1 s");
            return;
        }
        DPAfter(c, 1.0, ^{
            if (t.dead) {
                said(@"within 1.1 s");
                return;
            }
            DPAfter(c, 3.0, ^{
                said(t.dead ? @"within 4.1 s" : @"not within 4.1 s");
            });
        });
    });
}

static BOOL noted(DPCase *c, NSString *prefix) {
    for (NSString *e in DPEvents(c))
        if ([e hasPrefix:prefix]) return YES;
    return NO;
}

// A dialogue's delegate as a bare pointer: nil, the delegate it was given, or
// something else. Not through the property, whose result ARC would retain --
// a delegate kept unretained after it was freed would end the app there.
static NSString *delegateNow(id a, uintptr_t given) {
    uintptr_t now = (uintptr_t)((void *(*)(id, SEL))objc_msgSend)(a, @selector(delegate));
    return now == 0 ? @"nil" : now == given ? @"the one given" : @"another";
}

// Shown, dismissed by the app with a button index, and only then its
// delegate let go of. Of either class, cls: the cast is for the compiler
// alone, which then knows which declaration of the initialiser it sends, and
// the object is made by +alloc and the initialiser in the case itself, as
// before, so that no return in between hands it to a pool.
static void alertDelegateReleasedAfterDismissal(DPCase *c, Class cls, const char *name) {
    DPTomb *t = [DPTomb new];
    __block id d = [(DPMortal *)[cls alloc] initWithCase:c tomb:t];
    uintptr_t given = (uintptr_t)(__bridge void *)d;
    UIAlertView *a = [[UIAlertView alloc] initWithTitle:@"devprobe"
                                                message:@"a delegate let go of after the dismissal"
                                               delegate:d
                                      cancelButtonTitle:@"OK"
                                      otherButtonTitles:nil];
    DPNote(c, @"show");
    [a show];
    DPAfter(c, 1.0, ^{
        DPNote(c, [NSString stringWithFormat:@"visible:%d", a.visible]);
        DPNote(c, @"dismiss");
        [a dismissWithClickedButtonIndex:0 animated:NO];
        DPAfter(c, 1.0, ^{
            DPNote(c, [NSString stringWithFormat:@"visible:%d", a.visible]);
            BOOL atRelease;
            @autoreleasepool {
                DPNote(c, @"release");
                d = nil;
                atRelease = t.dead;
            }
            watchDeath(c, t, atRelease, ^(NSString *when) {
                DPReport(c, name, t.dead, nil,
                         DPJObject(@"events", DPJEvents(c), @"dealloc", DPJStr(when),
                                   @"delegateAfter", DPJStr(delegateNow(a, given)), nil));
            });
        });
    });
}

DP_CASE(alert_delegate_released_after_dismissal, behaviour) {
    alertDelegateReleasedAfterDismissal(c, [DPMortal class],
                                        "ownership.UIAlertView.delegate.releasedAfterDismissal");
}

DP_CASE(alert_delegate_released_after_dismissal_classic, behaviour) {
    alertDelegateReleasedAfterDismissal(
        c, [DPClassicMortal class], "ownership.UIAlertView.delegate.releasedAfterDismissal.classic");
}

// Shown, its delegate let go of while it is up, and then dismissed by the
// app with a button index.
static void alertDelegateReleasedWhileUp(DPCase *c, Class cls, const char *name) {
    DPTomb *t = [DPTomb new];
    __block id d = [(DPMortal *)[cls alloc] initWithCase:c tomb:t];
    uintptr_t given = (uintptr_t)(__bridge void *)d;
    UIAlertView *a = [[UIAlertView alloc] initWithTitle:@"devprobe"
                                                message:@"a delegate let go of while the alert is up"
                                               delegate:d
                                      cancelButtonTitle:@"OK"
                                      otherButtonTitles:nil];
    DPNote(c, @"show");
    [a show];
    DPAfter(c, 1.0, ^{
        DPNote(c, [NSString stringWithFormat:@"visible:%d", a.visible]);
        BOOL atRelease;
        @autoreleasepool {
            DPNote(c, @"release");
            d = nil;
            atRelease = t.dead;
        }
        NSString *afterRelease = delegateNow(a, given);
        DPAfter(c, 0.5, ^{
            DPNote(c, @"dismiss");
            [a dismissWithClickedButtonIndex:0 animated:NO];
            DPAfter(c, 1.0, ^{
                watchDeath(c, t, atRelease, ^(NSString *when) {
                    DPReport(c, name, t.dead, nil,
                             DPJObject(@"events", DPJEvents(c), @"dealloc", DPJStr(when),
                                       @"delegateAfterRelease", DPJStr(afterRelease),
                                       @"delegateAfterDismissal", DPJStr(delegateNow(a, given)), nil));
                });
            });
        });
    });
}

DP_CASE(alert_delegate_released_while_up, behaviour) {
    alertDelegateReleasedWhileUp(c, [DPMortal class], "ownership.UIAlertView.delegate.releasedWhileUp");
}

DP_CASE(alert_delegate_released_while_up_classic, behaviour) {
    alertDelegateReleasedWhileUp(c, [DPClassicMortal class],
                                 "ownership.UIAlertView.delegate.releasedWhileUp.classic");
}

static char kObservingX;

// An object that observes its own property, and stops in its -dealloc; and
// the same below UIResponder.
@interface DPSelfObserver : NSObject
@property (nonatomic) int x;
- (instancetype)initWithCase:(DPCase *)c tomb:(DPTomb *)tomb;
@end

@interface DPClassicSelfObserver : UIResponder
@property (nonatomic) int x;
- (instancetype)initWithCase:(DPCase *)c tomb:(DPTomb *)tomb;
@end

#define DP_MORTAL DPMortal
#define DP_SELF_OBSERVER DPSelfObserver
#include "ownership_classes.h"
#undef DP_MORTAL
#undef DP_SELF_OBSERVER
#define DP_MORTAL DPClassicMortal
#define DP_SELF_OBSERVER DPClassicSelfObserver
#include "ownership_classes.h"
#undef DP_MORTAL
#undef DP_SELF_OBSERVER

static void kvoSelfObserverReleased(DPCase *c, Class kind, const char *name) {
    DPTomb *t = [DPTomb new];
    id o = [(DPSelfObserver *)[kind alloc] initWithCase:c tomb:t];
    ((DPSelfObserver *)o).x = 5;
    NSString *cls = NSStringFromClass([o class]);
    BOOL atRelease;
    @autoreleasepool {
        DPNote(c, @"release");
        o = nil;
        atRelease = t.dead;
    }
    watchDeath(c, t, atRelease, ^(NSString *when) {
        DPReport(c, name, t.dead, nil,
                 DPJObject(@"events", DPJEvents(c), @"dealloc", DPJStr(when), @"class", DPJStr(cls), nil));
    });
}

DP_CASE(kvo_self_observer_released, behaviour) {
    kvoSelfObserverReleased(c, [DPSelfObserver class], "ownership.KVO.selfObserver.released");
}

DP_CASE(kvo_self_observer_released_classic, behaviour) {
    kvoSelfObserverReleased(c, [DPClassicSelfObserver class],
                            "ownership.KVO.selfObserver.released.classic");
}

// NSURLConnection retains its delegate until the load is over, the documents
// of the era said: so one let go of right after -start still hears the end.
static void urlConnectionDelegateReleasedAfterStart(DPCase *c, Class cls, const char *name) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"devprobe-connection.txt"];
    [@"devprobe\n" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL fileURLWithPath:path]];
    DPTomb *t = [DPTomb new];
    id d = [(DPMortal *)[cls alloc] initWithCase:c tomb:t];
    NSURLConnection *k = [[NSURLConnection alloc] initWithRequest:request delegate:d startImmediately:NO];
    DPNote(c, @"start");
    [k start];
    BOOL atRelease;
    @autoreleasepool {
        DPNote(c, @"release");
        d = nil;
        atRelease = t.dead;
    }
    DPAfter(c, 2.0, ^{
        DPReport(c, name, noted(c, @"finish:"), nil,
                 DPJObject(@"events", DPJEvents(c), @"deadAtRelease", DPJBool(atRelease),
                           @"dead", DPJBool(t.dead), nil));
        [k cancel];
    });
}

DP_CASE(url_connection_delegate_released_after_start, behaviour) {
    urlConnectionDelegateReleasedAfterStart(c, [DPMortal class],
                                            "ownership.NSURLConnection.delegate.releasedAfterStart");
}

DP_CASE(url_connection_delegate_released_after_start_classic, behaviour) {
    urlConnectionDelegateReleasedAfterStart(
        c, [DPClassicMortal class], "ownership.NSURLConnection.delegate.releasedAfterStart.classic");
}

// A block on the main queue that captured an object the case then let go of.
static void dispatchAsyncMainCapture(DPCase *c, Class cls, const char *name) {
    DPTomb *t = [DPTomb new];
    id o = [(DPMortal *)[cls alloc] initWithCase:c tomb:t];
    dispatch_async(dispatch_get_main_queue(), ^{
        DPNote(c, [NSString stringWithFormat:@"block ran:%@", t.dead ? @"freed" : @"alive"]);
        (void)o;
    });
    @autoreleasepool {
        DPNote(c, @"release");
        o = nil;
    }
    DPAfter(c, 0.5, ^{
        DPReport(c, name, t.dead, nil,
                 DPJObject(@"events", DPJEvents(c), @"dead", DPJBool(t.dead), nil));
    });
}

DP_CASE(dispatch_async_main_capture, behaviour) {
    dispatchAsyncMainCapture(c, [DPMortal class], "ownership.dispatch_async.mainQueue.captured");
}

DP_CASE(dispatch_async_main_capture_classic, behaviour) {
    dispatchAsyncMainCapture(c, [DPClassicMortal class],
                             "ownership.dispatch_async.mainQueue.captured.classic");
}

// The same on a serial queue of its own, held suspended until the object has
// been let go of, so the block runs on another thread and after the release.
static void dispatchAsyncQueueCapture(DPCase *c, Class cls, const char *name) {
    DPTomb *t = [DPTomb new];
    id o = [(DPMortal *)[cls alloc] initWithCase:c tomb:t];
    dispatch_queue_t q = dispatch_queue_create("devprobe.capture", DISPATCH_QUEUE_SERIAL);
    dispatch_suspend(q);
    dispatch_async(q, ^{
        DPNote(c, [NSString stringWithFormat:@"block ran:%@", t.dead ? @"freed" : @"alive"]);
        (void)o;
    });
    @autoreleasepool {
        DPNote(c, @"release");
        o = nil;
    }
    DPNote(c, @"resume");
    dispatch_resume(q);
    DPAfter(c, 0.5, ^{
        DPReport(c, name, t.dead, nil,
                 DPJObject(@"events", DPJEvents(c), @"dead", DPJBool(t.dead), nil));
        (void)q;
    });
}

DP_CASE(dispatch_async_queue_capture, behaviour) {
    dispatchAsyncQueueCapture(c, [DPMortal class], "ownership.dispatch_async.serialQueue.captured");
}

DP_CASE(dispatch_async_queue_capture_classic, behaviour) {
    dispatchAsyncQueueCapture(c, [DPClassicMortal class],
                              "ownership.dispatch_async.serialQueue.captured.classic");
}

// The view a sheet is shown in: the runner's window's.
static UIView *windowView(void) {
    UIWindow *w = [UIApplication sharedApplication].keyWindow ?: [UIApplication sharedApplication].windows.firstObject;
    return w.rootViewController.view ?: w;
}

// A UIActionSheet's delegate, as the alert's above: shown in the window, its
// delegate let go of while it is up, what the sheet names then, and what a
// dismissal by the app tells afterwards.
static void sheetDelegateReleasedWhileUp(DPCase *c, Class cls, const char *name) {
    DPTomb *t = [DPTomb new];
    __block id d = [(DPMortal *)[cls alloc] initWithCase:c tomb:t];
    uintptr_t given = (uintptr_t)(__bridge void *)d;
    UIActionSheet *s = [[UIActionSheet alloc] initWithTitle:@"devprobe"
                                                   delegate:d
                                          cancelButtonTitle:@"Cancel"
                                     destructiveButtonTitle:nil
                                          otherButtonTitles:@"One", nil];
    DPNote(c, @"show");
    [s showInView:windowView()];
    DPAfter(c, 1.0, ^{
        DPNote(c, [NSString stringWithFormat:@"visible:%d", s.visible]);
        BOOL atRelease;
        @autoreleasepool {
            DPNote(c, @"release");
            d = nil;
            atRelease = t.dead;
        }
        NSString *afterRelease = delegateNow(s, given);
        DPAfter(c, 0.5, ^{
            DPNote(c, @"dismiss");
            [s dismissWithClickedButtonIndex:0 animated:NO];
            DPAfter(c, 1.0, ^{
                watchDeath(c, t, atRelease, ^(NSString *when) {
                    DPReport(c, name, t.dead, nil,
                             DPJObject(@"events", DPJEvents(c), @"dealloc", DPJStr(when),
                                       @"delegateAfterRelease", DPJStr(afterRelease),
                                       @"delegateAfterDismissal", DPJStr(delegateNow(s, given)), nil));
                });
            });
        });
    });
}
DP_CASE(sheet_delegate_released_while_up, behaviour) {
    sheetDelegateReleasedWhileUp(c, [DPMortal class], "ownership.UIActionSheet.delegate.releasedWhileUp");
}
DP_CASE(sheet_delegate_released_while_up_classic, behaviour) {
    sheetDelegateReleasedWhileUp(c, [DPClassicMortal class],
                                 "ownership.UIActionSheet.delegate.releasedWhileUp.classic");
}

// A UIPopoverController's delegate, given and let go of, the popover never
// shown: whether it was named weakly, as the SDK's header of today says, or
// left as a pointer. On a phone the class may refuse to be made at all
// ("called when not running under UIUserInterfaceIdiomPad"), which is a skip.
static void popoverDelegateReleased(DPCase *c, Class cls, const char *name) {
    Class popover = NSClassFromString(@"UIPopoverController");
    if (!popover) {
        DPSkip(c, name, "no UIPopoverController");
        return;
    }
    id p = nil;
    @try {
        p = [[popover alloc] initWithContentViewController:[UIViewController new]];
    } @catch (NSException *e) {
        DPSkip(c, name, [[NSString stringWithFormat:@"raised %@: %@", e.name, e.reason] UTF8String]);
        return;
    }
    DPTomb *t = [DPTomb new];
    id d = [(DPMortal *)[cls alloc] initWithCase:c tomb:t];
    uintptr_t given = (uintptr_t)(__bridge void *)d;
    [p setDelegate:d];
    NSString *whileAlive = delegateNow(p, given);
    BOOL atRelease;
    @autoreleasepool {
        DPNote(c, @"release");
        d = nil;
        atRelease = t.dead;
    }
    DPReport(c, name, t.dead, nil,
             DPJObject(@"events", DPJEvents(c), @"deadAtRelease", DPJBool(atRelease),
                       @"delegateWhileAlive", DPJStr(whileAlive),
                       @"delegateAfterRelease", DPJStr(delegateNow(p, given)), nil));
}
DP_CASE(popover_delegate_released, behaviour) {
    popoverDelegateReleased(c, [DPMortal class], "ownership.UIPopoverController.delegate.released");
}
DP_CASE(popover_delegate_released_classic, behaviour) {
    popoverDelegateReleased(c, [DPClassicMortal class],
                            "ownership.UIPopoverController.delegate.released.classic");
}

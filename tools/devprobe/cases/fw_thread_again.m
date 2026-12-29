// An NSThread started a second time: after its body came to its end, while it
// runs, after -cancel while it runs or once it has ended, and one cancelled
// before it was ever started. What each -start answered -- the exception's
// name and words, or that it came back -- how many times the body has run a
// little later, and what the thread then says of itself. A line is
// fw.thread.again.<what>, and .main.<what> for a subclass's -main.

#import <Foundation/Foundation.h>

#import "devprobe.h"

@interface DPAgainThread : NSThread {
@public
    volatile int runs;
    volatile BOOL let;    // the body may end
    BOOL untilCancelled;  // or ends as it finds itself cancelled
}
@end

@implementation DPAgainThread
- (void)body:(id)nothing {
    runs++;
    for (int i = 0; i < 400 && !let; i++) {
        if (untilCancelled && [[NSThread currentThread] isCancelled]) break;
        [NSThread sleepForTimeInterval:0.005];
    }
}
@end

@interface DPAgainMain : DPAgainThread
@end
@implementation DPAgainMain
- (void)main { [self body:nil]; }
@end

static id startIt(NSThread *t) {
    @try {
        [t start];
    } @catch (NSException *e) {
        return DPJObject(@"name", DPJStr(e.name), @"reason", DPJStr(e.reason), nil);
    }
    return DPJStr(@"came back");
}

static NSThread *threadFor(DPAgainThread *of, BOOL own) {
    return own ? of : [[NSThread alloc] initWithTarget:of selector:@selector(body:) object:nil];
}

static id stateOf(NSThread *t) {
    return DPJObject(@"executing", DPJBool(t.isExecuting), @"finished", DPJBool(t.isFinished), @"cancelled",
                     DPJBool(t.isCancelled), nil);
}

static void settle(void) { [NSThread sleepForTimeInterval:0.1]; }

static void askAgain(DPCase *c, BOOL own) {
    static const char *const names[] = {"ended", "running", "cancelledRunning", "cancelledEnded", "cancelledFirst"};
    for (int what = 0; what < 5; what++) {
        DPAgainThread *of = own ? [[DPAgainMain alloc] init] : [[DPAgainThread alloc] init];
        NSThread *t = threadFor(of, own);
        of->untilCancelled = what == 3;
        id first = nil;
        if (what == 4) [t cancel];
        first = startIt(t);
        settle();
        const int once = of->runs;
        if (what == 0) of->let = YES;
        if (what == 2 || what == 3) [t cancel];
        settle();
        id before = stateOf(t);
        of->let = NO;
        id second = startIt(t);
        settle();
        const int twice = of->runs;
        id after = stateOf(t);
        of->let = YES;
        settle();
        char name[64];
        snprintf(name, sizeof name, "fw.thread.again.%s%s", own ? "main." : "", names[what]);
        DPReport(c, name, YES, nil,
                 DPJObject(@"first", first, @"ran", DPJInt(once), @"before", before, @"second", second, @"runs",
                           DPJInt(twice), @"after", after, @"end", stateOf(t), nil));
    }
}

DP_CASE(fw_thread_again, behaviour) {
    askAgain(c, NO);
    askAgain(c, YES);
}

// When a thread an app starts first runs beside a main thread that is busy, on a device
// with one core and on one with more (device: the scheduler's own).
//
// Until the iPad 2 every device had one core, and there a thread the main thread starts
// runs only when the main thread lets it: what was asked of a new thread in the launch
// began after the launch, after the first layout and the first picture. A game can draw
// from its view's first -layoutSubviews and from a thread it starts a moment before, and
// be right.
//
// A device with two is made one of one by threads of a fixed priority that keep the others
// busy. Lines fw.thread.start.*: the policy and the priority of the main thread and of new
// ones, and how long the main thread was at work before a thread it had just started ran,
// "never" where it had not by the end of a second.

#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <pthread.h>
#import <stdatomic.h>
#import <sys/sysctl.h>
#import <unistd.h>

#import "fw_common.h"

static NSString *standing(void) {
    int policy = -1;
    struct sched_param param = {0};
    pthread_getschedparam(pthread_self(), &policy, &param);
    thread_extended_info_data_t info = {0};
    mach_msg_type_number_t count = THREAD_EXTENDED_INFO_COUNT;
    const kern_return_t kr = thread_info(pthread_mach_thread_np(pthread_self()), THREAD_EXTENDED_INFO, (thread_info_t)&info, &count);
    return [NSString stringWithFormat:@"policy %d priority %d; %@", policy, param.sched_priority,
                                      kr ? @"no more" : [NSString stringWithFormat:@"base %d most %d", info.pth_priority, info.pth_maxpriority]];
}

static atomic_int startRan, startStop;
static CFAbsoluteTime startBegan;
static double startAfter;
static NSString *startStanding;

static void ran(void) {
    startAfter = (CFAbsoluteTimeGetCurrent() - startBegan) * 1000;
    startStanding = standing();
    atomic_store(&startRan, 1);
}
static void *ranBody(void *none) {
    @autoreleasepool { ran(); }
    return NULL;
}
static void *hogBody(void *none) {
    while (!atomic_load(&startStop)) {}
    return NULL;
}

@interface DPStartedThread : NSObject
@end
@implementation DPStartedThread
- (void)body:(id)none {
    ran();
}
@end

// Starts one with `start`, keeps the main thread at work for up to a second, and says after
// how much of it the thread ran. `rest` is what the main thread does every 50 ms of it.
// The main thread sleeps first: a thread that has been at work comes down in priority by it,
// and one just woken stands at its own.
static NSString *after(void (^start)(void), void (^rest)(void)) {
    usleep(1500000);
    atomic_store(&startRan, 0);
    startBegan = CFAbsoluteTimeGetCurrent();
    start();
    CFAbsoluteTime rested = startBegan;
    while (!atomic_load(&startRan) && CFAbsoluteTimeGetCurrent() - startBegan < 1) {
        if (rest && CFAbsoluteTimeGetCurrent() - rested > 0.05) {
            rest();
            rested = CFAbsoluteTimeGetCurrent();
        }
    }
    const BOOL in_time = atomic_load(&startRan);
    while (!atomic_load(&startRan)) usleep(1000);
    if (!in_time) return @"never";
    return startAfter < 5 ? @"at once" : [NSString stringWithFormat:@"%.0f ms", startAfter];
}

static NSString *four(void (^start)(void), void (^rest)(void)) {
    NSMutableArray *said = [NSMutableArray array];
    for (int i = 0; i < 4; i++) [said addObject:after(start, rest)];
    return [said componentsJoinedByString:@", "];
}

DP_CASE(fw_thread_start, device) {
    int cores = 0;
    size_t size = sizeof cores;
    sysctlbyname("hw.activecpu", &cores, &size, NULL, 0);
    DPReport(c, "fw.thread.start.cores", YES, nil, DPJInt(cores));
    DPReport(c, "fw.thread.start.main", YES, nil, DPJStr(standing()));

    DPStartedThread *body = [DPStartedThread new];
    void (^detached)(void) = ^{ [NSThread detachNewThreadSelector:@selector(body:) toTarget:body withObject:nil]; };
    void (^plain)(void) = ^{
        pthread_t made;
        if (!pthread_create(&made, NULL, ranBody, NULL)) pthread_detach(made);
    };
    void (^background)(void) = ^{ [body performSelectorInBackground:@selector(body:) withObject:nil]; };
    void (^queued)(void) = ^{ dispatch_async(dispatch_get_global_queue(0, 0), ^{ ran(); }); };
    void (^sleeps)(void) = ^{ usleep(1000); };
    void (^turns)(void) = ^{ CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.001, false); };
    void (^asks)(void) = ^{ CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true); };

    DPReport(c, "fw.thread.start.free.detached", YES, nil, DPJStr(after(detached, nil)));
    DPReport(c, "fw.thread.start.detached", YES, nil, DPJStr(startStanding));
    DPReport(c, "fw.thread.start.free.pthread", YES, nil, DPJStr(after(plain, nil)));
    DPReport(c, "fw.thread.start.pthread", YES, nil, DPJStr(startStanding));
    DPReport(c, "fw.thread.start.free.queued", YES, nil, DPJStr(after(queued, nil)));
    DPReport(c, "fw.thread.start.queued", YES, nil, DPJStr(startStanding));

    // Every core but one taken by a thread nothing here comes before.
    atomic_store(&startStop, 0);
    pthread_t hogs[7];
    int made = 0;
    for (; made < cores - 1 && made < 7; made++) {
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        struct sched_param high = {.sched_priority = 60};
        pthread_attr_setschedpolicy(&attr, SCHED_RR);
        pthread_attr_setschedparam(&attr, &high);
        pthread_attr_setinheritsched(&attr, PTHREAD_EXPLICIT_SCHED);
        const int refused = pthread_create(&hogs[made], &attr, hogBody, NULL);
        pthread_attr_destroy(&attr);
        if (refused) break;
    }
    usleep(20000);
    DPReport(c, "fw.thread.start.one.detached", YES, nil, DPJStr(four(detached, nil)));
    DPReport(c, "fw.thread.start.one.pthread", YES, nil, DPJStr(four(plain, nil)));
    DPReport(c, "fw.thread.start.one.background", YES, nil, DPJStr(four(background, nil)));
    DPReport(c, "fw.thread.start.one.queued", YES, nil, DPJStr(four(queued, nil)));
    DPReport(c, "fw.thread.start.one.sleeps", YES, nil, DPJStr(four(detached, sleeps)));
    DPReport(c, "fw.thread.start.one.turns", YES, nil, DPJStr(four(detached, turns)));
    // Beside a main thread that has been at work for half a second already.
    DPReport(c, "fw.thread.start.one.tired", YES, nil, DPJStr(after(^{
        const CFAbsoluteTime until = CFAbsoluteTimeGetCurrent() + 0.5;
        while (CFAbsoluteTimeGetCurrent() < until) {}
        startBegan = CFAbsoluteTimeGetCurrent();
        detached();
    }, nil)));
    DPReport(c, "fw.thread.start.one.asks", YES, nil, DPJStr(after(detached, asks)));
    // And one the main thread gives its own standing to.
    DPReport(c, "fw.thread.start.one.same", YES, nil, DPJStr(after(^{
        int policy = 0;
        struct sched_param own = {0};
        pthread_getschedparam(pthread_self(), &policy, &own);
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setschedpolicy(&attr, SCHED_RR);
        own.sched_priority = 47;
        pthread_attr_setschedparam(&attr, &own);
        pthread_attr_setinheritsched(&attr, PTHREAD_EXPLICIT_SCHED);
        pthread_t one;
        if (pthread_create(&one, &attr, ranBody, NULL)) atomic_store(&startRan, 1);
        else pthread_detach(one);
        pthread_attr_destroy(&attr);
    }, nil)));
    DPReport(c, "fw.thread.start.same", YES, nil, DPJStr(startStanding));
    atomic_store(&startStop, 1);
    for (int i = 0; i < made; i++) pthread_join(hogs[i], NULL);
    DPReport(c, "fw.thread.start.hogs", made == cores - 1, nil, DPJInt(made));
}

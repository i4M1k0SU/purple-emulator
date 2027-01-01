// Two threads an app starts one after the other, and one that another thread starts, on a
// device with one core and on one with more (device: the scheduler's own).
//
// Each works for a time of its own without a wait and says when it began and when it was
// done, in milliseconds of the first one's beginning. Both wait for the main thread there
// where one core is left to the three (fw_thread_start.m); this asks what the second does
// once the main thread sleeps and the first runs: whether the two run side by side, or the
// second when the first stops for something, or after how much of its work. And whether one
// that a thread starts begins before that thread goes on, with the main thread asleep and
// with it at work again a millisecond later.
//
// Lines fw.thread.pair.<cores>.<how made>.<work>: "first B-E, second B-E", four times over,
// and fw.thread.pair.made[.beside.main].<work>: "maker B-E, made B-E". Four cases, for a
// launch each: one that takes longer is ended as the screen goes dark.

#import <Foundation/Foundation.h>
#import <pthread.h>
#import <stdatomic.h>
#import <sys/sysctl.h>
#import <unistd.h>

#import "fw_common.h"

typedef struct {
    double work, nap;     // what it works for, and a sleep half-way through it
    double began, ended;
    atomic_int done;
} Pair;
static Pair pair[2];
static atomic_int pairStop;

static double ms(void) { return CFAbsoluteTimeGetCurrent() * 1000; }
// Work is counted, and not the time that goes by: a thread taken off its core is not at it.
static double perMs;
static volatile double sink;
static void spin(double of) {
    const long n = (long)(of * perMs);
    double x = 1;
    for (long i = 0; i < n; i++) x = x * 1.0000001 + 0.5;
    sink = x;
}
static void work(Pair *p) {
    p->began = ms();
    spin(p->nap > 0 ? p->work / 2 : p->work);
    if (p->nap > 0) {
        usleep((useconds_t)(p->nap * 1000));
        spin(p->work / 2);
    }
    p->ended = ms();
    atomic_store(&p->done, 1);
}
static void *pairBody(void *p) {
    @autoreleasepool { work(p); }
    return NULL;
}
static void *pairHog(void *none) {
    while (!atomic_load(&pairStop)) {}
    return NULL;
}

@interface DPPairThread : NSObject
@end
@implementation DPPairThread
- (void)body:(NSValue *)which { work(which.pointerValue); }
@end

static void start(BOOL plain, int i) {
    pthread_t made;
    if (!plain) [NSThread detachNewThreadSelector:@selector(body:) toTarget:[DPPairThread new] withObject:[NSValue valueWithPointer:&pair[i]]];
    else if (!pthread_create(&made, NULL, pairBody, &pair[i])) pthread_detach(made);
}
// The first starts the second and then works.
static BOOL makerPlain;
static void *makerBody(void *none) {
    @autoreleasepool {
        start(makerPlain, 1);
        work(&pair[0]);
    }
    return NULL;
}
static NSString *made(BOOL plain, double length, double nap, BOOL busy) {
    usleep(100000);
    for (int i = 0; i < 2; i++) {
        pair[i].work = length, pair[i].nap = nap;
        atomic_store(&pair[i].done, 0);
    }
    makerPlain = plain;
    pthread_t maker;
    if (!pthread_create(&maker, NULL, makerBody, NULL)) pthread_detach(maker);
    if (busy) {
        // The main thread sleeps for a millisecond and is at work again, as the maker is.
        usleep(1000);
        spin(30);
    }
    while (!atomic_load(&pair[0].done) || !atomic_load(&pair[1].done)) usleep(100000);
    const double from = MIN(pair[0].began, pair[1].began);
    return [NSString stringWithFormat:@"maker %.1f-%.1f, made %.1f-%.1f", pair[0].began - from, pair[0].ended - from,
                                      pair[1].began - from, pair[1].ended - from];
}

static NSString *once(BOOL plain, double length, double nap) {
    DPPairThread *const body = [DPPairThread new];
    usleep(100000);
    for (int i = 0; i < 2; i++) {
        pair[i].work = length, pair[i].nap = nap;
        atomic_store(&pair[i].done, 0);
    }
    for (int i = 0; i < 2; i++) {
        pthread_t made;
        if (!plain) [NSThread detachNewThreadSelector:@selector(body:) toTarget:body withObject:[NSValue valueWithPointer:&pair[i]]];
        else if (!pthread_create(&made, NULL, pairBody, &pair[i])) pthread_detach(made);
    }
    while (!atomic_load(&pair[0].done) || !atomic_load(&pair[1].done)) usleep(100000);
    const double from = MIN(pair[0].began, pair[1].began);
    return [NSString stringWithFormat:@"first %.1f-%.1f, second %.1f-%.1f", pair[0].began - from, pair[0].ended - from,
                                      pair[1].began - from, pair[1].ended - from];
}

static void pairs(DPCase *c, const char *cores, BOOL plain) {
    const struct { double work, nap; const char *name; } kinds[] = {{1, 0, "1"}, {5, 0, "5"}, {40, 0, "40"}, {4, 5, "4.with.a.sleep"}};
    for (size_t k = 0; k < sizeof kinds / sizeof *kinds; k++) {
        NSMutableArray *said = [NSMutableArray array];
        for (int i = 0; i < 4; i++) [said addObject:once(plain, kinds[k].work, kinds[k].nap)];
        NSString *const name = [NSString stringWithFormat:@"fw.thread.pair.%s.%s.%s", cores, plain ? "pthread" : "detached", kinds[k].name];
        DPReport(c, name.UTF8String, YES, nil, DPJStr([said componentsJoinedByString:@"; "]));
    }
}

static int spared(void) {
    int cores = 0;
    size_t size = sizeof cores;
    sysctlbyname("hw.activecpu", &cores, &size, NULL, 0);
    perMs = 1000;
    for (int i = 0; i < 6; i++) {
        const double from = ms();
        spin(20);
        perMs *= 20 / MAX(0.01, ms() - from);
    }
    return cores - 1;
}

// With every core but one taken by a thread nothing here comes before.
static void onOne(DPCase *c, void (^ask)(void)) {
    const int cores = spared();
    atomic_store(&pairStop, 0);
    pthread_t hogs[7];
    int made = 0;
    for (; made < cores && made < 7; made++) {
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        struct sched_param high = {.sched_priority = 60};
        pthread_attr_setschedpolicy(&attr, SCHED_RR);
        pthread_attr_setschedparam(&attr, &high);
        pthread_attr_setinheritsched(&attr, PTHREAD_EXPLICIT_SCHED);
        const int refused = pthread_create(&hogs[made], &attr, pairHog, NULL);
        pthread_attr_destroy(&attr);
        if (refused) break;
    }
    usleep(20000);
    ask();
    atomic_store(&pairStop, 1);
    for (int i = 0; i < made; i++) pthread_join(hogs[i], NULL);
}

DP_CASE(fw_thread_pair_free, device) {
    spared();
    pairs(c, "all", NO);
    pairs(c, "all", YES);
}
DP_CASE(fw_thread_pair_detached, device) {
    onOne(c, ^{ pairs(c, "one", NO); });
}
DP_CASE(fw_thread_pair_plain, device) {
    onOne(c, ^{ pairs(c, "one", YES); });
}
DP_CASE(fw_thread_pair_made, device) {
    onOne(c, ^{
        const struct { double work, nap; const char *name; } kinds[] = {{1, 0, "1"}, {5, 0, "5"}, {40, 0, "40"}, {4, 5, "4.with.a.sleep"}};
        for (int busy = 0; busy < 2; busy++) {
            for (size_t k = 0; k < sizeof kinds / sizeof *kinds; k++) {
                NSMutableArray *said = [NSMutableArray array];
                for (int i = 0; i < 4; i++) [said addObject:made(i % 2, kinds[k].work, kinds[k].nap, busy)];
                NSString *const name = [NSString stringWithFormat:@"fw.thread.pair.made.%s%s", busy ? "beside.main." : "", kinds[k].name];
                DPReport(c, name.UTF8String, YES, nil, DPJStr([said componentsJoinedByString:@"; "]));
            }
        }
    });
}

// What dispatch_suspend holds back and what dispatch_resume lets go.
//
// Each case suspends a queue or a source, gives it work, and resumes it a
// little later, noting each block as it runs and the resume as it is made;
// the events, in the order they happened, are the answer. The main queue
// and a global queue are asked too, each resumed from somewhere that does
// not need it: libdispatch returns from both calls at once for its global
// objects, and if the device held either back the case would say so rather
// than wait for ever. An over-resume, which libdispatch ends the process
// for, is not asked. And where a dispatch_after's block runs: on which
// thread, for a serial queue and a global one, and in what order beside a
// serial queue's async blocks; and a dispatch_sync that waits six seconds
// for its queue's resume.

#import <Foundation/Foundation.h>
#include <pthread.h>
#include <unistd.h>

#import "devprobe.h"

static void report(DPCase *c, const char *name) {
    DPReport(c, name, YES, nil, DPJObject(@"events", DPJEvents(c), nil));
}

static dispatch_queue_t serial(void) {
    return dispatch_queue_create("devprobe.suspend", DISPATCH_QUEUE_SERIAL);
}

// A serial queue's async and barrier blocks, given while it is suspended.
DP_CASE(suspend_serial_async, behaviour) {
    dispatch_queue_t q = serial();
    dispatch_suspend(q);
    dispatch_async(q, ^{ DPNote(c, @"async"); });
    dispatch_barrier_async(q, ^{ DPNote(c, @"barrier"); });
    DPAfter(c, 0.2, ^{
        DPNote(c, @"resume");
        dispatch_resume(q);
    });
    DPAfter(c, 0.5, ^{ report(c, "dispatch.suspend.serialQueue.async"); });
}

// Suspended twice: the first resume lets nothing go.
DP_CASE(suspend_nested, behaviour) {
    dispatch_queue_t q = serial();
    dispatch_suspend(q);
    dispatch_suspend(q);
    dispatch_async(q, ^{ DPNote(c, @"block"); });
    DPAfter(c, 0.2, ^{
        DPNote(c, @"resume 1");
        dispatch_resume(q);
    });
    DPAfter(c, 0.4, ^{
        DPNote(c, @"resume 2");
        dispatch_resume(q);
    });
    DPAfter(c, 0.7, ^{ report(c, "dispatch.suspend.nested"); });
}

// dispatch_after: its time passes while the queue is suspended.
DP_CASE(suspend_after, behaviour) {
    dispatch_queue_t q = serial();
    dispatch_suspend(q);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), q, ^{
        DPNote(c, @"after");
    });
    DPAfter(c, 0.3, ^{
        DPNote(c, @"resume");
        dispatch_resume(q);
    });
    DPAfter(c, 0.6, ^{ report(c, "dispatch.suspend.after"); });
}

// A queue aimed at a suspended queue.
DP_CASE(suspend_target, behaviour) {
    dispatch_queue_t q = serial(), target = serial();
    dispatch_set_target_queue(q, target);
    dispatch_suspend(target);
    dispatch_async(q, ^{ DPNote(c, @"block"); });
    DPAfter(c, 0.2, ^{
        DPNote(c, @"resume");
        dispatch_resume(target);
    });
    DPAfter(c, 0.5, ^{ report(c, "dispatch.suspend.targetQueue"); });
}

// A group's block on a suspended queue, and the group's notify elsewhere.
DP_CASE(suspend_group, behaviour) {
    dispatch_queue_t q = serial(), other = serial();
    dispatch_group_t g = dispatch_group_create();
    dispatch_suspend(q);
    dispatch_group_async(g, q, ^{ DPNote(c, @"block"); });
    dispatch_group_notify(g, other, ^{ DPNote(c, @"notify"); });
    DPAfter(c, 0.2, ^{
        DPNote(c, @"resume");
        dispatch_resume(q);
    });
    DPAfter(c, 0.5, ^{ report(c, "dispatch.suspend.group"); });
}

// A dispatch_sync onto a suspended queue, from this thread, which a thread
// of the case's own lets go: a plain pthread, so that nothing the answer
// depends on is itself on a queue.
typedef struct {
    DPCase *c;
    dispatch_queue_t q;
} DPResumer;

static void *resumeLater(void *arg) {
    DPResumer *r = (DPResumer *)arg;
    usleep(200000);
    DPNote(r->c, @"resume");
    dispatch_resume(r->q);
    return NULL;
}

DP_CASE(suspend_sync, behaviour) {
    dispatch_queue_t q = serial();
    dispatch_suspend(q);
    dispatch_async(q, ^{ DPNote(c, @"async"); });
    static DPResumer r;
    r.c = c;
    r.q = q;
    pthread_t thread;
    pthread_create(&thread, NULL, resumeLater, &r);
    dispatch_sync(q, ^{ DPNote(c, @"sync"); });
    DPNote(c, @"returned");
    pthread_join(thread, NULL);
    r.c = nil;
    r.q = nil;
    report(c, "dispatch.suspend.sync");
}

// The main queue, resumed from a global queue's thread.
DP_CASE(suspend_main, behaviour) {
    dispatch_queue_t main = dispatch_get_main_queue();
    dispatch_suspend(main);
    dispatch_async(main, ^{ DPNote(c, @"block"); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                       DPNote(c, @"resume");
                       dispatch_resume(main);
                   });
    DPAfter(c, 0.6, ^{ report(c, "dispatch.suspend.mainQueue"); });
}

// A global queue, resumed from the main queue.
DP_CASE(suspend_global, behaviour) {
    dispatch_queue_t global = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
    dispatch_suspend(global);
    dispatch_async(global, ^{ DPNote(c, @"block"); });
    DPAfter(c, 0.3, ^{
        DPNote(c, @"resume");
        dispatch_resume(global);
    });
    DPAfter(c, 0.6, ^{ report(c, "dispatch.suspend.globalQueue"); });
}

// A timer source, born suspended, armed to fire at once.
DP_CASE(source_born_suspended, behaviour) {
    dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, serial());
    dispatch_source_set_event_handler(s, ^{ DPNote(c, @"fired"); });
    dispatch_source_set_timer(s, dispatch_time(DISPATCH_TIME_NOW, 0), DISPATCH_TIME_FOREVER, 0);
    DPAfter(c, 0.2, ^{
        DPNote(c, @"resume");
        dispatch_resume(s);
    });
    DPAfter(c, 0.5, ^{
        dispatch_source_cancel(s);
        report(c, "dispatch.source.timer.bornSuspended");
    });
}

// A data source with data merged, cancelled before its first resume.
DP_CASE(source_cancelled_suspended, behaviour) {
    dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0, serial());
    dispatch_source_set_event_handler(s, ^{ DPNote(c, @"event"); });
    dispatch_source_set_cancel_handler(s, ^{ DPNote(c, @"cancel"); });
    dispatch_source_merge_data(s, 1);
    dispatch_source_cancel(s);
    DPAfter(c, 0.2, ^{
        DPNote(c, @"resume");
        dispatch_resume(s);
    });
    DPAfter(c, 0.5, ^{ report(c, "dispatch.source.cancelledBeforeResume"); });
}

// Which thread a dispatch_after's block runs on, said by the block itself.
static NSString *thread_now(void) {
    return pthread_main_np() ? @"the main thread" : @"another thread";
}

// A dispatch_after on a serial queue of the app's own and on a global queue,
// each given from the main thread.
DP_CASE(after_serial_thread, behaviour) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), serial(), ^{
        DPNote(c, [@"after, on " stringByAppendingString:thread_now()]);
    });
    DPAfter(c, 0.4, ^{ report(c, "dispatch.after.serialQueue.thread"); });
}

DP_CASE(after_global_thread, behaviour) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                       DPNote(c, [@"after, on " stringByAppendingString:thread_now()]);
                   });
    DPAfter(c, 0.4, ^{ report(c, "dispatch.after.globalQueue.thread"); });
}

// A dispatch_after's block against a serial queue's async blocks: one given
// right after it, whose turn comes before its time, and one given once its
// time has passed. The queue is kept busy past that time by its first block,
// so that the order the three run in is the order the queue was given them
// in, and not the order their times came.
DP_CASE(after_serial_order, behaviour) {
    dispatch_queue_t q = serial();
    dispatch_async(q, ^{
        DPNote(c, @"busy");
        usleep(300000);
        DPNote(c, @"busy ends");
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), q, ^{
        DPNote(c, @"after");
    });
    dispatch_async(q, ^{ DPNote(c, @"async given before its time"); });
    DPAfter(c, 0.2, ^{
        dispatch_async(q, ^{ DPNote(c, @"async given after its time"); });
    });
    DPAfter(c, 0.8, ^{ report(c, "dispatch.after.serialQueue.order"); });
}

// A dispatch_sync onto a suspended queue that a pthread resumes six seconds
// later, longer than Purple Emulator once waited before going on without
// the resume.
static void *resumeAfterSixSeconds(void *arg) {
    DPResumer *r = (DPResumer *)arg;
    sleep(6);
    DPNote(r->c, @"resume");
    dispatch_resume(r->q);
    return NULL;
}

DP_CASE(suspend_sync_six_seconds, behaviour) {
    dispatch_queue_t q = serial();
    dispatch_suspend(q);
    dispatch_async(q, ^{ DPNote(c, @"async"); });
    static DPResumer r;
    r.c = c;
    r.q = q;
    pthread_t thread;
    pthread_create(&thread, NULL, resumeAfterSixSeconds, &r);
    dispatch_sync(q, ^{ DPNote(c, @"sync"); });
    DPNote(c, @"returned");
    pthread_join(thread, NULL);
    r.c = nil;
    r.q = nil;
    report(c, "dispatch.suspend.sync.sixSeconds");
}

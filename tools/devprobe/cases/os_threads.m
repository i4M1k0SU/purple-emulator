// What the calls that name a thread answer when there is no such thread, or
// it has ended: pthread_kill, by which a program asks whether its worker still
// runs; pthread_join and pthread_detach. And what pthread_cancel does: where a
// thread that is cancelled stops, what its joiner is handed, and that its
// cleanup handlers and the destructors of its keys run.
//
// No signal that would end the process is sent: SIGUSR1 has a handler of the
// case's own while it is asked about, and is put back.
//
// A line is os.thread.<what>.

#import <Foundation/Foundation.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>

#import "devprobe.h"

static NSString *said(int error) {
    switch (error) {
        case 0: return @"\"0\"";
        case EINVAL: return @"\"EINVAL\"";
        case ESRCH: return @"\"ESRCH\"";
        case EDEADLK: return @"\"EDEADLK\"";
        case ENOTSUP: return @"\"ENOTSUP\"";
        default: return DPJInt(error);
    }
}

// ------------------------------------------------------------------ which thread

static volatile int gLeave;
static volatile int gHandledSignal;
static volatile pthread_t gHandledOn;

static void onSignal(int signo) {
    gHandledSignal = signo;
    gHandledOn = pthread_self();
}

static void *waits(void *arg) {
    (void)arg;
    while (!gLeave) usleep(2000);
    return (void *)7;
}

static void *ends(void *arg) {
    return arg;
}

DP_CASE(os_threads_named, behaviour) {
    gLeave = 0;
    pthread_t running, ended, joined, detached;
    pthread_create(&running, NULL, waits, NULL);
    pthread_create(&ended, NULL, ends, (void *)3);
    pthread_create(&joined, NULL, ends, (void *)4);
    pthread_create(&detached, NULL, ends, (void *)5);
    pthread_detach(detached);
    void *value = NULL;
    pthread_join(joined, &value);
    usleep(200000);
    DPReport(c, "os.thread.kill0", YES, nil,
             DPJObject(@"null", said(pthread_kill(NULL, 0)), @"self", said(pthread_kill(pthread_self(), 0)), @"running",
                       said(pthread_kill(running, 0)), @"endedUnjoined", said(pthread_kill(ended, 0)), @"joined",
                       said(pthread_kill(joined, 0)), @"detachedEnded", said(pthread_kill(detached, 0)), nil));
    DPReport(c, "os.thread.killBadSignal", YES, nil,
             DPJObject(@"minus1", said(pthread_kill(running, -1)), @"32", said(pthread_kill(running, 32)), @"99",
                       said(pthread_kill(running, 99)), @"nullAnd99", said(pthread_kill(NULL, 99)), nil));

    struct sigaction mine, old;
    memset(&mine, 0, sizeof mine);
    mine.sa_handler = onSignal;
    sigemptyset(&mine.sa_mask);
    sigaction(SIGUSR1, &mine, &old);
    gHandledSignal = 0;
    const int toSelf = pthread_kill(pthread_self(), SIGUSR1);
    const int selfHeard = gHandledSignal;
    const BOOL onSelf = gHandledOn == pthread_self();
    gHandledSignal = 0;
    const int toOther = pthread_kill(running, SIGUSR1);
    usleep(100000);
    const int otherHeard = gHandledSignal;
    const BOOL onOther = gHandledOn == running;
    sigaction(SIGUSR1, &old, NULL);
    DPReport(c, "os.thread.killUsr1", YES, nil,
             DPJObject(@"self", said(toSelf), @"selfHeard", DPJInt(selfHeard), @"onSelf", DPJBool(onSelf), @"other",
                       said(toOther), @"otherHeard", DPJInt(otherHeard), @"onOther", DPJBool(onOther), nil));

    DPReport(c, "os.thread.join", YES, nil,
             DPJObject(@"null", said(pthread_join(NULL, NULL)), @"self", said(pthread_join(pthread_self(), NULL)),
                       @"joinedAgain", said(pthread_join(joined, NULL)), @"detachedEnded", said(pthread_join(detached, NULL)),
                       @"value", DPJInt((int)(intptr_t)value), nil));
    value = NULL;
    const int late = pthread_join(ended, &value);
    DPReport(c, "os.thread.joinEnded", YES, nil,
             DPJObject(@"answer", said(late), @"value", DPJInt((int)(intptr_t)value), nil));
    DPReport(c, "os.thread.detach", YES, nil,
             DPJObject(@"null", said(pthread_detach(NULL)), @"joined", said(pthread_detach(joined)), @"running",
                       said(pthread_detach(running)), @"runningAgain", said(pthread_detach(running)), @"joinDetached",
                       said(pthread_join(running, NULL)), nil));
    gLeave = 1;
    usleep(50000);
}

// ------------------------------------------------------------------ cancelling

typedef struct {
    int how;                  // which wait
    volatile int began;       // it is about to wait
    volatile int cleaned;     // its cleanup handler ran
    volatile int destroyed;   // its key's destructor ran
    volatile int went_on;     // it came back out of the wait
    volatile int leave;       // told to end by itself
    int pipe[2];
    pthread_mutex_t mutex;
    pthread_cond_t cond;
} Cancelled;

static pthread_key_t gKey;

static void cleaned(void *arg) {
    ((Cancelled *)arg)->cleaned = 1;
}

static void destroyed(void *arg) {
    ((Cancelled *)arg)->destroyed = 1;
}

static void *cancelled(void *arg) {
    Cancelled *t = arg;
    pthread_setspecific(gKey, t);
    pthread_cleanup_push(cleaned, t);
    if (t->how == 5) pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, NULL);
    if (t->how == 6) pthread_setcanceltype(PTHREAD_CANCEL_ASYNCHRONOUS, NULL);
    t->began = 1;
    char byte = 0;
    switch (t->how) {
        case 0:
            pthread_mutex_lock(&t->mutex);
            while (!t->leave) pthread_cond_wait(&t->cond, &t->mutex);
            pthread_mutex_unlock(&t->mutex);
            break;
        case 1:
        case 5:
            while (!t->leave) usleep(20000);
            break;
        case 2:
            while (!t->leave) pthread_testcancel();
            break;
        case 3: (void)read(t->pipe[0], &byte, 1); break;
        case 4:
            while (!t->leave) sleep(1);
            break;
        case 6:
        case 7:
            while (!t->leave) (void)0;
            break;
    }
    t->went_on = 1;
    pthread_cleanup_pop(0);
    return (void *)9;
}

DP_CASE(os_threads_cancelled, behaviour) {
    static const char *const kHow[] = {"condWait", "usleep", "testcancel", "read", "sleep", "disabled", "asynchronous", "spinning"};
    pthread_key_create(&gKey, destroyed);
    static Cancelled all[8];
    for (int i = 0; i < 8; i++) {
        Cancelled *t = &all[i];
        memset(t, 0, sizeof *t);
        t->how = i;
        pthread_mutex_init(&t->mutex, NULL);
        pthread_cond_init(&t->cond, NULL);
        pipe(t->pipe);
        pthread_t thread;
        pthread_create(&thread, NULL, cancelled, t);
        for (int w = 0; w < 500 && !t->began; w++) usleep(1000);
        usleep(20000);
        const int asked = pthread_cancel(thread);
        for (int w = 0; w < 1500 && !t->destroyed; w++) usleep(1000);
        const int stopped = t->destroyed;
        if (!stopped) {
            t->leave = 1;
            pthread_mutex_lock(&t->mutex);
            pthread_cond_broadcast(&t->cond);
            pthread_mutex_unlock(&t->mutex);
            write(t->pipe[1], "x", 1);
            for (int w = 0; w < 1500 && !t->destroyed; w++) usleep(1000);
        }
        void *value = NULL;
        const int joined = t->destroyed ? pthread_join(thread, &value) : -1;
        // A cancelled wait on a condition has its mutex back as it ends.
        const int locked = i == 0 ? pthread_mutex_trylock(&t->mutex) : 0;
        DPReport(c, [NSString stringWithFormat:@"os.thread.cancel:%s", kHow[i]].UTF8String, YES, nil,
                 DPJObject(@"asked", said(asked), @"stopped", DPJBool(stopped), @"cleaned", DPJBool(t->cleaned), @"wentOn",
                           DPJBool(t->went_on), @"join", said(joined), @"value", DPJInt((int)(intptr_t)value), @"mutexKept",
                           DPJBool(locked != 0), nil));
        close(t->pipe[0]);
        close(t->pipe[1]);
    }
    pthread_t over;
    pthread_create(&over, NULL, ends, (void *)3);
    usleep(100000);
    void *value = NULL;
    const int asked = pthread_cancel(over);
    const int joined = pthread_join(over, &value);
    DPReport(c, "os.thread.cancel:ended", YES, nil,
             DPJObject(@"asked", said(asked), @"join", said(joined), @"value", DPJInt((int)(intptr_t)value), @"null",
                       said(pthread_cancel(NULL)), nil));
    int state = -5, type = -5, was = -5;
    const int s1 = pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &state);
    pthread_setcancelstate(state, &was);
    const int t1 = pthread_setcanceltype(PTHREAD_CANCEL_ASYNCHRONOUS, &type);
    pthread_setcanceltype(type, NULL);
    DPReport(c, "os.thread.cancelState", YES, nil,
             DPJObject(@"state", said(s1), @"was", DPJInt(state), @"disabledReads", DPJInt(was), @"type", said(t1), @"typeWas",
                       DPJInt(type), @"badState", said(pthread_setcancelstate(7, NULL)), @"badType",
                       said(pthread_setcanceltype(7, NULL)), nil));
}

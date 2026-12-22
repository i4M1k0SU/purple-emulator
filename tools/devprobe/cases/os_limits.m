// Stacks and the process's limits (O9): the main thread's stack by
// pthread_get_stacksize_np and _stackaddr_np, a thread's of each kind (a
// pthread made with no attributes, an NSThread, a global queue's worker),
// pthread_attr_t's defaults, getrlimit of each resource, and how many
// descriptors dup really gives before it is refused.
//
// Read, never set: no setrlimit. The descriptors dup makes are closed again
// at once, and no more than 1024 are asked for. A line is os.limits.<what>.

#import <Foundation/Foundation.h>
#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <sys/resource.h>
#include <unistd.h>

#import "devprobe.h"

// A stack as a thread sees its own: its size, whether its top is page
// aligned, whether the sp is inside it, and the sp's alignment.
static NSString *ownStack(void) {
    pthread_t self = pthread_self();
    const size_t size = pthread_get_stacksize_np(self);
    const uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(self);
    volatile char here = 0;
    const uintptr_t sp = (uintptr_t)&here;
    return DPJObject(@"size", DPJUInt(size), @"topPageAligned", DPJBool((top & 0xfff) == 0),
                     @"spInside", DPJBool(sp < top && sp >= top - size), @"mainThread",
                     DPJBool(pthread_main_np() != 0), nil);
}

static void *threadBody(void *arg) {
    NSString *__strong *out = (NSString *__strong *)arg;
    @autoreleasepool {
        *out = ownStack();
    }
    return NULL;
}

DP_CASE(os_limits_stacks, behaviour) {
    DPReport(c, "os.limits.stack.main", YES, nil, ownStack());

    // A pthread with no attributes, joined.
    NSString *made = nil;
    pthread_t t;
    const int r = pthread_create(&t, NULL, threadBody, &made);
    if (r == 0) pthread_join(t, NULL);
    DPReport(c, "os.limits.stack.pthread", r == 0, nil, made ?: @"null");

    // pthread_attr_t as pthread_attr_init leaves it.
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    size_t stacksize = 0, guardsize = 0;
    int detach = -1, scope = -1, inherit = -1, policy = -1;
    struct sched_param param = {0};
    pthread_attr_getstacksize(&attr, &stacksize);
    pthread_attr_getguardsize(&attr, &guardsize);
    pthread_attr_getdetachstate(&attr, &detach);
    pthread_attr_getscope(&attr, &scope);
    pthread_attr_getinheritsched(&attr, &inherit);
    pthread_attr_getschedpolicy(&attr, &policy);
    pthread_attr_getschedparam(&attr, &param);
    // And what each size it may be set to says: one below the minimum, one
    // not a multiple of a page.
    const int tooSmall = pthread_attr_setstacksize(&attr, PTHREAD_STACK_MIN - 4096);
    const int notPage = pthread_attr_setstacksize(&attr, PTHREAD_STACK_MIN + 100);
    pthread_attr_destroy(&attr);
    DPReport(c, "os.limits.pthread_attr", YES, nil,
             DPJObject(@"stacksize", DPJUInt(stacksize), @"guardsize", DPJUInt(guardsize), @"detachstate",
                       DPJInt(detach), @"scope", DPJInt(scope), @"inheritsched", DPJInt(inherit), @"policy",
                       DPJInt(policy), @"priority", DPJInt(param.sched_priority), @"PTHREAD_STACK_MIN",
                       DPJUInt(PTHREAD_STACK_MIN), @"setTooSmall", DPJInt(tooSmall), @"setNotPage", DPJInt(notPage),
                       @"min_priority", DPJInt(sched_get_priority_min(policy)), @"max_priority",
                       DPJInt(sched_get_priority_max(policy)), nil));

    // NSThread: its stackSize before it starts, and what the thread says.
    NSThread *thread = [NSThread new];
    const NSUInteger before = thread.stackSize;
    DPReport(c, "os.limits.NSThread", YES, nil,
             DPJObject(@"stackSizeOfNew", DPJUInt(before), @"stackSizeOfMain", DPJUInt([NSThread mainThread].stackSize),
                       @"stackSizeOfCurrent", DPJUInt([NSThread currentThread].stackSize), nil));

    DPHold(c);
    __block NSString *nsthread = nil, *worker = nil;
    NSThread *started = [[NSThread alloc] initWithTarget:[NSBlockOperation blockOperationWithBlock:^{
        nsthread = ownStack();
    }] selector:@selector(main) object:nil];
    [started start];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *s = ownStack();
        dispatch_async(dispatch_get_main_queue(), ^{ worker = s; });
    });
    DPAfter(c, 0.5, ^{
        DPReport(c, "os.limits.stack.NSThread", nsthread != nil, nil, nsthread ?: @"null");
        DPReport(c, "os.limits.stack.globalQueue", worker != nil, nil, worker ?: @"null");
        DPLetGo(c);
    });
}

DP_CASE(os_limits_rlimit, behaviour) {
    static const struct {
        const char *name;
        int which;
    } rows[] = {{"RLIMIT_CPU", RLIMIT_CPU},       {"RLIMIT_FSIZE", RLIMIT_FSIZE},   {"RLIMIT_DATA", RLIMIT_DATA},
                {"RLIMIT_STACK", RLIMIT_STACK},   {"RLIMIT_CORE", RLIMIT_CORE},     {"RLIMIT_AS", RLIMIT_AS},
                {"RLIMIT_RSS", RLIMIT_RSS},       {"RLIMIT_MEMLOCK", RLIMIT_MEMLOCK}, {"RLIMIT_NPROC", RLIMIT_NPROC},
                {"RLIMIT_NOFILE", RLIMIT_NOFILE}, {"unknown:42", 42}};
    for (size_t i = 0; i < sizeof rows / sizeof rows[0]; i++) {
        DPFence f;
        struct rlimit *rl = DPFenceArm(&f);
        errno = 0;
        const int r = getrlimit(rows[i].which, rl);
        const int e = r ? errno : 0;
        char name[64];
        snprintf(name, sizeof name, "os.limits.getrlimit:%s", rows[i].name);
        DPReport(c, name, r == 0, DPFenceHex(&f, sizeof *rl),
                 DPJObject(@"returned", DPJInt(r), @"errno", DPJInt(e),
                           @"cur", r == 0 ? (rl->rlim_cur == RLIM_INFINITY ? @"\"infinity\"" : DPJUInt(rl->rlim_cur)) : @"null",
                           @"max", r == 0 ? (rl->rlim_max == RLIM_INFINITY ? @"\"infinity\"" : DPJUInt(rl->rlim_max)) : @"null",
                           nil));
    }
    DPReport(c, "os.limits.getdtablesize", YES, nil, DPJObject(@"value", DPJInt(getdtablesize()), nil));

    // How many descriptors dup gives before EMFILE, up to 1024, all closed
    // again. Counted from the descriptors the process already holds.
    int fds[1024];
    int n = 0, e = 0;
    while (n < 1024) {
        const int fd = dup(STDERR_FILENO);
        if (fd < 0) {
            e = errno;
            break;
        }
        fds[n++] = fd;
    }
    const int highest = n ? fds[n - 1] : -1;
    for (int i = 0; i < n; i++) close(fds[i]);
    DPReport(c, "os.limits.dup", e == EMFILE, nil,
             DPJObject(@"refusedWith", DPJInt(e), @"highestDescriptor", DPJInt(highest), @"capped", DPJBool(n == 1024),
                       nil));
}

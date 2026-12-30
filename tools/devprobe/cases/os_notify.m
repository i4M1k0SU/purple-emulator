// notify(3): what an app hears of the notifications it posts itself, by each of the ways it can listen, and beside
// CoreFoundation's Darwin centre, which is the same broker. The names are the probe's own.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <notify.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>

#import "devprobe.h"

// A post goes by way of the system's daemon: it is given time to arrive.
static uint32_t posted(const char *name) {
    uint32_t status = notify_post(name);
    usleep(100000);
    return status;
}

static NSString *asked(int token, uint32_t expected) {
    int changed = -1;
    uint32_t status = notify_check(token, &changed);
    return status == expected ? [NSString stringWithFormat:@"%d", changed]
                              : [NSString stringWithFormat:@"status %u", status];
}

DP_CASE(os_notify_check, behaviour) {
    static const char *const name = "com.example.devprobe.check";
    int token = -1, other = -1;
    uint32_t status = notify_register_check(name, &token), second = notify_register_check(name, &other);
    DPReport(c, "os.notify.check.registered", YES, nil,
             DPJObject(@"status", DPJUInt(status), @"again", DPJUInt(second), @"a token below nought", DPJBool(token < 0),
                       @"a token of its own", DPJBool(token != other), nil));
    NSMutableArray *said = [NSMutableArray array];
    [said addObject:DPJStr(asked(token, 0))];
    [said addObject:DPJStr(asked(token, 0))];
    DPReport(c, "os.notify.check.beforeAnyPost", YES, nil, DPJArray(said));
    said = [NSMutableArray array];
    [said addObject:DPJUInt(posted(name))];
    [said addObject:DPJStr(asked(token, 0))];
    [said addObject:DPJStr(asked(token, 0))];
    posted(name);
    posted(name);
    [said addObject:DPJStr(asked(token, 0))];
    [said addObject:DPJStr(asked(token, 0))];
    DPReport(c, "os.notify.check.posted", YES, nil, DPJArray(said));
    uint64_t state = 99, seen = 99;
    uint32_t got = notify_get_state(token, &state), set = notify_set_state(token, 0x1234567890ull),
             again = notify_get_state(other, &seen);
    DPReport(c, "os.notify.state", YES, nil,
             DPJObject(@"statuses", DPJArray(@[ DPJUInt(got), DPJUInt(set), DPJUInt(again) ]), @"at first",
                       DPJStr([NSString stringWithFormat:@"%llx", state]), @"by the other token",
                       DPJStr([NSString stringWithFormat:@"%llx", seen]), nil));
    said = [NSMutableArray array];
    [said addObject:DPJUInt(notify_suspend(token))];
    posted(name);
    [said addObject:DPJStr(asked(token, 0))];
    [said addObject:DPJUInt(notify_resume(token))];
    [said addObject:DPJStr(asked(token, 0))];
    DPReport(c, "os.notify.check.suspended", YES, nil, DPJArray(said));
    said = [NSMutableArray array];
    [said addObject:DPJBool(notify_is_valid_token(token))];
    [said addObject:DPJUInt(notify_cancel(token))];
    [said addObject:DPJBool(notify_is_valid_token(token))];
    [said addObject:DPJUInt(notify_cancel(token))];
    [said addObject:DPJStr(asked(token, 0))];
    [said addObject:DPJBool(notify_is_valid_token(98765))];
    [said addObject:DPJUInt(notify_cancel(98765))];
    [said addObject:DPJUInt(notify_get_state(98765, &state))];
    DPReport(c, "os.notify.cancelled", YES, nil, DPJArray(said));
    notify_cancel(other);
    said = [NSMutableArray array];
    [said addObject:DPJUInt(notify_post(NULL))];
    [said addObject:DPJUInt(notify_post(""))];
    [said addObject:DPJUInt(notify_register_check(NULL, &token))];
    DPReport(c, "os.notify.noName", YES, nil, DPJArray(said));
}

static volatile int gRuns, gToken, gOffQueue;

DP_CASE(os_notify_dispatch, behaviour) {
    static const char *const name = "com.example.devprobe.dispatch";
    static char key;
    static int token;
    dispatch_queue_t queue = dispatch_queue_create("com.example.devprobe.notify", NULL);
    dispatch_queue_set_specific(queue, &key, &key, NULL);
    gRuns = gOffQueue = 0;
    uint32_t status = notify_register_dispatch(name, &token, queue, ^(int with) {
      gToken = with;
      if (dispatch_get_specific(&key) != &key) gOffQueue++;
      gRuns++;
    });
    DPReport(c, "os.notify.dispatch.registered", status == 0, nil, DPJUInt(status));
    DPAfter(c, 0.5, ^{
      DPReport(c, "os.notify.dispatch.beforeAnyPost", YES, nil, DPJInt(gRuns));
      gRuns = 0;
      notify_post(name);
      DPAfter(c, 0.5, ^{
        DPReport(c, "os.notify.dispatch.posted", YES, nil,
                 DPJObject(@"runs", DPJInt(gRuns), @"told its token", DPJBool(gToken == token), @"off its queue",
                           DPJInt(gOffQueue), nil));
        gRuns = 0;
        for (int i = 0; i < 3; i++) {
            notify_post(name);
            usleep(100000);
        }
        DPAfter(c, 0.5, ^{
          DPReport(c, "os.notify.dispatch.postedThrice", YES, nil, DPJInt(gRuns));
          gRuns = 0;
          notify_suspend(token);
          notify_post(name);
          notify_post(name);
          DPAfter(c, 0.5, ^{
            int held = gRuns;
            notify_resume(token);
            DPAfter(c, 0.5, ^{
              DPReport(c, "os.notify.dispatch.suspended", YES, nil,
                       DPJObject(@"meanwhile", DPJInt(held), @"once resumed", DPJInt(gRuns), nil));
              gRuns = 0;
              notify_cancel(token);
              notify_post(name);
              DPAfter(c, 0.5, ^{
                DPReport(c, "os.notify.dispatch.cancelled", YES, nil, DPJInt(gRuns));
              });
            });
          });
        });
      });
    });
}

static volatile int gSignalled;
static void signalled(int number) { gSignalled = gSignalled * 100 + number; }

DP_CASE(os_notify_elsewhere, behaviour) {
    static const char *const name = "com.example.devprobe.elsewhere";
    static int fd = -1, byfd, reused, bysignal, byport;
    static mach_port_t port;
    static int ends[2];
    uint32_t status = notify_register_file_descriptor(name, &fd, 0, &byfd);
    pipe(ends);
    int given = ends[1];
    uint32_t again = notify_register_file_descriptor(name, &given, NOTIFY_REUSE, &reused);
    signal(SIGUSR2, signalled);
    uint32_t sig = notify_register_signal(name, SIGUSR2, &bysignal);
    uint32_t mach = notify_register_mach_port(name, &port, 0, &byport);
    DPReport(c, "os.notify.elsewhere.registered", YES, nil,
             DPJArray(@[ DPJUInt(status), DPJUInt(again), DPJUInt(sig), DPJUInt(mach) ]));
    fcntl(fd, F_SETFL, O_NONBLOCK);
    fcntl(ends[0], F_SETFL, O_NONBLOCK);
    DPAfter(c, 0.3, ^{
      int32_t word = 0;
      ssize_t early = read(fd, &word, 4);
      int before = gSignalled;
      notify_post(name);
      DPAfter(c, 0.5, ^{
        int32_t first = 0, second = 0;
        ssize_t a = read(fd, &first, 4), b = read(ends[0], &second, 4);
        struct {
            mach_msg_header_t header;
            char rest[256];
        } message = {{0}};
        kern_return_t came = mach_msg(&message.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof message, port, 100, 0);
        DPReport(c, "os.notify.elsewhere.descriptor", YES, nil,
                 DPJObject(@"before", DPJInt(early), @"bytes", DPJInt(a), @"names its token",
                           DPJBool((int)ntohl(first) == byfd), @"bytes in the one given", DPJInt(b), @"names that token",
                           DPJBool((int)ntohl(second) == reused), nil));
        DPReport(c, "os.notify.elsewhere.signal", YES, nil,
                 DPJArray(@[ DPJInt(before), DPJInt(gSignalled) ]));
        DPReport(c, "os.notify.elsewhere.port", YES, nil,
                 DPJObject(@"received", DPJInt(came), @"names its token", DPJBool(message.header.msgh_id == byport), nil));
        notify_cancel(byfd);
        int open = fcntl(fd, F_GETFD);
        DPReport(c, "os.notify.elsewhere.descriptorCancelled", YES, nil, DPJBool(open >= 0));
        notify_cancel(reused);
        notify_cancel(bysignal);
        notify_cancel(byport);
        signal(SIGUSR2, SIG_DFL);
      });
    });
}

static volatile int gCentre;
static void centre(CFNotificationCenterRef from, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    gCentre++;
}

DP_CASE(os_notify_centre, behaviour) {
    static int token;
    notify_register_check("com.example.devprobe.centre", &token);
    int drained;
    notify_check(token, &drained);
    CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(darwin, &gCentre, centre, CFSTR("com.example.devprobe.centre"), NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    notify_post("com.example.devprobe.centre");
    DPAfter(c, 0.5, ^{
      int heard = gCentre;
      NSString *own = asked(token, 0);
      CFNotificationCenterPostNotification(darwin, CFSTR("com.example.devprobe.centre"), NULL, NULL, true);
      DPAfter(c, 0.5, ^{
        DPReport(c, "os.notify.centre", YES, nil,
                 DPJObject(@"the centre hears notify_post", DPJInt(heard), @"the token too", DPJStr(own),
                           @"the centre hears its own", DPJInt(gCentre - heard), @"and the token that",
                           DPJStr(asked(token, 0)), nil));
        CFNotificationCenterRemoveEveryObserver(darwin, &gCentre);
        notify_cancel(token);
      });
    });
}

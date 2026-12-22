// The clocks (O11): mach_timebase_info, how fast each clock runs against
// the others over the same third of a second (the ratio, to two places --
// the values themselves are another on every run), whether the clocks that
// count from boot agree with each other and with kern.boottime, how short a
// sleep of a microsecond really is, and which of the clock functions of
// later systems are there to be found by name (clock_gettime is iOS 10's).
//
// The device's are those of its model (24 MHz on the A6), so these are
// device lines: Purple Emulator is to answer as a clock of its own that
// agrees with itself. A line is os.clock.<what>.

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach_time.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#import "devprobe.h"

typedef struct {
    uint64_t mach;
    double media;
    double cf;
    double date;
    double gtod;
    double uptime;
    time_t seconds;
} DPClocks;

// A count of the clock as a double, by its two halves: a conversion of the
// 64 bits at once is a call to ___floatundidf, a compiler helper this file
// does not lean on (libc_helpers.m asks whether the system has it).
static double countAsDouble(uint64_t v) {
    return (double)(uint32_t)(v >> 32) * 4294967296.0 + (double)(uint32_t)v;
}

static double secondsOfDay(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + tv.tv_usec / 1e6;
}

static DPClocks readClocks(void) {
    DPClocks k;
    k.mach = mach_absolute_time();
    k.media = CACurrentMediaTime();
    k.cf = CFAbsoluteTimeGetCurrent();
    k.date = [NSDate timeIntervalSinceReferenceDate];
    k.gtod = secondsOfDay();
    k.uptime = [NSProcessInfo processInfo].systemUptime;
    k.seconds = time(NULL);
    return k;
}

static NSString *ratio(double a, double b) {
    if (b <= 0) return @"null";
    return DPJStr([NSString stringWithFormat:@"%.2f", a / b]);
}

DP_CASE(os_clocks, device) {
    mach_timebase_info_data_t tb = {0, 0};
    const kern_return_t kr = mach_timebase_info(&tb);
    DPReport(c, "os.clock.mach_timebase_info", kr == KERN_SUCCESS, nil,
             DPJObject(@"returned", DPJInt(kr), @"numer", DPJUInt(tb.numer), @"denom", DPJUInt(tb.denom), nil));

    const DPClocks a = readClocks();
    const double machSeconds = tb.denom ? countAsDouble(a.mach) * tb.numer / tb.denom / 1e9 : 0;
    struct timeval boot = {0, 0};
    size_t len = sizeof boot;
    int mib[2] = {CTL_KERN, KERN_BOOTTIME};
    const int br = sysctl(mib, 2, &boot, &len, NULL, 0);
    const double sinceBoot = a.gtod - ((double)boot.tv_sec + boot.tv_usec / 1e6);
    DPReport(c, "os.clock.agreement", YES, nil,
             DPJObject(@"mediaIsMach", DPJBool(fabs(a.media - machSeconds) < 0.01),
                       @"uptimeIsMedia", DPJBool(fabs(a.uptime - a.media) < 0.01),
                       @"cfIsDate", DPJBool(fabs(a.cf - a.date) < 0.01),
                       @"cfIsTimeOfDay", DPJBool(fabs(a.cf + kCFAbsoluteTimeIntervalSince1970 - a.gtod) < 0.01),
                       @"timeIsTimeOfDay", DPJBool(fabs((double)a.seconds - a.gtod) <= 1.0),
                       @"bootTimeAndMach",
                       br == 0 ? DPJBool(fabs(sinceBoot - machSeconds) < 2.0) : @"null",
                       @"machAfter2010", DPJBool(a.gtod > 1262304000.0), nil));

    // The rates, against gettimeofday, over a third of a second the main
    // queue is free in.
    DPAfter(c, 0.33, ^{
        const DPClocks b = readClocks();
        const double wall = b.gtod - a.gtod;
        const double mach = tb.denom ? countAsDouble(b.mach - a.mach) * tb.numer / tb.denom / 1e9 : 0;
        DPReport(c, "os.clock.rates", wall > 0.2, nil,
                 DPJObject(@"mach", ratio(mach, wall), @"CACurrentMediaTime", ratio(b.media - a.media, wall),
                           @"CFAbsoluteTimeGetCurrent", ratio(b.cf - a.cf, wall),
                           @"NSDate", ratio(b.date - a.date, wall), @"systemUptime", ratio(b.uptime - a.uptime, wall),
                           nil));
    });

    // The shortest of five sleeps of a microsecond, and of a nanosecond, by
    // the bucket it falls in.
    NSString *(^bucket)(double) = ^NSString *(double s) {
        return DPJStr(s < 50e-6 ? @"<50us" : s < 200e-6 ? @"<200us" : s < 1e-3 ? @"<1ms" : s < 20e-3 ? @"<20ms" : @">=20ms");
    };
    double shortestU = 1e9, shortestN = 1e9;
    for (int i = 0; i < 5; i++) {
        uint64_t t0 = mach_absolute_time();
        usleep(1);
        uint64_t t1 = mach_absolute_time();
        const struct timespec ns = {0, 1};
        nanosleep(&ns, NULL);
        uint64_t t2 = mach_absolute_time();
        const double u = tb.denom ? countAsDouble(t1 - t0) * tb.numer / tb.denom / 1e9 : 0;
        const double n = tb.denom ? countAsDouble(t2 - t1) * tb.numer / tb.denom / 1e9 : 0;
        if (u < shortestU) shortestU = u;
        if (n < shortestN) shortestN = n;
    }
    DPReport(c, "os.clock.shortestSleep", YES, nil,
             DPJObject(@"usleep:1", bucket(shortestU), @"nanosleep:1", bucket(shortestN), nil));

    // Which functions of later systems the name finds.
    static const char *const names[] = {"clock_gettime", "clock_gettime_nsec_np", "clock_getres",
                                        "mach_continuous_time", "mach_approximate_time", "mach_absolute_time",
                                        "CACurrentMediaTime", "gettimeofday"};
    NSMutableArray *found = [NSMutableArray array];
    for (size_t i = 0; i < sizeof names / sizeof names[0]; i++)
        [found addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(names[i]), DPJBool(DPSym(names[i]) != NULL)]];
    DPReport(c, "os.clock.byName", YES, nil, [NSString stringWithFormat:@"{%@}", [found componentsJoinedByString:@","]]);
    DPReport(c, "os.clock.CLOCKS_PER_SEC", YES, nil,
             DPJObject(@"CLOCKS_PER_SEC", DPJInt(CLOCKS_PER_SEC), @"clockRuns", DPJBool(clock() > 0), nil));
}

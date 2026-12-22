// What the machine and the system say they are (O4): sysctl by name and by
// number, uname, host_info, the page size by each of its routes, sysconf,
// NSProcessInfo and NXGetLocalArchInfo. NSProcessInfo's hostName is not
// asked: it may ask the network for the name.
//
// Each sysctl name is asked for its length (oldp NULL), then read into a
// buffer eight bytes longer than that length, 0xA5 all through, so a write
// past the value shows; what it returned, errno, the length before and
// after, and the value: a string as it is, a number as the integer of the
// width it came in, anything else as its bytes. A number is asked again
// into four bytes (what a caller reading hw.memsize into an int gets), and
// a string into four bytes (ENOMEM, and what was written of it).
//
// The values of the model -- hw.* and host_info's -- are device lines, the
// iPhone 5's to be read for their shape and their agreement with each
// other, not copied: Purple Emulator answers as the model it says it is.
// The system's own answers -- kern.*, uname, sysconf, the shapes of the
// calls -- are behaviour, iOS 9's. The owner's values are said by their
// shape alone: the host name (DPJMasked), the boot time (its length and
// whether it is a time), the stack's top (whether there is one and how it
// is aligned).
//
// Nothing is written: no new value is passed to sysctl. A line is
// os.sysctl.<name>, os.sysctl.mib:<numbers>, os.uname.<field>,
// os.host_info.<what>, os.sysconf.<name> or os.processInfo.<what>.

#import <Foundation/Foundation.h>
#include <errno.h>
#include <mach-o/arch.h>
#include <mach/mach.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/utsname.h>
#include <unistd.h>

#import "devprobe.h"

typedef enum { DPString, DPNumber, DPBytes, DPMaskedString, DPBootTime, DPAddress } DPSysctlType;

// A value as its type says, from the bytes a call wrote.
static NSString *sysctlValue(const unsigned char *buf, size_t length, DPSysctlType type) {
    switch (type) {
    case DPString:
        return DPJStr([[NSString alloc] initWithBytes:buf length:strnlen((const char *)buf, length)
                                             encoding:NSUTF8StringEncoding]);
    case DPMaskedString:
        return DPJMasked([[NSString alloc] initWithBytes:buf length:strnlen((const char *)buf, length)
                                                encoding:NSUTF8StringEncoding]);
    case DPNumber:
        if (length == 4) {
            int32_t v;
            memcpy(&v, buf, 4);
            return DPJInt(v);
        }
        if (length == 8) {
            int64_t v;
            memcpy(&v, buf, 8);
            return DPJInt(v);
        }
        return DPJStr(DPHex(buf, length));
    case DPBootTime: {
        // Seconds and microseconds, of the width the caller's timeval has:
        // whether they read as a time since 2010 and a part of a second.
        if (length != 8) return DPJObject(@"length", DPJUInt(length), nil);
        uint32_t w[2];
        memcpy(w, buf, 8);
        return DPJObject(@"length", DPJUInt(length), @"secondsSince2010", DPJBool(w[0] > 1262304000u),
                         @"microsecondsUnderOne", DPJBool(w[1] < 1000000u), nil);
    }
    case DPAddress: {
        uint64_t v = 0;
        (memcpy)(&v, buf, length < 8 ? length : 8);
        return DPJObject(@"length", DPJUInt(length), @"nonzero", DPJBool(v != 0),
                         @"pageAligned", DPJBool((v & 0xfff) == 0), nil);
    }
    case DPBytes:
        return DPJStr(DPHex(buf, length));
    }
    return @"null";
}

// One name: its length, its value, and the value into four bytes.
static void askName(DPCase *c, const char *name, DPSysctlType type) {
    size_t asked = 0;
    errno = 0;
    const int r1 = sysctlbyname(name, NULL, &asked, NULL, 0);
    const int e1 = r1 ? errno : 0;
    unsigned char buf[1032];
    memset(buf, 0xA5, sizeof buf);
    size_t cap = r1 == 0 && asked + 8 <= 1024 ? asked + 8 : 1024;
    size_t got = cap;
    errno = 0;
    const int r2 = sysctlbyname(name, buf, &got, NULL, 0);
    const int e2 = r2 ? errno : 0;
    const BOOL pastClean = got < cap ? buf[got] == 0xA5 : YES;

    NSString *four = @"null";
    if (r2 == 0 && type != DPBytes) {
        DPFence f;
        unsigned char *slot = DPFenceArm(&f);
        size_t len4 = 4;
        errno = 0;
        const int r4 = sysctlbyname(name, slot, &len4, NULL, 0);
        const int e4 = r4 ? errno : 0;
        const BOOL privateValue = type == DPMaskedString || type == DPBootTime || type == DPAddress;
        four = DPJObject(@"returned", DPJInt(r4), @"errno", DPJInt(e4), @"length", DPJUInt(len4),
                         @"bytes", privateValue ? @"null" : DPJStr(DPFenceHex(&f, 4)), nil);
    }
    char line[96];
    snprintf(line, sizeof line, "os.sysctl.%s", name);
    DPReport(c, line, r2 == 0, nil,
             DPJObject(@"lengthOnly", DPJArray(@[ DPJInt(r1), DPJInt(e1), DPJUInt(asked) ]), @"returned", DPJInt(r2),
                       @"errno", DPJInt(e2), @"length", DPJUInt(got), @"pastClean", DPJBool(pastClean),
                       @"value", r2 == 0 ? sysctlValue(buf, got, type) : @"null", @"intoFour", four, nil));
}

DP_CASE(os_sysctl_hw, device) {
    static const struct {
        const char *name;
        DPSysctlType type;
    } names[] = {
        {"hw.machine", DPString},         {"hw.model", DPString},          {"hw.ncpu", DPNumber},
        {"hw.activecpu", DPNumber},       {"hw.availcpu", DPNumber},       {"hw.physicalcpu", DPNumber},
        {"hw.physicalcpu_max", DPNumber}, {"hw.logicalcpu", DPNumber},     {"hw.logicalcpu_max", DPNumber},
        {"hw.packages", DPNumber},        {"hw.memsize", DPNumber},        {"hw.physmem", DPNumber},
        {"hw.usermem", DPNumber},         {"hw.pagesize", DPNumber},       {"hw.byteorder", DPNumber},
        {"hw.cachelinesize", DPNumber},   {"hw.l1icachesize", DPNumber},   {"hw.l1dcachesize", DPNumber},
        {"hw.l2cachesize", DPNumber},     {"hw.l3cachesize", DPNumber},    {"hw.cpufrequency", DPNumber},
        {"hw.cpufrequency_max", DPNumber}, {"hw.cpufrequency_min", DPNumber}, {"hw.busfrequency", DPNumber},
        {"hw.busfrequency_max", DPNumber}, {"hw.tbfrequency", DPNumber},   {"hw.cputype", DPNumber},
        {"hw.cpusubtype", DPNumber},      {"hw.cputhreadtype", DPNumber},  {"hw.cpufamily", DPNumber},
        {"hw.cpu64bit_capable", DPNumber}, {"hw.optional.floatingpoint", DPNumber},
        {"hw.optional.neon", DPNumber},   {"hw.optional.neon_hpfp", DPNumber}, {"hw.optional.neon_fp16", DPNumber},
        {"hw.optional.watchpoint", DPNumber}, {"hw.optional.breakpoint", DPNumber},
        {"hw.optional.armv8_crc32", DPNumber}, {"hw.optional.armv8_1_atomics", DPNumber},
        {"hw.optional.64bitops", DPNumber}, {"hw.optional.mmx", DPNumber}, {"hw.vectorunit", DPNumber},
        {"hw.epoch", DPNumber},           {"hw.targettype", DPString},
    };
    for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) askName(c, names[i].name, names[i].type);
}

DP_CASE(os_sysctl_kern, behaviour) {
    static const struct {
        const char *name;
        DPSysctlType type;
    } names[] = {
        {"kern.ostype", DPString},        {"kern.osrelease", DPString},     {"kern.osrevision", DPNumber},
        {"kern.version", DPString},       {"kern.osversion", DPString},     {"kern.osproductversion", DPString},
        {"kern.hostname", DPMaskedString}, {"kern.boottime", DPBootTime},   {"kern.maxproc", DPNumber},
        {"kern.maxprocperuid", DPNumber}, {"kern.maxfiles", DPNumber},      {"kern.maxfilesperproc", DPNumber},
        {"kern.argmax", DPNumber},        {"kern.ngroups", DPNumber},       {"kern.posix1version", DPNumber},
        {"kern.clockrate", DPBytes},      {"kern.usrstack", DPAddress},     {"kern.usrstack64", DPAddress},
        {"kern.securelevel", DPNumber},   {"kern.job_control", DPNumber},   {"kern.saved_ids", DPNumber},
        {"kern.hz", DPNumber},            {"kern.stack_size", DPNumber},    {"kern.stack_depth_max", DPNumber},
        {"kern.osenvironment", DPString}, {"devprobe.nothing", DPNumber},   {"hw", DPBytes},
        {"hw.optional", DPBytes},
    };
    for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) askName(c, names[i].name, names[i].type);
}

// The same questions by number, and what sysctlnametomib makes of a name.
DP_CASE(os_sysctl_mib, behaviour) {
    static const struct {
        const char *what;
        int mib[2];
        DPSysctlType type;
    } rows[] = {
        {"hw.machine", {CTL_HW, HW_MACHINE}, DPString},     {"hw.model", {CTL_HW, HW_MODEL}, DPString},
        {"hw.ncpu", {CTL_HW, HW_NCPU}, DPNumber},           {"hw.byteorder", {CTL_HW, HW_BYTEORDER}, DPNumber},
        {"hw.physmem", {CTL_HW, HW_PHYSMEM}, DPNumber},     {"hw.usermem", {CTL_HW, HW_USERMEM}, DPNumber},
        {"hw.pagesize", {CTL_HW, HW_PAGESIZE}, DPNumber},   {"hw.memsize", {CTL_HW, HW_MEMSIZE}, DPNumber},
        {"hw.availcpu", {CTL_HW, HW_AVAILCPU}, DPNumber},   {"hw.cpufrequency", {CTL_HW, HW_CPU_FREQ}, DPNumber},
        {"hw.busfrequency", {CTL_HW, HW_BUS_FREQ}, DPNumber}, {"hw.cachelinesize", {CTL_HW, HW_CACHELINE}, DPNumber},
        {"hw.l1icachesize", {CTL_HW, HW_L1ICACHESIZE}, DPNumber}, {"hw.l1dcachesize", {CTL_HW, HW_L1DCACHESIZE}, DPNumber},
        {"hw.l2cachesize", {CTL_HW, HW_L2CACHESIZE}, DPNumber}, {"hw.tbfrequency", {CTL_HW, HW_TB_FREQ}, DPNumber},
        {"kern.ostype", {CTL_KERN, KERN_OSTYPE}, DPString}, {"kern.osrelease", {CTL_KERN, KERN_OSRELEASE}, DPString},
        {"kern.osrevision", {CTL_KERN, KERN_OSREV}, DPNumber}, {"kern.version", {CTL_KERN, KERN_VERSION}, DPString},
        {"kern.maxproc", {CTL_KERN, KERN_MAXPROC}, DPNumber}, {"kern.maxfiles", {CTL_KERN, KERN_MAXFILES}, DPNumber},
        {"kern.argmax", {CTL_KERN, KERN_ARGMAX}, DPNumber}, {"kern.hostname", {CTL_KERN, KERN_HOSTNAME}, DPMaskedString},
        {"kern.boottime", {CTL_KERN, KERN_BOOTTIME}, DPBootTime},
        {"kern.osversion", {CTL_KERN, KERN_OSVERSION}, DPString}, {"kern.ngroups", {CTL_KERN, KERN_NGROUPS}, DPNumber},
        {"kern.posix1version", {CTL_KERN, KERN_POSIX1}, DPNumber}, {"kern.usrstack", {CTL_KERN, KERN_USRSTACK32}, DPAddress},
    };
    for (size_t i = 0; i < sizeof rows / sizeof rows[0]; i++) {
        int mib[2] = {rows[i].mib[0], rows[i].mib[1]};
        size_t asked = 0;
        errno = 0;
        const int r1 = sysctl(mib, 2, NULL, &asked, NULL, 0);
        const int e1 = r1 ? errno : 0;
        unsigned char buf[1032];
        memset(buf, 0xA5, sizeof buf);
        size_t cap = r1 == 0 && asked + 8 <= 1024 ? asked + 8 : 1024;
        size_t got = cap;
        errno = 0;
        const int r2 = sysctl(mib, 2, buf, &got, NULL, 0);
        const int e2 = r2 ? errno : 0;
        char line[96];
        snprintf(line, sizeof line, "os.sysctl.mib:%d,%d(%s)", mib[0], mib[1], rows[i].what);
        DPReport(c, line, r2 == 0, nil,
                 DPJObject(@"lengthOnly", DPJArray(@[ DPJInt(r1), DPJInt(e1), DPJUInt(asked) ]), @"returned",
                           DPJInt(r2), @"errno", DPJInt(e2), @"length", DPJUInt(got),
                           @"value", r2 == 0 ? sysctlValue(buf, got, rows[i].type) : @"null", nil));
    }

    static const char *const names[] = {"hw.machine", "hw.ncpu", "hw.memsize", "hw.cputype", "hw.cpusubtype",
                                        "hw.cpufamily", "hw.optional.neon", "kern.osversion", "kern.osrelease",
                                        "devprobe.nothing"};
    for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) {
        int mib[CTL_MAXNAME];
        memset(mib, 0xA5, sizeof mib);
        size_t n = CTL_MAXNAME;
        errno = 0;
        const int r = sysctlnametomib(names[i], mib, &n);
        const int e = r ? errno : 0;
        NSMutableArray *numbers = [NSMutableArray array];
        for (size_t k = 0; r == 0 && k < n && k < CTL_MAXNAME; k++) [numbers addObject:DPJInt(mib[k])];
        char line[96];
        snprintf(line, sizeof line, "os.sysctl.nametomib:%s", names[i]);
        DPReport(c, line, r == 0, nil,
                 DPJObject(@"returned", DPJInt(r), @"errno", DPJInt(e), @"count", DPJUInt(n),
                           @"mib", DPJArray(numbers), nil));
    }
}

// The process's own kinfo_proc, as a check for a debugger reads it: its
// size, the flag P_TRACED, the name and the pid in it.
DP_CASE(os_sysctl_proc, behaviour) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    size_t asked = 0;
    errno = 0;
    const int r1 = sysctl(mib, 4, NULL, &asked, NULL, 0);
    const int e1 = r1 ? errno : 0;
    struct kinfo_proc info;
    unsigned char *raw = (unsigned char *)&info;
    memset(&info, 0xA5, sizeof info);
    size_t got = sizeof info;
    errno = 0;
    const int r2 = sysctl(mib, 4, &info, &got, NULL, 0);
    const int e2 = r2 ? errno : 0;
    size_t nonzero = 0;
    for (size_t i = 0; i < got && i < sizeof info; i++) nonzero += raw[i] != 0;
    char comm[MAXCOMLEN + 1];
    (memcpy)(comm, info.kp_proc.p_comm, MAXCOMLEN);
    comm[MAXCOMLEN] = 0;
    DPReport(c, "os.sysctl.mib:kern.proc.pid", r2 == 0, nil,
             DPJObject(@"lengthOnly", DPJArray(@[ DPJInt(r1), DPJInt(e1), DPJUInt(asked) ]), @"returned", DPJInt(r2),
                       @"errno", DPJInt(e2), @"length", DPJUInt(got), @"sizeofHere", DPJUInt(sizeof info),
                       @"nonzeroBytes", DPJBool(nonzero > 0), @"traced", DPJBool((info.kp_proc.p_flag & P_TRACED) != 0),
                       @"pidIsOwn", DPJBool(info.kp_proc.p_pid == getpid()), @"comm", DPJCStr(comm),
                       @"ppidIsOne", DPJBool(info.kp_eproc.e_ppid == 1), nil));
}

DP_CASE(os_uname, behaviour) {
    struct utsname u;
    memset(&u, 0xA5, sizeof u);
    errno = 0;
    const int r = uname(&u);
    const int e = r ? errno : 0;
    DPReport(c, "os.uname", r == 0, nil,
             DPJObject(@"returned", DPJInt(r), @"errno", DPJInt(e), @"sysname", DPJCStr(u.sysname),
                       @"nodename", DPJMasked([NSString stringWithUTF8String:u.nodename]),
                       @"release", DPJCStr(u.release), @"version", DPJCStr(u.version),
                       @"machine", DPJCStr(u.machine), nil));
    char host[300];
    memset(host, 0xA5, sizeof host);
    const int hr = gethostname(host, sizeof host);
    host[sizeof host - 1] = 0;
    char shortHost[4];
    memset(shortHost, 0xA5, sizeof shortHost);
    errno = 0;
    const int sr = gethostname(shortHost, sizeof shortHost);
    const int se = sr ? errno : 0;
    DPReport(c, "os.gethostname", hr == 0, nil,
             DPJObject(@"returned", DPJInt(hr), @"name", hr == 0 ? DPJMasked([NSString stringWithUTF8String:host]) : @"null",
                       @"intoFour", DPJArray(@[ DPJInt(sr), DPJInt(se), DPJBool(memchr(shortHost, 0, 4) != NULL) ]),
                       nil));
}

// host_info's basic answer, the page sizes and the architecture.
DP_CASE(os_host_info, device) {
    mach_port_t host = mach_host_self();
    natural_t words[16];
    memset(words, 0xA5, sizeof words);
    mach_msg_type_number_t count = HOST_BASIC_INFO_COUNT;
    const kern_return_t kr = host_info(host, HOST_BASIC_INFO, (host_info_t)words, &count);
    NSMutableArray *ws = [NSMutableArray array];
    for (int i = 0; i < 14; i++) [ws addObject:DPJHex32(words[i])];
    DPReport(c, "os.host_info.basic", kr == KERN_SUCCESS, nil,
             DPJObject(@"returned", DPJInt(kr), @"count", DPJUInt(count), @"countAsked", DPJUInt(HOST_BASIC_INFO_COUNT),
                       @"words", DPJArray(ws), nil));

    memset(words, 0xA5, sizeof words);
    count = 5;  // the count of the struct before cpu_threadtype, the kernel's HOST_BASIC_INFO_OLD_COUNT
    const kern_return_t kro = host_info(host, HOST_BASIC_INFO, (host_info_t)words, &count);
    [ws removeAllObjects];
    for (int i = 0; i < 7; i++) [ws addObject:DPJHex32(words[i])];
    DPReport(c, "os.host_info.basic:oldCount", kro == KERN_SUCCESS, nil,
             DPJObject(@"returned", DPJInt(kro), @"count", DPJUInt(count), @"words", DPJArray(ws), nil));

    vm_size_t hostPage = 0xA5A5A5A5;
    const kern_return_t kp = host_page_size(host, &hostPage);
    void *kernelPage = DPSym("vm_kernel_page_size");
    DPReport(c, "os.pagesize", kp == KERN_SUCCESS, nil,
             DPJObject(@"host_page_size", DPJArray(@[ DPJInt(kp), DPJUInt(hostPage) ]),
                       @"vm_page_size", DPJUInt(vm_page_size), @"getpagesize", DPJInt(getpagesize()),
                       @"sysconf", DPJInt(sysconf(_SC_PAGESIZE)),
                       @"vm_kernel_page_size", kernelPage ? DPJUInt(*(vm_size_t *)kernelPage) : @"null", nil));
    mach_port_deallocate(mach_task_self(), host);

    const NXArchInfo *(*local)(void) = (const NXArchInfo *(*)(void))DPSym("NXGetLocalArchInfo");
    const NXArchInfo *arch = local ? local() : NULL;
    if (!local) DPSkip(c, "os.NXGetLocalArchInfo", "no NXGetLocalArchInfo");
    else
        DPReport(c, "os.NXGetLocalArchInfo", arch != NULL, nil,
                 arch ? DPJObject(@"name", DPJCStr(arch->name), @"cputype", DPJInt(arch->cputype),
                                  @"cpusubtype", DPJInt(arch->cpusubtype), @"byteorder", DPJInt(arch->byteorder),
                                  @"description", DPJCStr(arch->description), nil)
                      : @"null");

    NSProcessInfo *pi = [NSProcessInfo processInfo];
    DPReport(c, "os.processInfo.machine", YES, nil,
             DPJObject(@"processorCount", DPJUInt(pi.processorCount), @"activeProcessorCount",
                       DPJUInt(pi.activeProcessorCount), @"physicalMemory", DPJUInt(pi.physicalMemory), nil));
    static const struct {
        const char *name;
        int which;
    } device[] = {{"_SC_NPROCESSORS_CONF", _SC_NPROCESSORS_CONF}, {"_SC_NPROCESSORS_ONLN", _SC_NPROCESSORS_ONLN},
                  {"_SC_PHYS_PAGES", _SC_PHYS_PAGES}};
    for (size_t i = 0; i < sizeof device / sizeof device[0]; i++) {
        errno = 0;
        const long v = sysconf(device[i].which);
        char line[64];
        snprintf(line, sizeof line, "os.sysconf.%s", device[i].name);
        DPReport(c, line, v != -1, nil, DPJObject(@"value", DPJInt(v), @"errno", DPJInt(v == -1 ? errno : 0), nil));
    }
}

DP_CASE(os_sysconf, behaviour) {
    static const struct {
        const char *name;
        int which;
    } rows[] = {
        {"_SC_PAGESIZE", _SC_PAGESIZE},         {"_SC_PAGE_SIZE", _SC_PAGE_SIZE},
        {"_SC_OPEN_MAX", _SC_OPEN_MAX},         {"_SC_ARG_MAX", _SC_ARG_MAX},
        {"_SC_CLK_TCK", _SC_CLK_TCK},           {"_SC_CHILD_MAX", _SC_CHILD_MAX},
        {"_SC_THREAD_STACK_MIN", _SC_THREAD_STACK_MIN}, {"_SC_THREAD_KEYS_MAX", _SC_THREAD_KEYS_MAX},
        {"_SC_THREAD_THREADS_MAX", _SC_THREAD_THREADS_MAX}, {"_SC_LINE_MAX", _SC_LINE_MAX},
        {"_SC_HOST_NAME_MAX", _SC_HOST_NAME_MAX}, {"_SC_LOGIN_NAME_MAX", _SC_LOGIN_NAME_MAX},
        {"_SC_IOV_MAX", _SC_IOV_MAX},           {"_SC_NGROUPS_MAX", _SC_NGROUPS_MAX},
        {"_SC_STREAM_MAX", _SC_STREAM_MAX},     {"_SC_TZNAME_MAX", _SC_TZNAME_MAX},
        {"_SC_ATEXIT_MAX", _SC_ATEXIT_MAX},     {"_SC_SEM_NSEMS_MAX", _SC_SEM_NSEMS_MAX},
        {"_SC_VERSION", _SC_VERSION},           {"_SC_THREADS", _SC_THREADS},
        {"_SC_MONOTONIC_CLOCK", _SC_MONOTONIC_CLOCK}, {"_SC_TIMERS", _SC_TIMERS},
        {"_SC_GETPW_R_SIZE_MAX", _SC_GETPW_R_SIZE_MAX}, {"_SC_SYMLOOP_MAX", _SC_SYMLOOP_MAX},
        {"_SC_RTSIG_MAX", _SC_RTSIG_MAX},       {"_SC_SIGQUEUE_MAX", _SC_SIGQUEUE_MAX},
        {"_SC_XOPEN_VERSION", _SC_XOPEN_VERSION}, {"unknown:9999", 9999},
    };
    for (size_t i = 0; i < sizeof rows / sizeof rows[0]; i++) {
        errno = 0;
        const long v = sysconf(rows[i].which);
        const int e = errno;
        char line[64];
        snprintf(line, sizeof line, "os.sysconf.%s", rows[i].name);
        DPReport(c, line, v != -1, nil, DPJObject(@"value", DPJInt(v), @"errno", DPJInt(e), nil));
    }

    NSProcessInfo *pi = [NSProcessInfo processInfo];
    NSOperatingSystemVersion v = pi.operatingSystemVersion;
    DPReport(c, "os.processInfo.system", YES, nil,
             DPJObject(@"operatingSystemVersionString", DPJStr(pi.operatingSystemVersionString),
                       @"operatingSystemVersion", DPJArray(@[ DPJInt(v.majorVersion), DPJInt(v.minorVersion),
                                                               DPJInt(v.patchVersion) ]),
                       @"operatingSystem", DPJUInt([pi operatingSystem]),
                       @"operatingSystemName", DPJStr([pi operatingSystemName]), nil));
}

// What the process is told about itself (O12): the names in its
// environment, in their order, each value by its shape alone; its
// arguments, by their shapes; who it runs as; what its standard
// descriptors are; its umask, its descriptor table and whether it is
// set-uid; its parent; and NSProcessInfo's view of the same.
//
// An app in /Applications on a jailbroken device runs outside the sandbox,
// so its HOME, TMPDIR and paths are not an App Store app's: no path is said
// as it is, only whether it is there and its shape. umask is read by
// setting it and putting it back at once. A line is os.process.<what>.

#import <Foundation/Foundation.h>
#include <crt_externs.h>
#include <errno.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#import "devprobe.h"

DP_CASE(os_process_environment, behaviour) {
    char **env = *_NSGetEnviron();
    NSMutableArray *names = [NSMutableArray array], *shapes = [NSMutableArray array];
    for (char **e = env; e && *e; e++) {
        const char *eq = strchr(*e, '=');
        const size_t n = eq ? (size_t)(eq - *e) : strlen(*e);
        NSString *name = [[NSString alloc] initWithBytes:*e length:n encoding:NSUTF8StringEncoding];
        [names addObject:DPJStr(name)];
        [shapes addObject:DPJMasked(eq ? [NSString stringWithUTF8String:eq + 1] : nil)];
    }
    DPReport(c, "os.process.environ", env != NULL, nil,
             DPJObject(@"names", DPJArray(names), @"values", DPJArray(shapes), nil));

    static const char *const asked[] = {"HOME", "TMPDIR", "PATH", "USER", "LOGNAME", "SHELL", "CFFIXED_USER_HOME",
                                        "LANG", "TZ", "DYLD_INSERT_LIBRARIES", "__CF_USER_TEXT_ENCODING",
                                        "XPC_SERVICE_NAME", "NSUnbufferedIO"};
    NSMutableArray *got = [NSMutableArray array];
    for (size_t i = 0; i < sizeof asked / sizeof asked[0]; i++) {
        const char *v = getenv(asked[i]);
        [got addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(asked[i]),
                                                  v ? DPJMasked([NSString stringWithUTF8String:v]) : @"null"]];
    }
    DPReport(c, "os.process.getenv", YES, nil, [NSString stringWithFormat:@"{%@}", [got componentsJoinedByString:@","]]);

    NSDictionary *pe = [NSProcessInfo processInfo].environment;
    NSArray *keys = [pe.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray *jkeys = [NSMutableArray array];
    for (NSString *k in keys) [jkeys addObject:DPJStr(k)];
    DPReport(c, "os.process.processInfo.environment", YES, nil,
             DPJObject(@"count", DPJUInt(pe.count), @"sortedNames", DPJArray(jkeys), nil));
}

DP_CASE(os_process_identity, behaviour) {
    int *argc = _NSGetArgc();
    char ***argv = _NSGetArgv();
    NSMutableArray *args = [NSMutableArray array];
    for (int i = 0; argc && argv && i < *argc; i++)
        [args addObject:DPJMasked([NSString stringWithUTF8String:(*argv)[i] ?: ""])];
    NSArray *pa = [NSProcessInfo processInfo].arguments;
    NSMutableArray *pargs = [NSMutableArray array];
    for (NSString *s in pa) [pargs addObject:DPJMasked(s)];
    NSString *exe = [NSBundle mainBundle].executablePath;
    DPReport(c, "os.process.arguments", YES, nil,
             DPJObject(@"argc", DPJInt(argc ? *argc : -1), @"argv", DPJArray(args), @"processInfo", DPJArray(pargs),
                       @"argv0IsExecutable", DPJBool(argc && *argc > 0 && exe &&
                                                     strcmp((*argv)[0], exe.fileSystemRepresentation) == 0),
                       @"argv0LastComponent", argc && *argc > 0 ? DPJCStr(strrchr((*argv)[0], '/') ? strrchr((*argv)[0], '/') + 1 : (*argv)[0]) : @"null",
                       @"processName", DPJStr([NSProcessInfo processInfo].processName),
                       @"getprogname", DPJCStr(getprogname()), nil));

    // getpgrp, getsid and getgroups by name: an emulator with no answer for
    // one says null rather than stopping.
    pid_t (*pgrp)(void) = (pid_t (*)(void))DPSym("getpgrp");
    pid_t (*sid)(pid_t) = (pid_t (*)(pid_t))DPSym("getsid");
    int (*groupsOf)(int, gid_t *) = (int (*)(int, gid_t *))DPSym("getgroups");
    DPReport(c, "os.process.ids", YES, nil,
             DPJObject(@"uid", DPJInt(getuid()), @"euid", DPJInt(geteuid()), @"gid", DPJInt(getgid()),
                       @"egid", DPJInt(getegid()), @"issetugid", DPJInt(issetugid()), @"ppidIsOne", DPJBool(getppid() == 1),
                       @"pidPositive", DPJBool(getpid() > 0), @"pgidIsPid", pgrp ? DPJBool(pgrp() == getpid()) : @"null",
                       @"sidIsPid", sid ? DPJBool(sid(0) == getpid()) : @"null", nil));

    if (!groupsOf) {
        DPSkip(c, "os.process.groups", "no getgroups by name");
    } else {
        gid_t groups[64];
        const int ng = groupsOf(64, groups);
        NSMutableArray *gs = [NSMutableArray array];
        for (int i = 0; i < ng; i++) [gs addObject:DPJInt(groups[i])];
        DPReport(c, "os.process.groups", ng >= 0, nil, DPJObject(@"count", DPJInt(ng), @"groups", DPJArray(gs), nil));
    }

    const mode_t mask = umask(022);
    umask(mask);
    DPReport(c, "os.process.umask", YES, nil, DPJObject(@"umask", DPJHex32(mask), nil));
}

static const char *fileType(mode_t m) {
    switch (m & S_IFMT) {
    case S_IFCHR: return "chr";
    case S_IFREG: return "reg";
    case S_IFIFO: return "fifo";
    case S_IFSOCK: return "sock";
    case S_IFDIR: return "dir";
    default: return "other";
    }
}

DP_CASE(os_process_descriptors, behaviour) {
    NSMutableArray *out = [NSMutableArray array];
    for (int fd = 0; fd < 3; fd++) {
        struct stat s;
        errno = 0;
        const int r = fstat(fd, &s);
        const int e = r ? errno : 0;
        [out addObject:DPJObject(@"fd", DPJInt(fd), @"fstat", DPJInt(r), @"errno", DPJInt(e),
                                 @"type", r == 0 ? DPJCStr(fileType(s.st_mode)) : @"null",
                                 @"isatty", DPJInt(isatty(fd)), @"devNull",
                                 DPJBool(r == 0 && (s.st_mode & S_IFMT) == S_IFCHR && s.st_rdev == makedev(3, 2)), nil)];
    }
    DPReport(c, "os.process.standardDescriptors", YES, nil, DPJArray(out));
    // The lowest descriptor a new open gets, and how far up they are in use.
    int highest = -1, open = 0;
    for (int fd = 0; fd < 256; fd++) {
        struct stat s;
        if (fstat(fd, &s) == 0) {
            highest = fd;
            open++;
        }
    }
    const int next = dup(STDERR_FILENO);
    if (next >= 0) close(next);
    DPReport(c, "os.process.descriptorTable", YES, nil,
             DPJObject(@"openBelow256", DPJInt(open), @"highestBelow256", DPJInt(highest), @"nextDup", DPJInt(next),
                       @"getdtablesize", DPJInt(getdtablesize()), nil));
}

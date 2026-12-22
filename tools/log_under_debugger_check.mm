// What NSLog leaves in a file stderr was pointed at, before a debugger is
// attached and while one is: with Foundation's NSLog alone, and with the one
// a build of the app with the JIT has
// (core/host/log_under_debugger.h, compiled here as the app
// compiles it).
//
//   log_under_debugger_check FILE    stderr becomes FILE; three lines are said
//
// Built twice by the Makefile: build/log_under_debugger_check with the app's
// NSLog, and build/log_under_debugger_check-foundation without it, which is
// the fault itself -- CoreFoundation writing nothing to stderr for a process
// that is being traced.
//
// The debugger is the process's own parent: PT_TRACE_ME marks the process as
// traced (P_TRACED) and stops nothing by itself, and CoreFoundation's
// question and the app's are both of that flag. The parent is never told and
// has nothing to do; the process says its lines and exits.

#import <Foundation/Foundation.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <sys/ptrace.h>
#include <sys/sysctl.h>
#include <unistd.h>

#ifdef IOS32_LOG_UNDER_DEBUGGER
#include "../core/host/log_under_debugger.h"
#endif

static int traced() {
    struct kinfo_proc info;
    size_t size = sizeof info;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    memset(&info, 0, size);
    if (sysctl(mib, 4, &info, &size, nullptr, 0) != 0) return -1;
    return !!(info.kp_proc.p_flag & P_TRACED);
}

#ifdef IOS32_LOG_UNDER_DEBUGGER
// As the launcher's Swift comes to it: a format and a va_list.
static void asSwiftSays(NSString* format, ...) {
    va_list arguments;
    va_start(arguments, format);
    Ios32LogV(format, arguments);
    va_end(arguments);
}
#endif

int main(int argc, char** argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: log_under_debugger_check FILE\n");
        return 2;
    }
    @autoreleasepool {
        // As redirectLogToFile does it.
        if (!freopen(argv[1], "w", stderr)) return 3;
        setvbuf(stderr, nullptr, _IONBF, 0);
#ifdef IOS32_LOG_UNDER_DEBUGGER
        NSLog(@"said before the log is the file");
        g_log_is_the_file.store(true, std::memory_order_release);
#endif
        printf("traced before: %d\n", traced());
        NSLog(@"with no debugger: %@ and %d", @"an object", 1);
        if (ptrace(PT_TRACE_ME, 0, nullptr, 0) != 0) return 4;
        printf("traced after: %d\n", traced());
        NSLog(@"under a debugger: %@ and %d", @"an object", 2);
#ifdef IOS32_LOG_UNDER_DEBUGGER
        asSwiftSays(@"under a debugger, from Swift: %@ and %d", @"an object", 3);
#endif
    }
    return 0;
}

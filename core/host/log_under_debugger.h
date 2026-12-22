// A build with the JIT's NSLog, which reaches the log's file while a debugger
// is attached too. This file defines it: it is included once, by
// core/host/guest_runtime.mm under IOS32_JIT, and by the check that holds it
// on the Mac (tools/log_under_debugger_check.mm).
//
// NSLog says a line twice: to the system's log, and to stderr -- and stderr
// is how the log is a file at all (redirectLogToFile points it at one). The
// second it does itself only while no debugger is attached. With one attached
// CoreFoundation leaves stderr to the system's log, which copies its lines
// there only where the environment asks it to (OS_ACTIVITY_DT_MODE, which
// Xcode sets when it launches a process, or CFLOG_FORCE_STDERR). So under
// any other debugger an NSLog reaches the system's log and no file.
//
// A build with the JIT is the one build such a debugger attaches to: that is
// how its JIT is enabled. And the lines said while it is attached are the
// ones the file is kept for -- the breakpoint asked, its answer, the
// debugger sent away. A phone's log of a run that became ready began at the
// test block, which is the first line said after the debugger had gone: the
// process had been launched under it, and every line before that one, "log
// at" among them, went to the system's log alone.
//
// So this build has an NSLog of its own. The linker binds this executable's
// calls to it in place of Foundation's, which is every line the runtime and
// the bridges say and every line a guest logs; the launcher's Swift has a
// function of the same name that comes here too (ios32/JitLog.swift). It
// says the line to the system's log as Foundation's would, and while a
// debugger is attached and nothing copies that log to stderr it writes the
// line to stderr itself, in NSLog's own form. A build without the JIT has
// none of this: Xcode's is the only debugger it meets.
//
// What decides is asked again for every line -- a debugger comes and goes
// while the process runs -- and is the question CoreFoundation asks, so a
// line is written once: by it, by the system's log, or here. One said in the
// instant a debugger attaches or leaves can fall on the wrong side, twice or
// not at all.

#pragma once

#import <Foundation/Foundation.h>

#include <atomic>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <pthread.h>
#include <string>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <unistd.h>

// Whether stderr is the log's file yet. Before that it is whatever the
// process was started with, and nothing is written to it here.
static std::atomic<bool> g_log_is_the_file{false};

// Is a debugger attached now (P_TRACED). Where the kernel will not say, none
// is: that is the side on which NSLog writes the line itself.
static bool debuggerAttachedNow() {
    struct kinfo_proc info;
    size_t size = sizeof info;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    memset(&info, 0, size);
    if (sysctl(mib, 4, &info, &size, nullptr, 0) != 0) return false;
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

// Whether the system's log copies its lines to stderr itself. Either
// variable does it by being there, whatever it says, and both are read when
// the process starts.
static bool systemLogCopiesToStderr() {
    static const bool copies = getenv("OS_ACTIVITY_DT_MODE") || getenv("CFLOG_FORCE_STDERR");
    return copies;
}

// One line to stderr as NSLog writes it there: the time to the millisecond,
// the process with its number and the thread's, and the words. In one write,
// so that two threads' lines do not run together.
static void writeLogLine(NSString* text) {
    struct timeval now;
    gettimeofday(&now, nullptr);
    struct tm at;
    localtime_r(&now.tv_sec, &at);
    uint64_t thread = 0;
    pthread_threadid_np(nullptr, &thread);
    char head[128];
    const int n = snprintf(head, sizeof head, "%04d-%02d-%02d %02d:%02d:%02d.%03d %s[%d:%llu] ", at.tm_year + 1900,
                           at.tm_mon + 1, at.tm_mday, at.tm_hour, at.tm_min, at.tm_sec,
                           static_cast<int>(now.tv_usec / 1000), getprogname(), getpid(),
                           static_cast<unsigned long long>(thread));
    const char* words = text.UTF8String;
    if (n <= 0 || !words) return;
    std::string line(head, static_cast<size_t>(n) < sizeof head ? static_cast<size_t>(n) : sizeof head - 1);
    line += words;
    line += '\n';
    (void)write(STDERR_FILENO, line.data(), line.size());
}

// Foundation's own, for a line that is already words.
static void systemLog(NSString* format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSLogv(format, arguments);
    va_end(arguments);
}

extern "C" {

// A line of the launcher's Swift, and the whole of NSLog below.
void Ios32LogV(NSString* format, va_list arguments) {
    if (!g_log_is_the_file.load(std::memory_order_acquire) || !debuggerAttachedNow() || systemLogCopiesToStderr()) {
        NSLogv(format, arguments);
        return;
    }
    // Made into words once, and the same words said both ways: a %@ is
    // somebody's -description, and is asked for once as it would have been.
    NSString* text = [[NSString alloc] initWithFormat:format arguments:arguments];
    if (!text) return;
    writeLogLine(text);
    systemLog(@"%@", text);
    [text release];
}

// Foundation's declaration, and this executable's definition of it.
void NSLog(NSString* format, ...) {
    va_list arguments;
    va_start(arguments, format);
    Ios32LogV(format, arguments);
    va_end(arguments);
}

}  // extern "C"

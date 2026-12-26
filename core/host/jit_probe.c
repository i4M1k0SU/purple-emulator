// Whether this process may run code it generates itself, and the one answer
// the app gives of its JIT: not built, never, waiting for a debugger, ready,
// or failed. See jit_probe.h for what each is.
//
// The answer is made in three steps, and only the last runs anything
// generated.
//
//  1. The signals (jitSignalsRead): the process's code-signing flags, whether
//     a debugger is attached now, which system this is and what guards its
//     code signing. Every one is a syscall that returns an error code;
//     nothing here executes a generated instruction, which is the one
//     operation in this area that is fatal rather than reportable.
//
//  2. What follows from them (jitGate), which reads nothing: no JIT in this
//     build; never; wait; or try to make the code buffer one of its ways.
//
//  3. The buffer (core/src/jit_host.cpp), mapped that way with what the
//     kernel granted read back, and a block of two instructions run from
//     it. Ready is said after that block answered, and not before.
//
// A device is where it waits. A copy signed for development has
// get-task-allow, and a debugger attaching to it latches CS_DEBUGGED on for
// the life of the process, after which the kernel lets it run pages nobody
// signed. Until then one thread asks csops twice a second, and nothing
// generated runs.
//
// A device whose code signing is guarded by TXM (iOS 26 and later) asks more:
// the region code is to run from is prepared by the debugger itself, which
// the process asks for with a breakpoint the debugger's script answers --
// `brk #0xf00d` with x16 = 1, x0 = the address and x1 = the size, the answer
// in x0 -- and then sends the debugger away with the same breakpoint and
// x16 = 0. A region made after that would need the debugger again, so the
// whole buffer is prepared once and never grown. A `brk` nobody answers
// kills the process: so there is one function here that executes one
// (throughDebugger), and it reads the process's flags itself, first, and
// does nothing unless they say a debugger has attached and none says it has
// gone.
//
// Two traps the older half of this file is shaped around, both of which make
// the obvious probe give the wrong answer on a device:
//
//  1. iOS does not reject a W+X mapping, it silently strips X. `man 2 mmap`:
//     "Without this flag an attempt to create a mapping with both PROT_WRITE
//     and PROT_EXEC set will fail with MAP_FAILED on macOS. A writable, but
//     not executable mapping is returned on iOS, watchOS and tvOS." So a probe
//     that asks for RWX and checks the return value concludes "JIT works" on
//     every stock iPhone ever made.
//
//  2. mprotect's return value is not the answer either. On iOS before 26 it
//     succeeds and the execute fault kills you later; on 26 it can return
//     EACCES. The only ground truth is to ask the kernel what it actually
//     granted, which vm_region_recurse_64 will do -- including
//     VM_REGION_FLAG_JIT_ENABLED, which the kernel fills in from the map
//     entry's own used_for_jit bit.
//
// So: never trust a return value, always read the protection back.
//
// The simulator answers as macOS, not as a device: it is a macOS process and
// the policy that matters (VM_MAP_IS_ALIEN) is chosen by the kernel it runs
// on. A green result there says nothing about the phone.
//
// The project hands every file IOS32_JIT, 0 or 1. A build that says nothing
// has no JIT.
//
// A build without the JIT has none of the above. Its answer is "not built",
// which is a constant: it asks the system nothing for it -- not its flags,
// not its debugger, and above all not for memory to run code from, which the
// older questions below do (a page made read-execute, a MAP_JIT region) and
// which is not something a build that will never generate code has any
// business asking. So the signals, the gate, the wait and everything they
// call are compiled only with the JIT, and what is left without it is at the
// end of this file: three functions that read nothing.

#include "jit_probe.h"

#ifndef IOS32_JIT
#define IOS32_JIT 0
#endif

#if IOS32_JIT

#include <errno.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/vm_region.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#include <TargetConditionals.h>

#if IOS32_ADDON
// The add-on's: what the kernel has of the process, past the jailbreak.
#include "../../tweak/standalone/codesigning.c"
#endif

// <sys/codesign.h> ships with xnu but with neither SDK, so the syscall and its
// constants are spelled out here. libSystem exports the symbol on both.
extern int csops(pid_t, unsigned int, void *, size_t) __attribute__((weak_import));
#define CS_OPS_STATUS       0
#define CS_VALID            0x00000001
#define CS_GET_TASK_ALLOW   0x00000004
#define CS_HARD             0x00000100
#define CS_KILL             0x00000200
#define CS_ENFORCEMENT      0x00001000
#define CS_PLATFORM_BINARY  0x04000000
#define CS_DEBUGGED         0x10000000

// iOS 17.4+. The bare toggle pthread_jit_write_protect_np is
// __API_UNAVAILABLE(ios) and is genuinely absent from libSystem there, so it
// must not be referenced at all in a build that targets the device.
extern int pthread_jit_write_protect_supported_np(void) __attribute__((weak_import));

// What security.codesigning.monitor answers for a kernel whose code signing
// TXM guards.
#define CS_MONITOR_TXM 2

// ------------------------------------------------------------- the signals

// The process's code-signing flags: nought and the flags, or the errno.
// CS_OPS_STATUS is explicitly not restricted to root and is read-only; it
// cannot fail destructively.
static int csStatus(uint32_t* flags) {
#if IOS32_ADDON
    return StandaloneCodeSigning(flags);
#else
    if (!csops) return ENOSYS;
    uint32_t f = 0;
    if (csops(getpid(), CS_OPS_STATUS, &f, sizeof f) != 0) return errno ? errno : EINVAL;
    *flags = f;
    return 0;
#endif
}

// Is a debugger attached *now*: 1, 0, or -1 where the kernel will not say.
// CS_DEBUGGED is a sticky latch -- nothing clears it on detach -- so it
// cannot answer this.
static int tracedNow(void) {
    struct kinfo_proc ki;
    size_t sz = sizeof ki;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    memset(&ki, 0, sz);
    if (sysctl(mib, 4, &ki, &sz, NULL, 0) != 0) return -1;
    return !!(ki.kp_proc.p_flag & P_TRACED);
}

// A check hangs its own answers here in place of the process's, and says
// which host the signals are of (tools/jit_state_check.cpp); nothing else
// writes them.
static int (*g_cs_status)(uint32_t* flags) = csStatus;
static int (*g_traced_now)(void) = tracedNow;
static void (*g_adjust)(JitSignals* signals);

// What the kernel actually granted for the page at `addr`. A pure query.
static int regionInfo(const void *addr, int *prot, int *maxprot,
                      unsigned short *flags) {
    vm_address_t a = (vm_address_t)(uintptr_t)addr;
    vm_size_t sz = 0;
    natural_t depth = 0;
    vm_region_submap_info_data_64_t info;
    mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
    if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth,
                             (vm_region_recurse_info_t)&info,
                             &cnt) != KERN_SUCCESS)
        return -1;
    if ((uintptr_t)addr < (uintptr_t)a) return -1;  // recursed past our page
    if (prot) *prot = info.protection;
    if (maxprot) *maxprot = info.max_protection;
    if (flags) *flags = info.flags;
    return 0;
}

void jitSignalsRead(JitSignals* o, int whole) {
    memset(o, 0, sizeof *o);
    o->built = IOS32_JIT;
#if TARGET_OS_SIMULATOR
    o->host = JitHostSimulator;
#elif TARGET_OS_IPHONE
    o->host = JitHostDevice;
#else
    o->host = JitHostMac;
#endif

    // ---- 1. our own code-signing status.
    {
        uint32_t f = 0;
        const int err = g_cs_status(&f);
        if (err == 0) {
            o->csops_ok = 1;
            o->csflags = f;
            o->cs_debugged  = !!(f & CS_DEBUGGED);
            o->cs_kill      = !!(f & CS_KILL);
            o->cs_hard      = !!(f & CS_HARD);
            o->cs_enforced  = !!(f & CS_ENFORCEMENT);
            o->cs_platform  = !!(f & CS_PLATFORM_BINARY);
            o->cs_task_allow = !!(f & CS_GET_TASK_ALLOW);
        } else {
            o->csops_ok = -err;
        }
    }

    // ---- 2. is a debugger attached now. The tools that enable a JIT attach
    // and go, so on a device without TXM this is diagnostic only. On one with
    // TXM it is what says the breakpoint will be answered.
    o->traced_now = g_traced_now();

    // ---- 3. which system, and what guards its code signing. Three readings
    // of one question, each logged: the version as the kernel says it, the
    // SDK's own test of "26 or later", and the kernel's word on its monitor.
    {
        size_t len = sizeof o->os_version - 1;
        if (sysctlbyname("kern.osproductversion", o->os_version, &len, NULL, 0) != 0) o->os_version[0] = 0;
#if TARGET_OS_IPHONE
        if (__builtin_available(iOS 26.0, *)) o->os_26 = 1;
#else
        if (__builtin_available(macOS 26.0, *)) o->os_26 = 1;
#endif
        int monitor = 0;
        len = sizeof monitor;
        if (sysctlbyname("security.codesigning.monitor", &monitor, &len, NULL, 0) == 0) {
            o->monitor_ok = 1;
            o->monitor = monitor;
        } else {
            o->monitor_errno = errno;
        }
        const char* asked = getenv("IOS32_JIT_TXM");
        o->txm_asked = asked && *asked ? (*asked != '0') : -1;
        // Prepared through the debugger: a device on 26 or later, whatever
        // the monitor says of itself. The monitor's word is read and logged
        // and decides nothing yet -- a device it calls PPL's would be let
        // off the breakpoint by it, and no log of one has said that the
        // word can be trusted. The breakpoint is answered by the same
        // debugger either way; code run from a region that was to be
        // prepared and was not is not answered by anything.
        o->txm = o->txm_asked >= 0 ? o->txm_asked : (o->host == JitHostDevice && o->os_26);
    }
    if (g_adjust) g_adjust(o);

    if (!whole) return;

    // ---- 4. hardware per-thread W^X, which decides whether a MAP_JIT region
    // is genuinely RWX or has to be toggled around every write.
    o->per_thread_wx =
        pthread_jit_write_protect_supported_np
            ? pthread_jit_write_protect_supported_np() : 0;

    // ---- 5. can ordinary anonymous memory ever become executable? The
    // cheapest early-out there is: if max_protection has no execute bit, no
    // mprotect will ever add one, and the question is settled without
    // touching a protection.
    const size_t pg = (size_t)getpagesize();
    void *anon = mmap(NULL, pg, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE,
                      -1, 0);
    if (anon != MAP_FAILED) {
        int p = 0, mx = 0;
        if (regionInfo(anon, &p, &mx, NULL) == 0) {
            o->anon_maxprot = mx;
            o->anon_can_ever_exec = !!(mx & VM_PROT_EXECUTE);
        }
        // R|X deliberately, never R|W|X: the latter is the case iOS answers by
        // stripping X, so it reports a failure that did not happen.
        errno = 0;
        o->mprotect_rc = mprotect(anon, pg, PROT_READ | PROT_EXEC);
        o->mprotect_errno = errno;
        if (regionInfo(anon, &p, NULL, NULL) == 0)
            o->mprotect_took_effect = !!(p & VM_PROT_EXECUTE);
        munmap(anon, pg);
    }

    // ---- 6. a genuine MAP_JIT region. RWX is mandatory: the kernel rejects a
    // non-RWX MAP_JIT outright off macOS. It is asked about and given back.
    // A process may have only one such region on iOS, and no JIT here would
    // use it: the code buffer on iOS is not a MAP_JIT region at all (two
    // views of the same pages, core/src/jit_host.cpp), because the call that
    // opens one for writing is not in the SDK. Whether a second could be
    // mapped after it is not something anything here depends on.
    errno = 0;
    void *j = mmap(NULL, pg * 4, PROT_READ | PROT_WRITE | PROT_EXEC,
                   MAP_JIT | MAP_ANON | MAP_PRIVATE, -1, 0);
    if (j == MAP_FAILED) {
        o->map_jit_errno = errno;
    } else {
        unsigned short fl = 0;
        int p = 0;
        if (regionInfo(j, &p, NULL, &fl) == 0) {
            o->map_jit_prot = p;
            o->map_jit_is_real = !!(fl & VM_REGION_FLAG_JIT_ENABLED);
        }
        // Real or ordinary memory wearing the flag's name, it goes back.
        munmap(j, pg * 4);
    }
}

// ---------------------------------------------------------------- the gate

JitGate jitGate(const JitSignals* s) {
    if (!s->built) return (JitGate){JitGateNotBuilt, JitBackendAsAsked, "this build has no JIT"};
    switch (s->host) {
    case JitHostMac:
        // The region with the toggle, or the two views: the buffer's own
        // choice, and IOS32_JIT_CODE_MEMORY's.
        return (JitGate){JitGateTry, JitBackendAsAsked, "macOS"};
    case JitHostSimulator:
        // A macOS process with an iOS SDK, which leaves the toggle out.
        return (JitGate){JitGateTry, JitBackendTwoViews, "the simulator"};
    case JitHostDevice:
        break;
    }
    if (s->csops_ok != 1)
        return (JitGate){JitGateNever, JitBackendAsAsked,
                         "csops did not answer, so nothing is known of how this copy was signed"};
    if (!s->cs_debugged && !s->cs_task_allow)
        return (JitGate){JitGateNever, JitBackendAsAsked,
                         "this copy is signed without get-task-allow, so no debugger can attach to it"};
    if (!s->cs_debugged) return (JitGate){JitGateWait, JitBackendAsAsked, "no debugger has attached yet"};
    if (!s->txm) return (JitGate){JitGateTry, JitBackendTwoViews, "a debugger has attached"};
    // Prepared through the debugger, so by one that is there. A debugger
    // that attached and has gone left the latch behind and nothing to
    // answer the breakpoint: wait for the next. Where the kernel will not
    // say whether one is there, the latch is all there is to go by.
    if (s->traced_now == 0)
        return (JitGate){JitGateWait, JitBackendAsAsked,
                         "a debugger attached and has gone, and the code buffer is prepared through one that is here"};
    return (JitGate){JitGateTry, JitBackendPrepared, "a debugger is attached"};
}

// ------------------------------------------------------------ what is said

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
// Under the lock: the state, the lines said before anybody was listening, and
// who listens.
static JitState g_state;
static JitSignals g_signals;
static void (*g_changed)(void);
static void (*g_sink)(const char*);
enum { kLines = 24, kLine = 600 };
static char g_lines[kLines][kLine];
static int g_line_count;

// One line of what the making of the state does, said at once where
// somebody listens -- the log is a file that outlives the process, and the
// line before a step that kills is the one that says which step -- and kept
// for whoever listens later.
static void say(const char* fmt, ...) {
    char line[kLine];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    pthread_mutex_lock(&g_lock);
    void (*sink)(const char*) = g_sink;
    if (g_line_count < kLines) {
        memcpy(g_lines[g_line_count++], line, sizeof line);
    }
    pthread_mutex_unlock(&g_lock);
    if (sink) sink(line);
}

static const char* hostName(JitHost host) {
    switch (host) {
    case JitHostMac: return "macOS";
    // The simulator is a macOS process and answers as one; a green result
    // here says nothing about the phone.
    case JitHostSimulator: return "simulator (answers as macOS, not as a device)";
    case JitHostDevice: return "device";
    }
    return "?";
}

// The state and every signal it was read from, on one line.
static void sayState(const JitState* st, const JitSignals* c) {
    char monitor[48], asked[8], answered[24];
    if (c->monitor_ok) snprintf(monitor, sizeof monitor, "%d", c->monitor);
    else snprintf(monitor, sizeof monitor, "not said (%s)", strerror(c->monitor_errno));
    if (c->txm_asked >= 0) snprintf(asked, sizeof asked, "%d", c->txm_asked);
    else snprintf(asked, sizeof asked, "unset");
    if (st->answered >= 0) snprintf(answered, sizeof answered, "answered %d", st->answered);
    else snprintf(answered, sizeof answered, "not run");
    say("ios32: JIT on this %s: %s%s%s | test block %s | built %d | csflags %#x debugged %d kill %d "
        "task-allow %d traced-now %d | system %s, 26 or later %d, monitor %s, IOS32_JIT_TXM %s, prepared "
        "through the debugger %d | anon maxprot %c%c%c mprotect r-x took effect %d | MAP_JIT %s",
        hostName(c->host), jitStateKindName(st->kind), st->said[0] ? ": " : "", st->said, answered, c->built,
        c->csflags, c->cs_debugged, c->cs_kill, c->cs_task_allow, c->traced_now,
        c->os_version[0] ? c->os_version : "?", c->os_26, monitor, asked, c->txm,
        (c->anon_maxprot & VM_PROT_READ) ? 'r' : '-',
        (c->anon_maxprot & VM_PROT_WRITE) ? 'w' : '-',
        (c->anon_maxprot & VM_PROT_EXECUTE) ? 'x' : '-',
        c->mprotect_took_effect,
        c->map_jit_is_real ? "granted"
                           : (c->map_jit_errno ? strerror(c->map_jit_errno)
                                               : "mapped but not a JIT region"));
}

// ------------------------------------------------------------ the debugger

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

// How much memory the process is charged for, in bytes: said around the
// preparing of the buffer, which is where a debugger that touches every page
// of it would show.
static unsigned long long footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}

// The one function that executes a breakpoint for a debugger to answer, and
// the only place a `brk` is written. It asks the process's own flags first:
// nothing is executed unless a debugger has attached (CS_DEBUGGED) and the
// kernel does not say it has gone. Answers whether the breakpoint was
// executed, with what the debugger left in x0.
//
// What it cannot rule out is a debugger that leaves between the question and
// the breakpoint, and one that is attached and is not the one whose script
// answers (Xcode's own stops there). Neither can be asked about.
__attribute__((noinline)) static int throughDebugger(uint64_t op, uint64_t a, uint64_t b, uint64_t* answer) {
    uint32_t flags = 0;
    if (g_cs_status(&flags) != 0 || !(flags & CS_DEBUGGED)) return 0;
    if (g_traced_now() == 0) return 0;
#if defined(__aarch64__)
    // The three registers the debugger's script reads, and x0 is where it
    // answers. All three are its to change.
    register uint64_t x0 __asm__("x0") = a;
    register uint64_t x1 __asm__("x1") = b;
    register uint64_t x16 __asm__("x16") = op;
    __asm__ volatile("brk #0xf00d" : "+r"(x0), "+r"(x1), "+r"(x16) : : "memory");
    *answer = x0;
    return 1;
#else
    (void)op;
    (void)a;
    (void)b;
    (void)answer;
    return 0;
#endif
}

// What the debugger's script reads in x16.
enum { kDebuggerDetach = 0, kDebuggerPrepare = 1 };

// The two a code buffer is handed. Each says what it is about to do before
// it does it: the line before a breakpoint nobody answered is the last line
// of the log.
static uint64_t debuggerPrepare(void* addr, size_t size) {
    const unsigned long long before = footprint();
    const double began = now();
    say("ios32: JIT: asking the debugger to prepare %zu bytes at %p (brk #0xf00d, x16 = %d)", size, addr,
        kDebuggerPrepare);
    uint64_t answer = 0;
    if (!throughDebugger(kDebuggerPrepare, (uint64_t)(uintptr_t)addr, size, &answer)) {
        say("ios32: JIT: no debugger is attached to answer: nothing was executed");
        return 0;
    }
    say("ios32: JIT: the debugger answered x0 = %#llx in %.3f s; the process is charged %lld bytes more than before",
        (unsigned long long)answer, now() - began, (long long)(footprint() - before));
    return answer;
}

static void debuggerDetach(void) {
    say("ios32: JIT: sending the debugger away (brk #0xf00d, x16 = %d)", kDebuggerDetach);
    uint64_t answer = 0;
    if (throughDebugger(kDebuggerDetach, 0, 0, &answer)) say("ios32: JIT: the debugger has gone");
    else say("ios32: JIT: no debugger is attached to send away: nothing was executed");
}

static const JitDebugger kDebugger = {debuggerPrepare, debuggerDetach};

static const char* backendName(JitBackend backend) {
    switch (backend) {
    case JitBackendAsAsked: return "as the host has it";
    case JitBackendToggle: return "the toggle";
    case JitBackendTwoViews: return "two views";
    case JitBackendPrepared: return "two views, prepared through the debugger";
    }
    return "?";
}

// The buffer, made the way the gate said, and the block run from it.
static JitState tryBackend(JitBackend backend) {
    JitState st;
    memset(&st, 0, sizeof st);
    st.answered = -1;
    say("ios32: JIT: making the code buffer: %s", backendName(backend));
    const char* why_not = "";
    const char* mapping = ios32_jit_code_map(backend, &kDebugger, &why_not);
    if (!mapping) {
        // The simulator's host refusing is the host's answer for good; on a
        // device a debugger was there, and it could still not be done.
        st.kind = backend == JitBackendPrepared || g_signals.host == JitHostDevice ? JitFailed : JitNever;
        snprintf(st.said, sizeof st.said, "%s", why_not);
        return st;
    }
    say("ios32: JIT: the code buffer is %s; running the test block from it (mov w0, #42; ret)", mapping);
    st.answered = ios32_jit_code_test();
    if (st.answered != 42) {
        st.kind = JitFailed;
        snprintf(st.said, sizeof st.said, "the test block answered %d from %s", st.answered, mapping);
        return st;
    }
    st.kind = JitReady;
    snprintf(st.said, sizeof st.said, "%s", mapping);
    return st;
}

// ---------------------------------------------------------------- the state

// What a wait is for, on a device with these signals: a debugger, and where
// the buffer is prepared through one, one that will prepare it.
static JitWants wantsOf(const JitSignals* s) {
    return s->txm ? JitWantsDebuggerToPrepare : JitWantsDebugger;
}

// What the gate comes to: a state that is the answer, or the wait, with what
// the wait is for.
static JitState stateOf(const JitGate* gate, JitWants wants) {
    JitState st;
    memset(&st, 0, sizeof st);
    st.answered = -1;
    switch (gate->kind) {
    case JitGateNotBuilt:
        st.kind = JitNotBuilt;
        break;
    case JitGateNever:
        st.kind = JitNever;
        snprintf(st.said, sizeof st.said, "%s", gate->why);
        break;
    case JitGateWait:
        st.kind = JitWaitingForDebugger;
        st.wants = wants;
        snprintf(st.said, sizeof st.said, "%s", gate->why);
        break;
    case JitGateTry:
        st = tryBackend(gate->backend);
        break;
    }
    return st;
}

// How long the wait sleeps between two questions, in microseconds: twice a
// second, unless a check says otherwise.
static useconds_t g_wait_us = 500000;

// Why a device whose gate says "try" at once is said to be waiting all the
// same: see make.
static const char kBeingMade[] = "a debugger is attached, and the code buffer is being made";

static void* waitForDebugger(void* at_once) {
    pthread_setname_np("ios32 JIT wait");
    char last[160] = "";
    for (;;) {
        // The first question is asked at once where a debugger was there
        // when the state was made.
        if (at_once) at_once = NULL;
        else usleep(g_wait_us);
        JitSignals s;
        jitSignalsRead(&s, 0);
        const JitGate gate = jitGate(&s);
        if (gate.kind == JitGateWait) {
            // Said when what is waited for changes, and not twice a second.
            if (strcmp(last, gate.why) != 0) {
                snprintf(last, sizeof last, "%s", gate.why);
                pthread_mutex_lock(&g_lock);
                g_state.wants = wantsOf(&s);
                snprintf(g_state.said, sizeof g_state.said, "%s", gate.why);
                pthread_mutex_unlock(&g_lock);
                say("ios32: JIT: waiting: %s (csflags %#x, traced-now %d)", gate.why, s.csflags, s.traced_now);
            }
            continue;
        }
        say("ios32: JIT: the wait is over: %s (csflags %#x, traced-now %d)", gate.why, s.csflags, s.traced_now);
        // The debugger is here, and until the buffer is made or refused
        // there is nothing for anybody to do: whoever asks meanwhile is told
        // the state waits, and wants nothing.
        pthread_mutex_lock(&g_lock);
        g_state.wants = JitWantsNothing;
        pthread_mutex_unlock(&g_lock);
        const JitState st = stateOf(&gate, wantsOf(&s));
        // The older questions again, now that a debugger has been: what the
        // line says of anonymous memory is of this moment.
        jitSignalsRead(&s, 1);
        pthread_mutex_lock(&g_lock);
        g_state = st;
        g_signals = s;
        void (*changed)(void) = g_changed;
        pthread_mutex_unlock(&g_lock);
        sayState(&st, &s);
        if (changed) changed();
        return NULL;
    }
}

static void make(void) {
    JitSignals s;
    jitSignalsRead(&s, 1);
    pthread_mutex_lock(&g_lock);
    g_signals = s;
    pthread_mutex_unlock(&g_lock);
    const JitGate gate = jitGate(&s);
    // A device that has its debugger already -- launched under it -- is not
    // tried here: the state is made on the thread that asks first, which is
    // the launcher's main thread as the app starts, and a debugger asked to
    // prepare the whole buffer may take longer over it than a launch is
    // given. It is said to be waiting, and the thread that waits tries at
    // once and says what came of it like any other change.
    const int at_once = gate.kind == JitGateTry && s.host == JitHostDevice;
    JitState st;
    if (at_once) {
        memset(&st, 0, sizeof st);
        st.kind = JitWaitingForDebugger;
        st.answered = -1;
        snprintf(st.said, sizeof st.said, "%s", kBeingMade);
    } else {
        st = stateOf(&gate, wantsOf(&s));
    }
    pthread_mutex_lock(&g_lock);
    g_state = st;
    pthread_mutex_unlock(&g_lock);
    sayState(&st, &s);
    if (st.kind == JitWaitingForDebugger) {
        pthread_t thread;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&thread, &attr, waitForDebugger, at_once ? (void*)kBeingMade : NULL) != 0) {
            pthread_mutex_lock(&g_lock);
            g_state.kind = JitFailed;
            g_state.wants = JitWantsNothing;
            snprintf(g_state.said, sizeof g_state.said, "the thread that waits for a debugger could not be made");
            pthread_mutex_unlock(&g_lock);
        }
        pthread_attr_destroy(&attr);
    }
}

JitState jitState(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, make);
    pthread_mutex_lock(&g_lock);
    const JitState st = g_state;
    pthread_mutex_unlock(&g_lock);
    return st;
}

void jitStateOnChange(void (*changed)(void)) {
    pthread_mutex_lock(&g_lock);
    g_changed = changed;
    pthread_mutex_unlock(&g_lock);
}

// One line for the launch log, and the reason it is worth carrying.
//
// A JIT is the only thing that changes the interpreter's ceiling for an app
// added on the phone, which can never have recompiled code. Whether one is
// possible is not a property of the code -- it is a property of how this
// particular copy of the app was signed and launched, and it can change
// between two launches of the same binary on the same phone, and inside one
// (a debugger attaches, and CS_DEBUGGED latches on for the life of the
// process).
//
// So the answer belongs in every run's log rather than in a document: what
// the state is, how the buffer is backed, what the test block answered, and
// every signal that was read on the way.
void jitStateLog(void (*sink)(const char*)) {
    // The listener first, and the state after: where the state is made by
    // this call, each line of its making is said as it happens, and the
    // line before a step that kills the process is in the log.
    pthread_mutex_lock(&g_lock);
    g_sink = sink;
    const int count = g_line_count;
    pthread_mutex_unlock(&g_lock);
    // What was said before anybody listened. The lines are only ever added
    // to, so those that were there are where they were.
    for (int i = 0; i < count; ++i) sink(g_lines[i]);
    (void)jitState();
}

#ifdef JIT_PROBE_TEST
// For tools/jit_state_check.cpp: the process's flags and its debugger as
// the check has them, what the check says of the host, and how long the
// wait sleeps.
void jitProbeTestHooks(int (*cs_status)(uint32_t*), int (*traced_now)(void), void (*adjust)(JitSignals*),
                       unsigned wait_us) {
    g_cs_status = cs_status ? cs_status : csStatus;
    g_traced_now = traced_now ? traced_now : tracedNow;
    g_adjust = adjust;
    g_wait_us = wait_us;
}
#endif

#else  // IOS32_JIT

// ------------------------------------------------- a build without the JIT
//
// Not built, and nothing asked: no syscall is made for this answer, no
// thread waits, and nobody is ever told of a change, because there is none.

JitState jitState(void) {
    const JitState st = {.kind = JitNotBuilt, .wants = JitWantsNothing, .said = "", .answered = -1};
    return st;
}

void jitStateOnChange(void (*changed)(void)) {
    (void)changed;
}

// The launch log's line: that this build has no JIT, which is all there is
// to say of it. A build with one says here what the process may do and every
// signal it read to know.
void jitStateLog(void (*sink)(const char*)) {
    sink("ios32: JIT: not built: this build has no JIT in it (IOS32_JIT is 0), and asked the system nothing about one");
}

#endif  // IOS32_JIT

// The kind in a word: both builds', for the launch's line of its engine.
const char* jitStateKindName(JitStateKind kind) {
    switch (kind) {
    case JitNotBuilt: return "not built";
    case JitNever: return "never";
    case JitWaitingForDebugger: return "waiting for a debugger";
    case JitReady: return "ready";
    case JitFailed: return "failed";
    }
    return "?";
}

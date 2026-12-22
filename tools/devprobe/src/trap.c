// See trap.h.

#include "trap.h"

#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ucontext.h>

static const int kSignals[] = {SIGILL, SIGBUS, SIGSEGV, SIGTRAP, SIGFPE, SIGSYS};
enum { kSignalCount = sizeof kSignals / sizeof kSignals[0], kAltStackSize = 64 * 1024 };

static sigjmp_buf gJump;
static volatile sig_atomic_t gArmed;
static volatile sig_atomic_t gBusy;
static pthread_t gThread;
static DPTrapState gCaught;
static void *gAltStack;

uint32_t dp_fp_control(void) {
#if defined(__arm__)
    uint32_t v;
    __asm volatile("vmrs %0, fpscr" : "=r"(v) : : "memory");
    return v;
#elif defined(__arm64__) || defined(__aarch64__)
    uint64_t v;
    __asm volatile("mrs %0, fpcr" : "=r"(v) : : "memory");
    return (uint32_t)v;
#else
#error "dp_fp_control: armv7 or arm64"
#endif
}

void dp_set_fp_control(uint32_t v) {
#if defined(__arm__)
    __asm volatile("vmsr fpscr, %0" : : "r"(v) : "memory");
#elif defined(__arm64__) || defined(__aarch64__)
    uint64_t w = v;
    __asm volatile("msr fpcr, %0" : : "r"(w) : "memory");
#endif
}

const char *dp_signal_name(int signo) {
    switch (signo) {
        case SIGILL: return "SIGILL";
        case SIGBUS: return "SIGBUS";
        case SIGSEGV: return "SIGSEGV";
        case SIGTRAP: return "SIGTRAP";
        case SIGFPE: return "SIGFPE";
        case SIGSYS: return "SIGSYS";
        case SIGABRT: return "SIGABRT";
    }
    static char other[16];
    snprintf(other, sizeof other, "SIG%d", signo);
    return other;
}

static void handler(int signo, siginfo_t *info, void *context) {
    if (!gArmed || !pthread_equal(pthread_self(), gThread)) {
        // Not the body's: the default, and the instruction again, which
        // raises it again and ends the process as it would have.
        signal(signo, SIG_DFL);
        return;
    }
    gArmed = 0;
    memset(&gCaught, 0, sizeof gCaught);
    gCaught.signo = signo;
    if (info) {
        gCaught.code = info->si_code;
        gCaught.addr = (uintptr_t)info->si_addr;
    }
    ucontext_t *uc = context;
    if (uc && uc->uc_mcontext) {
#if defined(__arm__)
        gCaught.pc = uc->uc_mcontext->__ss.__pc;
        gCaught.cpsr = uc->uc_mcontext->__ss.__cpsr;
        gCaught.exception = uc->uc_mcontext->__es.__exception;
        gCaught.fsr = uc->uc_mcontext->__es.__fsr;
        gCaught.far = uc->uc_mcontext->__es.__far;
#else
        gCaught.pc = (uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
        gCaught.cpsr = uc->uc_mcontext->__ss.__cpsr;
        gCaught.exception = uc->uc_mcontext->__es.__exception;
        gCaught.fsr = uc->uc_mcontext->__es.__esr;
        gCaught.far = (uintptr_t)uc->uc_mcontext->__es.__far;
#endif
    }
    siglongjmp(gJump, 1);
}

int dp_trap_call(DPTrapState *s, void (*body)(void *), void *arg) {
    memset(s, 0, sizeof *s);
    if (gBusy) return -1;
    gBusy = 1;
    if (!gAltStack) gAltStack = malloc(kAltStackSize);
    stack_t alt, before;
    memset(&alt, 0, sizeof alt);
    memset(&before, 0, sizeof before);
    int onStack = 0;
    if (gAltStack) {
        alt.ss_sp = gAltStack;
        alt.ss_size = kAltStackSize;
        alt.ss_flags = 0;
        onStack = sigaltstack(&alt, &before) == 0;
    }
    struct sigaction sa, old[kSignalCount];
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = handler;
    sa.sa_flags = SA_SIGINFO | (onStack ? SA_ONSTACK : 0);
    sigemptyset(&sa.sa_mask);
    int installed = 0;
    while (installed < kSignalCount && sigaction(kSignals[installed], &sa, &old[installed]) == 0) installed++;
    const uint32_t fp = dp_fp_control();
    int ran = 0;
    if (installed == kSignalCount) {
        ran = 1;
        gThread = pthread_self();
        if (sigsetjmp(gJump, 1) == 0) {
            gArmed = 1;
            body(arg);
            gArmed = 0;
            s->returned = 1;
        } else {
            *s = gCaught;
        }
    }
    dp_set_fp_control(fp);
    for (int i = 0; i < installed; i++) sigaction(kSignals[i], &old[i], NULL);
    if (onStack) {
        // Darwin refuses SS_DISABLE with the size of no stack (ENOMEM), which
        // is the size a thread that had none reads back.
        if ((before.ss_flags & SS_DISABLE) && before.ss_size < MINSIGSTKSZ) before.ss_size = MINSIGSTKSZ;
        sigaltstack(&before, NULL);
    }
    gBusy = 0;
    return ran ? 0 : -1;
}

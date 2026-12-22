// Memory the process may not touch, and what the system says when it does
// (O6): which signal each kind of access raises, with si_code, the address
// and the exception state; whether a handler that moves the pc past the
// faulting instruction, and sets a register, goes on from there; and, in a
// build of cases, which handlers, mask and alternate stack a process starts
// with.
//
// The accesses are a build of traps' (DP_TRAP_CASE), each a step run with
// its signals caught (DPTrapCall), the address said by its distance from
// the step's data: a read of the null page and a write to it, a write to the
// app's own code, a read of a page mapped PROT_NONE and a write to one
// mapped PROT_READ, a read far above anything mapped, and a call into a page
// that is readable and writable but not executable -- holding a return, so
// that a system that runs it comes back. A stack overflow is not asked: an
// emulator with no guard page below a stack would be written below it, and
// every case after it would run in what that left.
//
// The resumption is a handler of the case's own, for SIGSEGV and SIGBUS, put
// back afterwards: it writes 40 into r0 and moves the pc past the load
// (four bytes, ARM), and the function adds 2, so a system that goes on as
// the handler said returns 42. A handler entered a third time leaves by
// siglongjmp instead, so a system that runs the load again does not loop.
//
// A line is os.signal.<what>.

#import <Foundation/Foundation.h>
#include <setjmp.h>
#include <signal.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <unistd.h>

#import "devprobe.h"

// ------------------------------------------------------------------ as the process has them

static const char *const kSignalNames[] = {
    NULL,      "SIGHUP",  "SIGINT",    "SIGQUIT", "SIGILL",  "SIGTRAP", "SIGABRT", "SIGEMT",
    "SIGFPE",  "SIGKILL", "SIGBUS",    "SIGSEGV", "SIGSYS",  "SIGPIPE", "SIGALRM", "SIGTERM",
    "SIGURG",  "SIGSTOP", "SIGTSTP",   "SIGCONT", "SIGCHLD", "SIGTTIN", "SIGTTOU", "SIGIO",
    "SIGXCPU", "SIGXFSZ", "SIGVTALRM", "SIGPROF", "SIGWINCH", "SIGINFO", "SIGUSR1", "SIGUSR2",
};

// Each signal's disposition as the process has it, read and not changed:
// "default", "ignore" or "handler", with the flags and whether the mask
// holds anything. And the thread's signal mask and alternate stack.
DP_CASE(os_signals_dispositions, behaviour) {
    NSMutableArray *rows = [NSMutableArray array];
    for (int s = 1; s < 32; s++) {
        struct sigaction old;
        memset(&old, 0, sizeof old);
        const int r = sigaction(s, NULL, &old);
        NSString *how = r != 0 ? @"\"error\""
                        : old.sa_handler == SIG_DFL ? @"\"default\""
                        : old.sa_handler == SIG_IGN ? @"\"ignore\""
                                                    : @"\"handler\"";
        [rows addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(kSignalNames[s]),
                                                   DPJArray(@[ how, DPJHex32((uint32_t)old.sa_flags),
                                                               DPJBool(old.sa_mask != 0) ])]];
    }
    DPReport(c, "os.signal.dispositions", YES, nil, [NSString stringWithFormat:@"{%@}", [rows componentsJoinedByString:@","]]);

    sigset_t mask;
    sigemptyset(&mask);
    const int pr = pthread_sigmask(SIG_BLOCK, NULL, &mask);
    stack_t ss;
    memset(&ss, 0, sizeof ss);
    const int ar = sigaltstack(NULL, &ss);
    DPReport(c, "os.signal.maskAndStack", pr == 0 && ar == 0, nil,
             DPJObject(@"mask", DPJHex32((uint32_t)mask), @"altstackFlags", DPJHex32((uint32_t)ss.ss_flags),
                       @"altstackSize", DPJUInt(ss.ss_size), nil));
}

// ------------------------------------------------------------------ accesses

static void readAt(void *arg) {
    (void)*(volatile const uint32_t *)arg;
}

static void writeAt(void *arg) {
    *(volatile uint32_t *)arg = 0x12345678;
}

// A function of the app's own that nothing calls, for the write to code: a
// system that lets the write through changes this and nothing that runs.
__attribute__((noinline, used)) static void textTarget(void) {
    __asm volatile("nop\n\tnop\n\tnop\n\tnop\n\t");
}

// A page that holds `bx lr`, called.
static void callAt(void *arg) {
    ((void (*)(void))arg)();
}

DP_TRAP_CASE(os_signals_access, behaviour) {
    DPTrap(c, "os.signal.read:0x0", readAt, (void *)0);
    DPTrap(c, "os.signal.read:0x10", readAt, (void *)0x10);
    DPTrap(c, "os.signal.write:0x10", writeAt, (void *)0x10);
    DPTrap(c, "os.signal.read:0xfff0", readAt, (void *)0xfff0);
    // The app's own code: the second word of a function nothing calls.
    DPTrap(c, "os.signal.write:text", writeAt, (void *)((uintptr_t)textTarget + 4));

    const size_t page = (size_t)getpagesize();
    void *none = mmap(NULL, page, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (none == MAP_FAILED) DPSkip(c, "os.signal.read:PROT_NONE", "mmap refused");
    else {
        DPTrap(c, "os.signal.read:PROT_NONE", readAt, (char *)none + 8);
        munmap(none, page);
    }
    void *readOnly = mmap(NULL, page, PROT_READ, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (readOnly == MAP_FAILED) DPSkip(c, "os.signal.write:PROT_READ", "mmap refused");
    else {
        DPTrap(c, "os.signal.write:PROT_READ", writeAt, (char *)readOnly + 8);
        munmap(readOnly, page);
    }
    DPTrap(c, "os.signal.read:0xe0000000", readAt, (void *)0xe0000000u);
    DPTrap(c, "os.signal.read:0xfffffff0", readAt, (void *)0xfffffff0u);

    void *data = mmap(NULL, page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (data == MAP_FAILED) DPSkip(c, "os.signal.call:PROT_READ|PROT_WRITE", "mmap refused");
    else {
        const uint32_t bxLr = 0xe12fff1e;
        memcpy(data, &bxLr, sizeof bxLr);
        DPTrap(c, "os.signal.call:PROT_READ|PROT_WRITE", callAt, data);
        munmap(data, page);
    }
}

// ------------------------------------------------------------------ going on from a handler

// r0 = 1, a load from r0's address, r0 += 2: 3 if the load is passed over
// alone, 42 if the handler's r0 of 40 is taken too.
__attribute__((naked, noinline)) static uint32_t loadAndGoOn(const volatile uint32_t *p) {
    __asm volatile("mov r1, r0\n\t"
                   "mov r0, #1\n\t"
                   "ldr r0, [r1]\n\t"
                   "add r0, r0, #2\n\t"
                   "bx lr\n\t");
}

static sigjmp_buf gGoOnJump;
static volatile int gGoOnEntered;
static volatile int gGoOnSignal;
static volatile uintptr_t gGoOnPc;

static void goOnHandler(int signo, siginfo_t *info, void *context) {
    (void)info;
    gGoOnSignal = signo;
    if (++gGoOnEntered >= 3) siglongjmp(gGoOnJump, 1);
    ucontext_t *uc = context;
    gGoOnPc = uc->uc_mcontext->__ss.__pc;
    uc->uc_mcontext->__ss.__r[0] = 40;
    uc->uc_mcontext->__ss.__pc += 4;
}

typedef struct {
    int returned;   // the function returned, with...
    uint32_t value; // ...this
    int entered;    // how often the handler ran
    int signo;
    long pcOffset;  // where the pc was, from the function's start
} DPGoOn;

static void goOn(DPGoOn *out, const volatile uint32_t *address) {
    struct sigaction sa, oldSegv, oldBus;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = goOnHandler;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    gGoOnEntered = 0;
    gGoOnSignal = 0;
    gGoOnPc = 0;
    sigaction(SIGSEGV, &sa, &oldSegv);
    sigaction(SIGBUS, &sa, &oldBus);
    const uint32_t fpscr = dp_fp_control();
    out->returned = 0;
    out->value = 0;
    if (sigsetjmp(gGoOnJump, 1) == 0) {
        out->value = loadAndGoOn(address);
        out->returned = 1;
    }
    dp_set_fp_control(fpscr);
    sigaction(SIGSEGV, &oldSegv, NULL);
    sigaction(SIGBUS, &oldBus, NULL);
    out->entered = gGoOnEntered;
    out->signo = gGoOnSignal;
    out->pcOffset = gGoOnPc ? (long)(gGoOnPc - (uintptr_t)loadAndGoOn) : -1;
}

DP_TRAP_CASE(os_signals_go_on, behaviour) {
    static const struct {
        const char *name;
        uintptr_t address;
    } rows[] = {{"os.signal.goOn:read:0x10", 0x10}, {"os.signal.goOn:read:0xe0000000", 0xe0000000u}};
    for (size_t i = 0; i < sizeof rows / sizeof rows[0]; i++) {
        if (!DPStep(c, rows[i].name)) continue;
        DPGoOn g;
        goOn(&g, (const volatile uint32_t *)rows[i].address);
        DPReport(c, rows[i].name, g.returned && g.value == 42, nil,
                 DPJObject(@"returned", DPJBool(g.returned), @"r0", g.returned ? DPJUInt(g.value) : @"null",
                           @"handlerRan", DPJInt(g.entered), @"signal", g.signo ? DPJCStr(dp_signal_name(g.signo)) : @"null",
                           @"pc", DPJInt(g.pcOffset), nil));
    }
}

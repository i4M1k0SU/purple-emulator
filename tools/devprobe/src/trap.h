// A body run with the signals an instruction or an access raises caught, in
// the same process: SIGILL, SIGBUS, SIGSEGV, SIGTRAP, SIGFPE and SIGSYS. The
// handler copies what the signal says and the thread state it came with and
// goes back to the caller with siglongjmp. See DPTrapCall in devprobe.h,
// which is what a case calls.
//
// Plain C, built for the device (armv7) and, by tests/checks/tooling.py, for
// the host (arm64), where the same handler catches the host's own traps.
// Children are not used: Purple Emulator answers fork and posix_spawn with
// ENOSYS, and the device and Purple Emulator are to run the same binary.

#ifndef DEVPROBE_TRAP_H
#define DEVPROBE_TRAP_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int returned;       // the body returned
    int signo;          // or the signal that ended it
    int code;           // si_code
    uintptr_t addr;     // si_addr
    uintptr_t pc;       // the thread state's pc as the signal came
    uint32_t cpsr;      // ...and its CPSR (PSTATE on arm64): bit 5 is Thumb
    uint32_t exception; // the exception state: the exception's number,
    uint32_t fsr;       // the fault status (ESR on arm64)
    uintptr_t far;      // and the fault address
} DPTrapState;

// body(arg) with the six signals caught on a stack of their own, and then the
// handlers, the alternate stack and the floating-point control register
// (FPSCR; FPCR on arm64) as they were before: a body that dies half way
// through an operation leaves the mode it wrote behind it otherwise. On the
// thread that calls it and on no other; a signal of another thread's, or one
// that comes when no body runs, is handled as if the handler were not there.
// Returns 0, with *s filled; -1, with nothing run, when a body is already
// running or the handlers could not be set.
int dp_trap_call(DPTrapState *s, void (*body)(void *), void *arg);

// "SIGILL" for SIGILL, and so on; "SIG<n>" for another.
const char *dp_signal_name(int signo);

// The floating-point control register: FPSCR on armv7, FPCR on arm64.
uint32_t dp_fp_control(void);
void dp_set_fp_control(uint32_t v);

#ifdef __cplusplus
}
#endif

#endif

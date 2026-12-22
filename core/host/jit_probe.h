// Whether this process may run code it generates itself, and the one answer
// the app gives of its JIT. Pure C, so it can be reached from anywhere.
// See jit_probe.c for why the obvious probe gives the wrong answer on a
// device, and for how the answer is made.
//
// The state is the process's, made once and changed at most once after it
// was made -- from waiting for a debugger to ready or failed:
//
//   not built    this build has no JIT in it (IOS32_JIT is 0)
//   never        this copy cannot run generated code however long it waits,
//                with why: signed without get-task-allow, or the simulator's
//                host refused the mapping
//   waiting      a device's JIT build with get-task-allow, and no debugger
//                has attached yet (on a device with TXM: none is attached
//                now). One thread asks twice a second.
//   ready        the code buffer is mapped -- on a device with TXM, prepared
//                through the debugger -- and a block of two instructions was
//                run from it and answered; with which way it is backed
//   failed       a debugger was there and the buffer could still not be
//                made, or the block did not answer; with the step
//
// Every place that reads the kind is a switch with each case and no default.
//
// A build without the JIT answers "not built" and asks the system nothing
// for it: of this header it has the state, its listener, its line and the
// kind's word, and none of the parts below them.
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    JitNotBuilt,
    JitNever,
    JitWaitingForDebugger,
    JitReady,
    JitFailed,
} JitStateKind;

// How the code buffer is backed: core/src/jit_host.cpp's three ways.
typedef enum {
    // Whatever the host and IOS32_JIT_CODE_MEMORY say: the Mac's, where the
    // region with the toggle is tried first.
    JitBackendAsAsked,
    JitBackendToggle,
    JitBackendTwoViews,
    JitBackendPrepared,
} JitBackend;

// What a state that is waiting waits for, which is what a person can do
// about it. Of every other state, nothing.
typedef enum {
    // Nothing: the state is not waiting -- or a debugger is attached, and the
    // code buffer is being made through it.
    JitWantsNothing,
    // A debugger to attach. On this device that is all it takes.
    JitWantsDebugger,
    // A debugger that prepares the code buffer when it is asked to, which is
    // what it takes where TXM guards code signing: one that only attaches is
    // not enough there.
    JitWantsDebuggerToPrepare,
} JitWants;

typedef struct {
    JitStateKind kind;
    JitWants wants;
    // Of a ready JIT, how its buffer is backed, in the buffer's own words.
    // Of never and failed, why. Of waiting, what for.
    char said[256];
    // What the two-instruction block answered, of a state that got that far:
    // 42, or what came back instead. -1 where it was not run.
    int answered;
} JitState;

// The process's answer. The first call makes it, and starts the wait where
// the answer is to wait. From any thread.
JitState jitState(void);

// Has `changed` called, on the thread that waits, each time the state has
// changed since it was made. One listener a process; it is called after the
// new state is what jitState answers.
void jitStateOnChange(void (*changed)(void));

// The launch log's line of the state, with every signal that was read for
// it, and every line the making of the state has said so far; and from here
// on each further line goes to `sink` as it is said.
void jitStateLog(void (*sink)(const char*));

// The kind in a word, for a log line.
const char* jitStateKindName(JitStateKind kind);

// ---------------------------------------------------------------- the parts
//
// What the state is made of, apart, so that a check can ask each its own
// question: what was read, what follows from it, and the two calls to a
// debugger. In a build with the JIT, and not defined in one without.

typedef enum { JitHostMac, JitHostSimulator, JitHostDevice } JitHost;

// Everything the answer is read from. A pure record: jitGate reads nothing
// else.
typedef struct {
    // Whether the build has a JIT, and what it runs on.
    int built;
    JitHost host;
    // csops(CS_OPS_STATUS): whether it answered, and what.
    int csops_ok;
    uint32_t csflags;
    int cs_debugged, cs_task_allow, cs_kill, cs_hard, cs_enforced, cs_platform;
    // Whether a debugger is attached now (P_TRACED): 1, 0, or -1 where the
    // question was refused. CS_DEBUGGED is a latch nothing clears, and this
    // is not.
    int traced_now;
    // The system: its version as it says it (kern.osproductversion; empty
    // where that is refused), and whether it is 26 or later by the SDK's own
    // test.
    char os_version[32];
    int os_26;
    // The kernel's word on what guards code signing
    // (security.codesigning.monitor): whether it answered, the errno where
    // it did not, and the value -- 0 none, 1 PPL, 2 TXM.
    int monitor_ok, monitor_errno, monitor;
    // IOS32_JIT_TXM, where somebody set it: 0 or 1, and -1 for nothing.
    int txm_asked;
    // What follows: whether generated code needs its region prepared
    // through the debugger here.
    int txm;
    // The older questions, kept for the line: anonymous memory, mprotect to
    // r-x, a MAP_JIT region. Read once, when the state is made.
    int per_thread_wx;
    int anon_maxprot, anon_can_ever_exec;
    int mprotect_rc, mprotect_errno, mprotect_took_effect;
    int map_jit_errno, map_jit_is_real, map_jit_prot;
} JitSignals;

// Reads them. Every step is a syscall that answers with an error; nothing is
// executed that was generated, and nothing can be answered with a signal.
// `whole` is whether the older questions are asked too, which map memory.
void jitSignalsRead(JitSignals* out, int whole);

typedef enum { JitGateNotBuilt, JitGateNever, JitGateWait, JitGateTry } JitGateKind;

// What follows from the signals, before anything is mapped: no JIT, never,
// wait, or try to make the buffer this way.
typedef struct {
    JitGateKind kind;
    JitBackend backend;
    const char* why;
} JitGate;

JitGate jitGate(const JitSignals* signals);

// The two calls a debugger answers, for the code buffer (core/src/jit_host.cpp
// is handed them and calls each once). `prepare` asks that `size` bytes at
// `addr` be made ready to run code from, and answers what the debugger left
// in x0; `detach` sends the debugger away. Neither does anything unless the
// process's own flags say a debugger has attached: a `brk` nobody answers
// kills the process.
typedef struct {
    uint64_t (*prepare)(void* addr, size_t size);
    void (*detach)(void);
} JitDebugger;

// ------------------------------------------------- the code buffer's side
//
// core/src/jit_host.cpp, in a build with the JIT, and nothing in one without.

// Maps the process's code buffer the way asked, if it is not mapped yet, and
// answers how it is backed, or null with the step that refused in *why_not.
// `debugger` is for the prepared way and may be null for the others.
const char* ios32_jit_code_map(JitBackend backend, const JitDebugger* debugger, const char** why_not);

// Runs a block of two instructions from the buffer -- mov w0, #42; ret -- and
// answers what it answered; -1 where there is no buffer to run it from. The
// first generated code the process runs.
int ios32_jit_code_test(void);

#ifdef __cplusplus
}
#endif

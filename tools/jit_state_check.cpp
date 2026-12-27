// The app's one answer of its JIT (core/host/jit_probe.c), held on the Mac.
//
// The answer is made of signals a phone gives and a Mac does not -- a copy
// signed for development, a debugger attaching, a kernel whose code signing
// TXM guards -- and its last step on such a phone is a breakpoint a debugger
// answers. None of that is reachable from a suite that touches no device. So
// this links the real thing -- jit_probe.c as the app compiles it with the
// JIT, and the code buffer of core/src/jit_host.cpp -- and plays the phone:
// the process's flags and its debugger are what a scenario says they are
// (jitProbeTestHooks), and the debugger that answers the breakpoint is a
// handler of SIGTRAP, which is what a `brk` nobody answers raises here. The
// handler is the script's part: it reads x16, x0 and x1 where the breakpoint
// stopped, checks that the instruction there is `brk #0xf00d`, answers in
// x0, and steps over it.
//
//   jit_state_check gate        what follows from each set of signals, a line each
//   jit_state_check SCENARIO    the state made in this process as SCENARIO has it,
//                               what was said on the way, and what the debugger saw
//
// A state is a process's and is made once, so a scenario is a run.
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <atomic>
#include <string>
#include <vector>

#include "../core/host/jit_probe.h"
#include "ios32/jit_host.h"

extern "C" void jitProbeTestHooks(int (*cs_status)(uint32_t*), int (*traced_now)(void), void (*adjust)(JitSignals*),
                                  unsigned wait_us);

// The code buffer tells the interpreter's fault handler where blocks run,
// and there is no interpreter here.
namespace ios32 {
void noteJitCode(const void*, size_t) {}
}  // namespace ios32

namespace {

constexpr uint32_t kValid = 0x1, kTaskAllow = 0x4, kDebugged = 0x10000000;
constexpr uint32_t kBrkF00d = 0xD43E01A0u;

// ---- the phone a scenario plays

struct Scenario {
    const char* name;
    const char* what;
    // The host the signals are to say, and whether its code buffer is
    // prepared through the debugger.
    JitHost host;
    int txm;
    // The process's flags before a debugger attaches, and at which question
    // of the flags one does (never, at 0x7fffffff).
    uint32_t flags;
    int attaches_at;
    // From which question of "is one attached now" the answer is yes, and
    // from which it is no again. -1: the kernel will not say.
    int traced_from, traced_until;
    // What the debugger answers in x0 when asked to prepare: the address it
    // was handed (0), nothing (1), or another address (2).
    int answers;
    // How many times the state is asked for before the run is over, which it
    // also is once the state has changed.
    int polls;
};
// Ten seconds, for a machine that is busy.
constexpr int kUntilChanged = 2000;

const Scenario kScenarios[] = {
    {"mac", "this Mac as it is", JitHostMac, 0, 0, 0, 0, 0, 0, 0},
    {"simulator", "a simulator's process", JitHostSimulator, 0, kValid | kTaskAllow, 0x7fffffff, 0, 0, 0, 0},
    {"device-unsigned", "a device, a copy signed without get-task-allow", JitHostDevice, 0, kValid, 0x7fffffff, 0, 0,
     0, 4},
    {"device-waits", "a device with no TXM, and no debugger comes", JitHostDevice, 0, kValid | kTaskAllow, 0x7fffffff,
     0, 0, 0, 6},
    {"device-debugged", "a device with no TXM, a debugger attaches and goes", JitHostDevice, 0, kValid | kTaskAllow,
     4, 0x7fffffff, 0x7fffffff, 0, kUntilChanged},
    {"txm-prepared", "a device with TXM, a debugger attaches and stays to be asked", JitHostDevice, 1,
     kValid | kTaskAllow, 4, 6, 0x7fffffff, 0, kUntilChanged},
    {"txm-launched-under", "a device with TXM, launched under the debugger", JitHostDevice, 1, kValid | kTaskAllow, 0,
     0, 0x7fffffff, 0, kUntilChanged},
    {"txm-gone", "a device with TXM, a debugger attached and went before it was asked", JitHostDevice, 1,
     kValid | kTaskAllow, 3, 0x7fffffff, 0x7fffffff, 0, 12},
    {"txm-comes-back", "a device with TXM, a debugger went and another came", JitHostDevice, 1, kValid | kTaskAllow, 3,
     12, 0x7fffffff, 0, kUntilChanged},
    {"txm-unanswered", "a device with TXM, a debugger that prepares nothing", JitHostDevice, 1, kValid | kTaskAllow, 0,
     0, 0x7fffffff, 1, kUntilChanged},
    {"txm-elsewhere", "a device with TXM, a debugger that answers another address", JitHostDevice, 1,
     kValid | kTaskAllow, 0, 0, 0x7fffffff, 2, kUntilChanged},
    {"txm-untold", "a device with TXM where the kernel will not say whether a debugger is attached", JitHostDevice, 1,
     kValid | kTaskAllow, 3, -1, -1, 0, kUntilChanged},
};

const Scenario* g_scenario = nullptr;
std::atomic<int> g_flag_questions{0}, g_traced_questions{0};

// The phone does nothing until the state has been read as it was made. What
// waits for a debugger is a thread of its own, which on a busy machine is
// through before the one that asked has read anything.
std::atomic<bool> g_first_read{false};
void afterFirstRead() {
    if (pthread_main_np()) return;
    for (int i = 0; i < 10000 && !g_first_read.load(); ++i) usleep(1000);
}

int csStatus(uint32_t* flags) {
    afterFirstRead();
    const int n = g_flag_questions.fetch_add(1);
    *flags = g_scenario->flags | (n >= g_scenario->attaches_at ? kDebugged : 0);
    return 0;
}

int tracedNow() {
    afterFirstRead();
    if (g_scenario->traced_from < 0) return -1;
    const int n = g_traced_questions.fetch_add(1);
    return n >= g_scenario->traced_from && n < g_scenario->traced_until;
}

void adjust(JitSignals* s) {
    s->host = g_scenario->host;
    s->txm = g_scenario->txm;
}

// ---- the debugger

struct Stop {
    uint32_t word;
    uint64_t x16, x0, x1;
};
// Written by the handler, on the thread that stopped; read when the run is
// over.
Stop g_stops[8];
std::atomic<int> g_stop_count{0};

void debugger(int, siginfo_t*, void* uctx) {
    ucontext_t* uc = static_cast<ucontext_t*>(uctx);
    auto& ss = uc->uc_mcontext->__ss;
    const uint64_t pc = __darwin_arm_thread_state64_get_pc(ss);
    const int n = g_stop_count.fetch_add(1);
    Stop stop{*reinterpret_cast<const uint32_t*>(pc), ss.__x[16], ss.__x[0], ss.__x[1]};
    if (n < 8) g_stops[n] = stop;
    // The script's part. Asked to prepare, it answers the address in x0.
    if (stop.x16 == 1) {
        switch (g_scenario->answers) {
        case 0: break;
        case 1: ss.__x[0] = 0; break;
        default: ss.__x[0] = stop.x0 + 0x4000; break;
        }
    }
    __darwin_arm_thread_state64_set_pc_fptr(ss, reinterpret_cast<void*>(pc + 4));
}

// ---- what was said

pthread_mutex_t g_said_lock = PTHREAD_MUTEX_INITIALIZER;
std::vector<std::string> g_said;
std::atomic<int> g_changes{0};

void sink(const char* line) {
    pthread_mutex_lock(&g_said_lock);
    g_said.push_back(line);
    pthread_mutex_unlock(&g_said_lock);
}

// A line with what differs from run to run taken out of it: an address, a
// time, a count of bytes, and what this Mac's kernel says of itself.
std::string settled(std::string line) {
    auto blank = [&](const char* from, const char* to_any_of, const char* with) {
        for (size_t at = line.find(from); at != std::string::npos; at = line.find(from, at + 1)) {
            const size_t begin = at + strlen(from);
            const size_t end = line.find_first_of(to_any_of, begin);
            line.replace(begin, (end == std::string::npos ? line.size() : end) - begin, with);
        }
    };
    blank(" bytes at ", " ", "ADDR");
    blank("x0 = ", " ", "X0");
    blank(" in ", " ", "T");
    blank("charged ", " ", "N");
    const size_t tail = line.find(" | system ");
    if (tail != std::string::npos) line.erase(tail);
    return line;
}

const char* gateName(JitGateKind kind) {
    switch (kind) {
    case JitGateNotBuilt: return "not built";
    case JitGateNever: return "never";
    case JitGateWait: return "wait";
    case JitGateTry: return "try";
    }
    return "?";
}

const char* backendName(JitBackend backend) {
    switch (backend) {
    case JitBackendAsAsked: return "as asked";
    case JitBackendToggle: return "toggle";
    case JitBackendTwoViews: return "two views";
    case JitBackendPrepared: return "prepared";
    }
    return "?";
}

// What follows from each set of signals. Nothing is read and nothing mapped.
int gates() {
    struct Row {
        const char* what;
        int built;
        JitHost host;
        int csops_ok, debugged, task_allow, traced, txm;
    };
    const Row rows[] = {
        {"a build without the JIT, on a device with a debugger attached", 0, JitHostDevice, 1, 1, 1, 1, 1},
        {"a build without the JIT, on a simulator", 0, JitHostSimulator, 1, 0, 1, 0, 0},
        {"macOS", 1, JitHostMac, 1, 0, 0, 0, 0},
        {"a simulator", 1, JitHostSimulator, 1, 0, 1, 0, 0},
        {"a device, csops refused", 1, JitHostDevice, -1, 0, 0, 0, 0},
        {"a device, no get-task-allow", 1, JitHostDevice, 1, 0, 0, 0, 0},
        {"a device, no get-task-allow, with TXM", 1, JitHostDevice, 1, 0, 0, 0, 1},
        {"a device, get-task-allow, no debugger yet", 1, JitHostDevice, 1, 0, 1, 0, 0},
        {"a device with TXM, get-task-allow, no debugger yet", 1, JitHostDevice, 1, 0, 1, 0, 1},
        {"a device, a debugger attached and still there", 1, JitHostDevice, 1, 1, 1, 1, 0},
        {"a device, a debugger attached and gone", 1, JitHostDevice, 1, 1, 1, 0, 0},
        {"a device with TXM, a debugger attached and still there", 1, JitHostDevice, 1, 1, 1, 1, 1},
        {"a device with TXM, a debugger attached and gone", 1, JitHostDevice, 1, 1, 1, 0, 1},
        {"a device with TXM, a debugger attached, the kernel will not say whether it is there", 1, JitHostDevice, 1, 1,
         1, -1, 1},
        {"a device, debugged with no get-task-allow", 1, JitHostDevice, 1, 1, 0, 1, 0},
    };
    for (const Row& r : rows) {
        JitSignals s{};
        s.built = r.built;
        s.host = r.host;
        s.csops_ok = r.csops_ok;
        s.cs_debugged = r.debugged;
        s.cs_task_allow = r.task_allow;
        s.traced_now = r.traced;
        s.txm = r.txm;
        const JitGate gate = jitGate(&s);
        printf("  %-84s %s", r.what, gateName(gate.kind));
        switch (gate.kind) {
        case JitGateTry: printf(": %s", backendName(gate.backend)); break;
        case JitGateNever:
        case JitGateWait: printf(": %s", gate.why); break;
        case JitGateNotBuilt: break;
        }
        printf("\n");
    }
    return 0;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: jit_state_check gate | SCENARIO\n");
        for (const Scenario& s : kScenarios) fprintf(stderr, "  %-20s %s\n", s.name, s.what);
        return 2;
    }
    if (!strcmp(argv[1], "gate")) return gates();
    for (const Scenario& s : kScenarios)
        if (!strcmp(argv[1], s.name)) g_scenario = &s;
    if (!g_scenario) {
        fprintf(stderr, "jit_state_check: no scenario is called %s\n", argv[1]);
        return 2;
    }
    const bool mac = g_scenario->host == JitHostMac;
    struct sigaction sa {};
    sa.sa_sigaction = debugger;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGTRAP, &sa, nullptr);
    // This Mac as it is has its own flags and its own debugger, which is
    // none; every other scenario has the ones it says. The wait asks every
    // two milliseconds.
    if (mac) jitProbeTestHooks(nullptr, nullptr, nullptr, 2000);
    else jitProbeTestHooks(csStatus, tracedNow, adjust, 2000);
    jitStateOnChange([] { g_changes.fetch_add(1); });
    jitStateLog(sink);

    printf("  %s: %s\n", g_scenario->name, g_scenario->what);
    JitState first = jitState();
    g_first_read.store(true);
    printf("  made: %s%s%s; the test block %s\n", jitStateKindName(first.kind), first.said[0] ? ": " : "", first.said,
           first.answered >= 0 ? std::to_string(first.answered).c_str() : "was not run");
    JitState last = first;
    for (int poll = 0; poll < g_scenario->polls; ++poll) {
        usleep(5000);
        last = jitState();
        if (g_changes.load()) break;
    }
    // The wait's own thread says its last line after the state has changed.
    usleep(100000);
    last = jitState();
    printf("  then: %s%s%s; the test block %s; told of a change %d time(s)\n", jitStateKindName(last.kind),
           last.said[0] ? ": " : "", last.said,
           last.answered >= 0 ? std::to_string(last.answered).c_str() : "was not run", g_changes.load());
    const int stops = g_stop_count.load();
    // What a person could do for the state, when it was made and in the end.
    const auto wants = [](JitWants w) {
        switch (w) {
        case JitWantsNothing: return "nothing";
        case JitWantsDebugger: return "a debugger";
        case JitWantsDebuggerToPrepare: return "a debugger that prepares the buffer";
        }
        return "?";
    };
    printf("  wanted: %s; then: %s\n", wants(first.wants), wants(last.wants));
    printf("  the debugger was stopped at %d breakpoint(s)\n", stops);
    bool at_the_buffer = true;
    for (int i = 0; i < stops && i < 8; ++i) {
        const Stop& stop = g_stops[i];
        const ios32::JitCode& code = ios32::JitCode::ofProcess();
        // Asked to prepare, it is handed the buffer whole. A buffer that was
        // refused has been unmapped and answers for nothing, so the address
        // is then held only to be one.
        const bool whole = !code.available() ? stop.x0 != 0 && stop.x1 != 0
                                             : stop.x0 == reinterpret_cast<uint64_t>(code.begin()) &&
                                                   stop.x1 == code.size();
        if (stop.x16 == 1 && !whole) at_the_buffer = false;
        printf("    %d: %s, x16 = %llu%s\n", i, stop.word == kBrkF00d ? "brk #0xf00d" : "ANOTHER INSTRUCTION",
               static_cast<unsigned long long>(stop.x16),
               stop.x16 == 1 ? (whole ? ", x0 and x1 the code buffer's address and size" : ", x0 and x1 NOT the buffer")
                             : "");
    }
    if (stops && !at_the_buffer) printf("  THE DEBUGGER WAS NOT HANDED THE BUFFER\n");
    if (last.kind == JitReady) {
        const ios32::JitCode& code = ios32::JitCode::ofProcess();
        printf("  the code buffer: %s, %zu bytes, %zu of them used\n", code.mapping(), code.size(), code.used());
    }
    printf("  said:\n");
    pthread_mutex_lock(&g_said_lock);
    for (const std::string& line : g_said) printf("    %s\n", settled(line).c_str());
    pthread_mutex_unlock(&g_said_lock);
    return 0;
}

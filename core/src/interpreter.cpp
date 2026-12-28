#include "ios32/cpu.h"
#include "ios32/fp_mode.h"
#include "ios32/helper_answers.h"

// For the two imports the loop answers itself; see Interpreter::fastImport.
// The chain they move belongs to LibcBridge and this reaches the very same
// storage rather than keeping a copy of it.
#include "ios32/libc_bridge.h"
#include "ios32/recompiler_runtime.h"
#include "ios32/standins.h"
#include "ios32/rust/lower.h"
#if IOS32_JIT
#include "ios32/jit.h"
#include "ios32/rust/jit.h"
#endif

#include <algorithm>
#include <functional>
#include <map>
#include <tuple>
#include <mutex>
#include <memory>
#include <shared_mutex>
#include <atomic>
#include <csetjmp>
#include <pthread.h>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cctype>
#include <ctime>
#include <mach/mach_time.h>
#include <unistd.h>

// None of a guest's arithmetic is done in this file: every record is run by
// the Rust interpreter (rust/crates/ios32-interpreter), which writes each floating
// point operation as the host instruction it is, so that a product reaches
// its sum rounded as it did on the phone (see `fp` there). What was here to
// say so of the C++ -- contraction turned off for the whole file -- went with
// the C++ it was said of.

namespace ios32 {

// FPSCR's mode on the host's FPCR (ios32/fp_mode.h): IOS32_FP_MODE, read once
// a process as it starts and said to the Rust side, before any guest code runs.
namespace detail {
bool g_fp_mode = [] {
    const char* v = getenv("IOS32_FP_MODE");
    const bool on = !(v && strcmp(v, "0") == 0);
    ios32_fp_mode_set(on);
    return on;
}();
// Whose answers the processor gives (ios32/cpu.h): IOS32_DEVICE_ANSWERS, read
// once a process as it starts, the iPhone's unless it is 0.
bool g_device_answers = [] {
    const char* v = getenv("IOS32_DEVICE_ANSWERS");
    const bool iphone = !(v && strcmp(v, "0") == 0);
    ios32_device_answers_set(iphone);
    return iphone;
}();
FpMutation g_fp_mutation = FpMutation::None;
std::atomic<FpcrAtDispatch> g_fpcr_at_dispatch{nullptr};
}  // namespace detail

void setFpMode(bool on) {
    detail::g_fp_mode = on;
    ios32_fp_mode_set(on);
}

void setDeviceAnswers(bool iphone) {
    detail::g_device_answers = iphone;
    ios32_device_answers_set(iphone);
}

void setFpMutation(FpMutation kind) {
    detail::g_fp_mutation = kind;
    ios32_fp_mutate(static_cast<uint32_t>(kind));
}

namespace {

// Guest faults are recovered by longjmp out of the signal handler. The guest
// window is one contiguous host mapping, so deciding whether a fault belongs
// to the guest is a range check on si_addr.
//
// One pad, saved and restored by each nesting level of run(). A depth-indexed
// array of pads was tried instead, to spare that 192-byte copy: it measured 5%
// slower. Darwin resolves every thread_local through a call, so the index cost
// two more of those per run() than the copy it replaced, and the copy itself is
// twelve independent ldp/stp pairs on a core that is not short of them.
thread_local jmp_buf g_fault_jmp;
thread_local volatile sig_atomic_t g_fault_armed = 0;
thread_local volatile uint32_t g_fault_addr = 0;

const uint8_t* g_guest_base = nullptr;
struct sigaction g_prev_segv, g_prev_bus;

#if IOS32_JIT
// The JITs of a build that has one (build/m32run-jit, and the app built with
// IOS32_JIT=1). A session has one, which every interpreter of the session runs
// its plain slices in; an interpreter says which by a number
// (Interpreter::jit_), and this is what the number counts. See ios32/jit.h.
//
// More than one, because a session that is over may not be gone: one held
// back at its stop, a callback of its own still in the guest, keeps its image
// and its JIT while the next session runs beside it. A number is in use from
// addJit to removeJit, and is removed only when no interpreter that has it
// can run again -- which is what an image is unmapped on -- so a slot is
// written while nothing reads it. Atomic all the same: a guest thread's
// interpreter is made, and asks whose session it is, on any thread.
constexpr uint32_t kMaxJits = 16;
struct SessionJit {
    std::atomic<Ios32Jit*> jit{nullptr};
    // The session, by the one object every interpreter of it is made over:
    // null for a JIT that is one interpreter's (a harness's).
    std::atomic<const Loader*> session{nullptr};
    // The slices of its interpreters that were not handed to it, by why
    // (JitSliceReason): counted where one is turned away, which is a slice
    // with something armed and not the plain one.
    std::atomic<uint64_t> elsewhere[size_t(JitSliceReason::Count)]{};
    // What its interpreters counted of the slices it did run, each in its
    // own state (Ios32Tally), handed in when one ends: a word a count, in
    // the tally's order. Here and not in the JIT, because an interpreter may
    // end on any thread at any time -- a guest thread's, as the session is
    // given back -- and this is there for the life of the process. Whoever
    // reads the JIT's counts takes these into it first (takeHandedIn).
    std::atomic<uint64_t> handed[sizeof(Ios32Tally) / sizeof(uint64_t)]{};
};
static_assert(sizeof(Ios32Tally) % sizeof(uint64_t) == 0 && alignof(Ios32Tally) == alignof(uint64_t) &&
                  offsetof(Ios32Tally, slices) == 2 * sizeof(uint64_t),
              "an Ios32Tally is words, and the first two are of the slice that is open");
// Slot nought is "no JIT", and stays empty.
SessionJit g_jits[kMaxJits + 1];
// The highest number any JIT of the process has had: nought until the first
// is made, and one for as long as no two have been alive at once.
std::atomic<uint32_t> g_jits_used{0};
// The number of the JIT of the session `loader` is of, or nought: asked when
// an interpreter is made, which is at every callback into the guest. So it
// looks no further than the numbers that have been used: a process that has
// made no JIT pays one load for it, and one that has a session's, two more
// and a compare.
uint32_t jitOfSession(const Loader* loader) {
    const uint32_t used = g_jits_used.load(std::memory_order_acquire);
    for (uint32_t n = 1; n <= used; ++n) {
        if (g_jits[n].session.load(std::memory_order_acquire) == loader) return n;
    }
    return 0;
}
// The addresses blocks run at: a fault whose pc is among them is a guest
// access a block made. One range for the process, which has one code buffer
// (JitCode::ofProcess), told here when the buffer is mapped and never changed.
uintptr_t g_jit_code = 0;
size_t g_jit_code_size = 0;

// A fault inside a block, as the handler found it: the host's registers,
// which is where the guest's are while a block runs. Kept for the landing
// pad, which has the JIT put the guest's state back from them
// (ios32_jit_recover); see Interpreter::runInner.
thread_local Ios32JitFault g_jit_fault;
thread_local volatile sig_atomic_t g_jit_faulted = 0;
#endif

void faultHandler(int sig, siginfo_t* info, void* uctx) {
    const uint8_t* addr = static_cast<const uint8_t*>(info->si_addr);
#if defined(__aarch64__)
    // A guest access the Rust loop made. Each of those is one instruction
    // whose address the library lists (ios32_interpreter_ext_has), and a fault at
    // one is not jumped away from: x17, which the access cleared, is set, the
    // pc is moved past the instruction, and the loop finds the flag and
    // returns the fault through every frame it was called under. Nothing is
    // skipped, so nothing in a Rust frame is left undone. The address is put
    // where the landing pad reads it, and the pad is reached by runRust, by
    // an ordinary jump of its own.
    //
    // Whether the pad is armed is not asked: the pc being a listed one says
    // the loop made the access, and a step made for m32run --interpreter-diff is
    // not under a pad at all.
    if (g_guest_base && addr >= g_guest_base &&
        addr < g_guest_base + GuestMemory::kAddressSpace) {
        ucontext_t* uc = static_cast<ucontext_t*>(uctx);
        const uint64_t host_pc = __darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
        if (ios32_interpreter_ext_has(host_pc)) {
            g_fault_addr = static_cast<uint32_t>(addr - g_guest_base);
            uc->uc_mcontext->__ss.__x[17] = 1;
            __darwin_arm_thread_state64_set_pc_fptr(uc->uc_mcontext->__ss,
                                                    reinterpret_cast<void*>(host_pc + 4));
            return;
        }
    }
#endif
#if IOS32_JIT && defined(__aarch64__)
    // The one word of a compiled block that faults outside the guest's
    // window: the word a null-page guard leaves by, which loads from the
    // host's own address nought (rust/crates/ios32-jit/src/emit.rs). It is a
    // block's fault like any below, of the load the guard stands in front
    // of, and is landed as one. The address the guest is told is the
    // interpreter's to say, when the pad has it run that load again.
    const bool guard =
        g_fault_armed && addr == nullptr &&
        __darwin_arm_thread_state64_get_pc(static_cast<const ucontext_t*>(uctx)->uc_mcontext->__ss) -
                g_jit_code < g_jit_code_size;
    if (guard || (g_fault_armed && g_guest_base && addr >= g_guest_base &&
                  addr < g_guest_base + GuestMemory::kAddressSpace)) {
#else
    if (g_fault_armed && g_guest_base && addr >= g_guest_base &&
        addr < g_guest_base + GuestMemory::kAddressSpace) {
#endif
#if IOS32_JIT && defined(__aarch64__)
        // A guest access a compiled block made. The block cannot be gone back
        // into and is not: it is jumped away from as any armed fault is, but
        // the guest's registers are in the host's here and nowhere else, so
        // those are kept first, with the flags, for the pad to read.
        {
            const ucontext_t* uc = static_cast<const ucontext_t*>(uctx);
            const uint64_t host_pc = __darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
            if (host_pc - g_jit_code < g_jit_code_size) {
                Ios32JitFault& fault = g_jit_fault;
                fault.pc = host_pc;
                for (int i = 0; i < 29; ++i) fault.x[i] = uc->uc_mcontext->__ss.__x[i];
                fault.cpsr = uc->uc_mcontext->__ss.__cpsr;
                g_jit_faulted = 1;
            }
        }
        g_fault_addr = guard ? 0 : static_cast<uint32_t>(addr - g_guest_base);
#else
        g_fault_addr = static_cast<uint32_t>(addr - g_guest_base);
#endif
        g_fault_armed = 0;
        // The jump buffers are armed without saving the signal mask, because
        // saving it costs a sigprocmask on every entry into compiled code --
        // and compiled code is entered millions of times a second. A profile of
        // the guest loading a movie put more samples in sigprocmask and
        // sigaltstack than in the interpreter, the bridge and the string
        // comparisons put together.
        //
        // The mask still has to be put back, or the signal that is blocked for
        // the duration of this handler stays blocked after the jump and the
        // next guest fault kills the process instead of being caught. Doing it
        // here costs one syscall per fault, which is a rare event, instead of
        // one per arming, which is not.
        sigset_t unblock;
        sigemptyset(&unblock);
        sigaddset(&unblock, SIGSEGV);
        sigaddset(&unblock, SIGBUS);
        pthread_sigmask(SIG_UNBLOCK, &unblock, nullptr);
        _longjmp(g_fault_jmp, 1);
    }
    // Nothing here can recover the access, so it says what it was before it
    // goes. An address inside the window with no interpreter armed for it is
    // the one shape worth naming: it means native code -- the notification
    // centre walking its registrar, a layer asking its delegate -- reached an
    // object a finished session left behind, which is a leak on this side
    // rather than anything the guest did.
    char msg[160];
    int n;
    if (addr >= g_guest_base && addr < g_guest_base + GuestMemory::kAddressSpace) {
        n = snprintf(msg, sizeof msg,
                     "\nios32: fault at guest %#x from outside the guest -- a "
                     "finished session's object is still registered somewhere\n",
                     static_cast<uint32_t>(addr - g_guest_base));
    } else {
        n = snprintf(msg, sizeof msg, "\nios32: fault at %p, outside the guest\n",
                     (void*)addr);
    }
    write(2, msg, n);
    // Handed back to whatever was installed before the emulator, so a real bug
    // in the runtime still crashes the way it should. Returning re-runs the
    // instruction that faulted, which is only an answer if that disposition is
    // something other than this handler -- hence the once-only install below.
    struct sigaction* prev = (sig == SIGSEGV) ? &g_prev_segv : &g_prev_bus;
    sigaction(sig, prev, nullptr);
    (void)uctx;
}

#if IOS32_JIT
// What the landing pad makes of a fault the handler found inside a block:
// the JIT is asked to put the guest's state back as the record that faulted
// began with it and to have the interpreter run that record
// (ios32_jit_recover), and what that came to is answered -- IOS32_RUN_FAULT
// for the fault the record takes again, as the Rust loop answers one of its
// own. The pad is armed for the length of it: the record is the Rust loop's
// to run and its fault needs no pad, but a record handed back to C++ -- a
// store that finds a memory watch armed -- faults by jumping to one. A pc
// the JIT has no access at is said, since the state is then whatever the
// block left in it.
uint32_t recoverFaultInBlock(const Ios32Jit* jit, Ios32Interpreter* core) {
    g_jit_faulted = 0;
    const Ios32JitFault fault = g_jit_fault;
    g_fault_armed = 1;
    const uint32_t r = ios32_jit_recover(jit, core, &fault);
    g_fault_armed = 0;
    if (r == IOS32_JIT_NOT_RECOVERED) {
        fprintf(stderr, "ios32: a fault in compiled code at %#llx is no guest access the JIT knows: "
                        "the guest's registers are the host's\n", (unsigned long long)fault.pc);
    }
    return r;
}
#endif

}  // namespace

namespace {
uint32_t g_watch_lo = 0, g_watch_hi = 0;
uint64_t g_watch_budget = 0;
}  // namespace

void setInstructionWatch(uint32_t lo, uint32_t hi, uint64_t budget) {
    g_watch_lo = lo;
    g_watch_hi = hi;
    g_watch_budget = budget;
    // The watch lives in this loop and nowhere else, so a translated range --
    // thousands of a guest's functions, nearly all of its code -- ran as
    // compiled C and printed not one line. That silence was read as a broken
    // output path and cost a debugging round; the output was never the problem,
    // a memory watch armed in the same run wrote its lines straight into
    // ios32.log. Forcing the range back is what IOS32_NO_RECOMPILER was being
    // typed by hand for. The process has one such range, so an explicit
    // IOS32_NO_RECOMPILER, applied after this, replaces it and silences the
    // watch again.
    if (budget) recompilerDisableRange(lo, hi);
}

namespace {
// The alternate stacks not in use by any thread, and the lock that lets two
// threads start at once. Kept rather than freed; see releaseFaultStack.
std::mutex g_alt_mutex;
std::vector<std::vector<uint8_t>*> g_alt_spare;
// How many have ever been allocated. This is the number the pool exists to
// bound, so it is the number a probe asks for; see faultStacksMade.
std::atomic<uint64_t> g_alt_made{0};
// This thread's, or null. Not a function-static, because releaseFaultStack
// has to reach the same variable.
thread_local std::vector<uint8_t>* g_alt = nullptr;
}  // namespace

// Whether stacks go back to the pool at all; see releaseFaultStack.
static bool faultStackPool() {
    static const bool pool = [] {
        const char* v = getenv("IOS32_FAULTSTACK_POOL");
        return !v || strcmp(v, "0") != 0;
    }();
    return pool;
}

// The stack a thread gives back when it ends without saying so.
//
// releaseFaultStack is how a hosted guest thread hands its stack back, as the
// last line it runs. A framework's own thread -- a dispatch worker that ran a
// guest callback, the thread an audio unit renders on -- never calls it, and
// when one of those ended its stack went with nothing to say where: the pool
// only ever hears of a stack from the thread holding it. Dispatch retires an
// idle worker after a few seconds and makes a new one, so every session left
// some behind: two of these a session of a guest, half a megabyte, by malloc
// stack logging on the simulator.
//
// A key's destructor runs on the thread that is ending, which is the one
// thread that may take the stack out of service. A hosted thread clears its
// key in releaseFaultStack first, so its stack is never handed back twice.
static pthread_key_t faultStackKey() {
    static const pthread_key_t key = [] {
        pthread_key_t k;
        pthread_key_create(&k, [](void* held) {
            if (!held) return;
            stack_t off{};
            off.ss_flags = SS_DISABLE;
            sigaltstack(&off, nullptr);
            std::lock_guard<std::mutex> lk(g_alt_mutex);
            g_alt_spare.push_back(static_cast<std::vector<uint8_t>*>(held));
        });
        return k;
    }();
    return key;
}

void armFaultStack() {
    // Per *thread*, unlike the disposition below: sigaltstack is a property of
    // the thread that calls it, so an alternate stack installed on whichever
    // thread got here first does nothing for any other. That is not a
    // hypothetical -- frameworks enter guest code on threads the bridge does
    // not own (see ObjCBridge::takeGuestTurn), and
    // guest recursion is host recursion once compiled code is involved. On
    // such a thread the handler ran on the stack that had just overflowed,
    // faulted again immediately, and the kernel took the process with no crash
    // report and no last log line.
    //
    // Half a megabyte each, so where they come from matters. This used to
    // allocate one per thread and never free it, on the argument that a signal
    // can arrive after the thread's cleanup has begun and the stack has to
    // outlive anything that could still be signalled onto it. That argument is
    // still right and the conclusion was still wrong: a host thread is not
    // always a long-lived thing. A guest's camera filter chain can dispatch one
    // block per frame onto a queue of the guest's own, every one of those
    // blocks is handed a host thread of its own (see
    // ObjCBridge::handQueueBlockToThread), and thirty threads a second each
    // taking 512 KB that is never given back is 15 MB a second. The host
    // reached 4 GB in six minutes and ended in std::bad_alloc, with the guest
    // arena barely a quarter used -- the growth was never the guest's.
    //
    // So they are pooled instead of leaked. Nothing is ever freed here either,
    // which is what keeps the original argument true: a buffer handed back is
    // still mapped, so a late signal onto it writes into memory this process
    // owns. What it must not do is land in a buffer some *other* thread is now
    // using, and that is releaseFaultStack's part of the bargain.
    if (g_alt) return;
    {
        std::lock_guard<std::mutex> lk(g_alt_mutex);
        if (!g_alt_spare.empty()) {
            g_alt = g_alt_spare.back();
            g_alt_spare.pop_back();
        }
    }
    if (!g_alt) {
        g_alt = new std::vector<uint8_t>(SIGSTKSZ * 4);
        g_alt_made.fetch_add(1, std::memory_order_relaxed);
    }
    stack_t ss{};
    ss.ss_sp = g_alt->data();
    ss.ss_size = g_alt->size();
    ss.ss_flags = 0;
    sigaltstack(&ss, nullptr);
    if (faultStackPool()) pthread_setspecific(faultStackKey(), g_alt);
}

void releaseFaultStack() {
    if (!g_alt) return;
    // IOS32_FAULTSTACK_POOL=0 puts the old behaviour back: nothing is ever
    // handed back, so every thread that ever ran guest code holds half a
    // megabyte for the life of the process. That is the falsification arm
    // rather than a compatibility switch -- with it set, m32run --faultstacks
    // must be seen to allocate one stack per thread instead of one for all of
    // them -- and it is also the escape hatch if reuse ever turns out to be
    // the wrong bargain on some thread this does not know about.
    if (!faultStackPool()) return;
    pthread_setspecific(faultStackKey(), nullptr);
    // Taken out of service on this thread before it is offered to any other,
    // and in that order: from the moment it is on the spare list another
    // thread may be running on it, so the kernel must already have been told
    // that a signal here goes to the ordinary stack instead. That is the whole
    // of why this is a call the caller makes at a point it has chosen, rather
    // than a thread_local destructor -- a destructor runs among the other
    // thread-exit cleanups, and some of those are the guest's.
    stack_t off{};
    off.ss_flags = SS_DISABLE;
    sigaltstack(&off, nullptr);
    std::lock_guard<std::mutex> lk(g_alt_mutex);
    g_alt_spare.push_back(g_alt);
    g_alt = nullptr;
}

uint64_t faultStacksMade() {
    return g_alt_made.load(std::memory_order_relaxed);
}

void installFaultHandler(const GuestMemory& memory) {
    g_guest_base = memory.base();

    // Before the latch below, not after it: the disposition is installed once
    // for the process and the alternate stack is per thread, so a second
    // launch arriving on a different thread must still get one even though
    // there is nothing left to install.
    armFaultStack();

    // Once for the process, however many guests it goes on to run. Installing
    // again on the second launch saves this very handler as the disposition to
    // fall back on, and a fault it cannot recover then returns into the
    // instruction that raised it with itself still installed -- which is not a
    // crash but a spin, at a full core, with the last log line minutes behind.
    static bool installed = false;
    if (installed) return;
    installed = true;

    struct sigaction sa {};
    sa.sa_sigaction = faultHandler;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGSEGV, &sa, &g_prev_segv);
    sigaction(SIGBUS, &sa, &g_prev_bus);
}

const char* irOpName(uint16_t op) {
    static const char* kNames[] = {
#define IR_OP(name) #name,
#include "ios32/ir_opcodes.def"
#undef IR_OP
    };
    return op < OP_COUNT ? kNames[op] : "?";
}

const char* stopReasonName(StopReason r) {
    switch (r) {
        case StopReason::Running: return "running";
        case StopReason::ImportTrap: return "import trap";
        case StopReason::Undefined: return "undefined instruction";
        case StopReason::UnsupportedOp: return "unsupported IR op";
        case StopReason::SimdNotLowered: return "SIMD not lowered";
        case StopReason::NoCode: return "no IR at pc";
        case StopReason::UnverifiedCode: return "unverified code";
        case StopReason::Supervisor: return "supervisor call";
        case StopReason::MemoryFault: return "guest memory fault";
        case StopReason::StepLimit: return "step limit";
        case StopReason::Returned: return "returned";
    }
    return "?";
}

// What TPIDRURO reads: the function that says where the running context's TSD
// array is, which the bridge that owns the contexts sets and the Rust
// interpreter is handed a pointer to (Ios32Interpreter::tls_base). Null until a
// bridge has said, and the register then reads nought.
Ios32TlsBase ios32_guest_tls_base = nullptr;

// IOS32_FPWATCH as a run's flag: see run.cpp.
__attribute__((always_inline))
static uint8_t floatFlags();

Interpreter::Interpreter(const Image& img, GuestMemory& memory, const Loader& loader)
    : img_(img), memory_(memory), loader_(loader) {
    // What one record needs of this object before the Rust side can run it:
    // the window's base, the door back (host_, in the class) and the one flag
    // of a run that a step reads. All three are the same for the life of the
    // interpreter, so they are set here once, and stepOne, stepRecord and the
    // loop the debug facilities have set nothing before they step. stepOne is
    // what compiled code and the block JIT fall back on, an instruction at a
    // time, and setting them there was sixteen host instructions of the
    // forty-five it ran around the call into the library.
    base_ = memory_.base();
    run_flags_ = floatFlags();
    // FPSCR as an iPhone starts every thread with it: the main thread, a
    // pthread whatever its maker's was, a callback on a thread of the host's.
    cpu_.fpscr = fpscrAtStart();
#if IOS32_JIT
    // The session's JIT, if it has one: every interpreter of a session is
    // made over the session's loader, and a JIT is a session's by that.
    jit_ = jitOfSession(&loader_);
#endif
    // The object begins with an Ios32Interpreter: each member the Rust loop shares
    // is where core/include/ios32/rust/interpreter.h puts it. offsetof on a class
    // with private members is the compiler's to refuse, and this one does not;
    // the layout it gives is declaration order, which is what is being held.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Winvalid-offsetof"
#define IOS32_SHARED(member, field)                                         \
    static_assert(offsetof(Interpreter, member) == offsetof(Ios32Interpreter, field) && \
                      sizeof(member) == sizeof(Ios32Interpreter::field),          \
                  "Interpreter::" #member " is not where Ios32Interpreter::" #field " is")
    IOS32_SHARED(cpu_, cpu);
    IOS32_SHARED(base_, base);
    IOS32_SHARED(code_, code);
    IOS32_SHARED(pcmap_, pcmap);
    IOS32_SHARED(linear_, linear);
    IOS32_SHARED(pcmap_base_, pcmap_base);
    IOS32_SHARED(pcmap_count_, pcmap_count);
    IOS32_SHARED(code_count_, code_count);
    IOS32_SHARED(slide_, slide);
    IOS32_SHARED(stub_lo_, stub_lo);
    IOS32_SHARED(stub_span_, stub_span);
    IOS32_SHARED(steps_, steps);
    IOS32_SHARED(fused_pairs_, fused_pairs);
    IOS32_SHARED(stop_pc_, stop_pc);
    IOS32_SHARED(stop_import_, stop_import);
    IOS32_SHARED(fault_addr_, fault_addr);
    IOS32_SHARED(stop_, stop);
    IOS32_SHARED(want_mode_, want_mode);
    IOS32_SHARED(last_was_call_, last_was_call);
    IOS32_SHARED(took_backward_, took_backward);
    IOS32_SHARED(run_flags_, run_flags);
    IOS32_SHARED(standin_count_, standin_count);
    IOS32_SHARED(standin_range_, standin_range);
    IOS32_SHARED(standins_, standins);
    IOS32_SHARED(mwatch_lo_, mwatch_lo);
    IOS32_SHARED(mwatch_hi_, mwatch_hi);
    IOS32_SHARED(null_page_faults_, null_page_faults);
    IOS32_SHARED(tls_base_, tls_base);
    IOS32_SHARED(host_, host);
    IOS32_SHARED(stop_record_, stop_record);
    IOS32_SHARED(check_, check);
    IOS32_SHARED(turns_from_, turns_from);
    IOS32_SHARED(tally_, tally);
    IOS32_SHARED(jit_seen_, jit_seen);
    IOS32_SHARED(imports_, imports);
    IOS32_SHARED(stub_sections_, stub_sections);
    IOS32_SHARED(stub_section_count_, stub_section_count);
    IOS32_SHARED(fast_traps_, fast_traps);
    IOS32_SHARED(fast_answered_, fast_answered);
    IOS32_SHARED(region_memory_, region_memory);
    IOS32_SHARED(region_end_, region_end);
    IOS32_SHARED(arrive_host_, arrive_host);
#undef IOS32_SHARED
    static_assert(offsetof(Interpreter, arrive_host_) + sizeof(arrive_host_) == sizeof(Ios32Interpreter),
                  "nothing of the Interpreter may come before the end of its Ios32Interpreter");
    // Four bytes of padding after settled_, in a build with no JIT: where a
    // build with one keeps jit_, so that the two lay every other member out
    // alike and an object of the one is an object of the other. See jit_.
    static_assert(sizeof(settled_) == 4 &&
                      offsetof(Interpreter, arrived_) == offsetof(Interpreter, settled_) + 8,
                  "Interpreter::jit_ is to fit the padding after settled_ and move nothing");
#if IOS32_JIT
    static_assert(offsetof(Interpreter, jit_) == offsetof(Interpreter, settled_) + 4 &&
                      sizeof(jit_) == 4,
                  "Interpreter::jit_ is not in the padding after settled_");
#endif
    // The stops the Rust loop gives by itself are numbers on its side, and
    // so is what a callback answers to say that nothing stopped.
    static_assert(static_cast<uint32_t>(StopReason::Running) == 0 &&
                      static_cast<uint32_t>(StopReason::UnsupportedOp) == IOS32_RUN_UNSUPPORTED &&
                      static_cast<uint32_t>(StopReason::SimdNotLowered) ==
                          IOS32_RUN_SIMD_NOT_LOWERED &&
                      static_cast<uint32_t>(StopReason::StepLimit) == IOS32_RUN_STEP_LIMIT &&
                      static_cast<uint32_t>(StopReason::Returned) == IOS32_RUN_RETURNED,
                  "the Rust loop's stop reasons are ios32::StopReason's");
    // What one stepped record answers, by the numbers
    // rust/crates/ios32-core/src/interpreter.rs holds its enum to on its side.
    static_assert(IOS32_STEP_DONE == 0 && IOS32_STEP_FAULT == 1 && IOS32_STEP_HOST == 2 &&
                      IOS32_STEP_STOP == 3 && IOS32_STEP_NULL_FAULT == 4 && IOS32_STEP_UNMADE == 5,
                  "Ios32InterpreterStep has these numbers");
#pragma clang diagnostic pop
    // The session's images and stand-ins, where an interpreter of this loader
    // has made them already: see SessionCode. Only for an interpreter of the
    // loader's own executable, which is every one a session makes; a
    // harness's made over another image adds its images as before.
    const bool sessions_own = !loader.images().empty() && loader.images()[0].first == &img &&
                              loader.images()[0].second == 0;
    if (const SessionCode* code = sessions_own ? sessionCode(loader) : nullptr) {
        shareCode(code);
    } else {
        addImage(img, 0);
        // And every library loaded beside it. Taken from the loader rather than
        // handed in, so that a nested interpreter -- which is made wherever a
        // framework calls back into the guest -- has them without anybody having
        // to remember to pass them.
        for (const auto& [lib, slide] : loader.images()) {
            if (lib != &img) addImage(*lib, slide);
        }
        if (sessions_own) {
            auto made = std::make_shared<SessionCode>();
            made->images = images_;
            made->standins = standin_entries_;
            made->standin_range = standin_range_;
            made->have_standins = have_standins_;
            sessionCode(loader, std::move(made));
        }
    }
    // The stub tables, once for the whole session rather than once per
    // interpreter. addImage above deliberately does not build them: callGuest
    // makes an Interpreter for every callback into the guest, and even a
    // cached build still cost three findSection walks and a lock each time --
    // measured at a fifth of what a guest thread beside a computing callback
    // keeps. Everything this depends on -- which images, at which slides,
    // and their bytes -- is the same for every interpreter of one loader.
    stubs_ = cachedStubTables(loader, *this, img);
    stub_lo_ = stubs_->lo;
    stub_span_ = stubs_->span;
    stub_sections_ = stubs_->flat.data();
    stub_section_count_ = static_cast<uint32_t>(stubs_->flat.size());
    region_memory_ = &memory_;
    // See CpuState::pairCounts. Asked for once, because nothing changes an
    // environment mid-process and this is on the way into every interpreter.
    static const bool want_pairs = [] {
        const char* v = getenv("IOS32_PAIRS");
        return v && strcmp(v, "0") != 0;
    }();
    if (want_pairs) pair_counts_.assign(size_t(OP_COUNT) * OP_COUNT, 0);
}

void Interpreter::readyForAnotherCall() {
    cpu_ = CpuState{};
    cpu_.fpscr = fpscrAtStart();
    // As the constructor leaves them. A run sets the rest of them -- the
    // fusion, the gate, whether an arrival is plain -- before anything reads
    // them (runRust), so what the last run left would do no harm; but the
    // claim is "as a new one", and this is the one word it costs.
    run_flags_ = floatFlags();
    stop_pc_ = 0;
    stop_import_ = UINT32_MAX;
    fault_addr_ = 0;
    stop_ = StopReason::Running;
    want_mode_ = 0;
    last_was_call_ = false;
    took_backward_ = false;
    slice_flags_kept_ = 0;
    stop_record_ = nullptr;
    turns_from_ = 0;
    arrived_ = nullptr;
    arrived_idx_ = 0;
    arrive_charged_ = 0;
    fast_traps_ = 0;
    compiled_depth_ = 0;
    park_unwind_ = false;
    stop_detail_.clear();
    prev_op_ = 0xFFFF;
}

void Interpreter::setOpCounts(bool on) {
    count_ops_ = on;
    if (on && op_counts_.empty()) op_counts_.assign(OP_COUNT, 0);
}

// An interpreter made after the first of its loader: the images and the
// stand-in table that one made, pointed at rather than made again. What the
// loop is told is what settleStandins and addImage would have told it, from
// the same table; and each stand-in is counted as registered again, as
// takeStandin counts one for every interpreter that takes it.
void Interpreter::shareCode(const SessionCode* code) {
    shared_code_ = code;
    if (!code->standins.empty())
        ios32_standins_note_registered(static_cast<uint32_t>(code->standins.size()));
    if (code->have_standins) {
        have_standins_ = true;
        standin_count_ = static_cast<uint32_t>(code->standins.size());
        standins_ = code->standins.data();
        standin_range_ = code->standin_range;
    }
    if (!code->images.empty()) {
        const ImageCode& im = code->images.front();
        pcmap_base_ = im.pcmap_base;
        pcmap_count_ = im.pcmap_count;
        code_count_ = im.code_count;
        pcmap_ = im.pcmap;
        code_ = im.code;
        linear_ = im.linear;
        slide_ = im.slide;
    }
}

// A copy of the session's tables of this interpreter's own, before something
// is added to them that is this interpreter's alone: a harness's stand-in or
// image. Nothing a session runs adds either after an interpreter is made.
void Interpreter::ownCode() {
    if (!shared_code_) return;
    images_ = shared_code_->images;
    standin_entries_ = shared_code_->standins;
    if (have_standins_) standins_ = standin_entries_.data();
    shared_code_ = nullptr;
}

// Kept for the life of the process, as the stub tables are, by the loader's
// serial: a loader is made and freed once a session, and the next one is
// allocated where the last one was often enough that its address would hand
// a session another's images. Read without the lock on the way into every
// callback -- one pointer to the entry, which holds its own serial, so that
// the key and the value are read as one.
const Interpreter::SessionCode* Interpreter::sessionCode(const Loader& loader,
                                                         std::shared_ptr<const SessionCode> made) {
    struct Kept {
        uint64_t serial;
        std::shared_ptr<const SessionCode> code;
    };
    static std::atomic<const Kept*> hot{nullptr};
    const uint64_t serial = loader.serial();
    if (!made) {
        if (const Kept* h = hot.load(std::memory_order_acquire); h && h->serial == serial)
            return h->code.get();
    }
    static std::mutex m;
    static std::map<uint64_t, Kept> kept;
    std::lock_guard<std::mutex> g(m);
    auto it = kept.find(serial);
    if (it == kept.end()) {
        if (!made) return nullptr;
        it = kept.emplace(serial, Kept{serial, std::move(made)}).first;
    }
    hot.store(&it->second, std::memory_order_release);
    return it->second.code.get();
}

// What the two sides say of the layout of the state they share, a row a size
// or a field: the library's, from ios32_interpreter_format(), and this program's,
// from the header it was compiled with.
std::vector<Interpreter::LayoutRow> Interpreter::layoutRows(const Ios32InterpreterFormat& f) {
    std::vector<LayoutRow> rows = {
        {"cpu_size", f.cpu_size, uint32_t(sizeof(Ios32Cpu))},
        {"record_size", f.record_size, uint32_t(sizeof(Record))},
        {"interpreter_size", f.interpreter_size, uint32_t(sizeof(Ios32Interpreter))},
        {"check_size", f.check_size, uint32_t(sizeof(Ios32InterpreterCheck))},
        {"op_count", f.op_count, uint32_t(OP_COUNT)},
        {"cpu.d", f.cpu_d, uint32_t(offsetof(Ios32Cpu, d))},
        {"cpu.fpscr", f.cpu_fpscr, uint32_t(offsetof(Ios32Cpu, fpscr))},
        {"cpu.ge", f.cpu_ge, uint32_t(offsetof(Ios32Cpu, ge))},
    };
#define IOS32_FIELDS(X)                                                              \
    X(base) X(code) X(pcmap) X(linear) X(pcmap_base) X(pcmap_count) X(code_count)   \
    X(slide) X(stub_lo) X(stub_span) X(steps) X(fused_pairs) X(stop_pc)              \
    X(stop_import) X(fault_addr) X(stop) X(want_mode) X(last_was_call)               \
    X(took_backward) X(run_flags) X(standin_count) X(standin_range) X(standins)     \
    X(mwatch_lo) X(mwatch_hi) X(null_page_faults) X(tls_base) X(host) X(stop_record) \
    X(check) X(turns_from) X(tally) X(jit_seen) X(imports) X(stub_sections)          \
    X(stub_section_count) X(fast_traps) X(fast_answered) X(region_memory) X(region_end) \
    X(arrive_host)
    size_t k = 0;
#define IOS32_ROW(F) rows.push_back({#F, f.field[k++], uint32_t(offsetof(Ios32Interpreter, F))});
    IOS32_FIELDS(IOS32_ROW)
#undef IOS32_ROW
#undef IOS32_FIELDS
    static_assert(sizeof f.field / sizeof f.field[0] == 41, "a row for every field the format has");
    return rows;
}

// Every record a guest runs is run by the Rust library, on this object's
// first 936 bytes, and there is no C++ that runs one in its place: so the
// library has to have been built for the layout this program was. Built from
// one tree it was -- both are compiled against ios32/rust/interpreter_layout.def,
// and neither compiles while it disagrees with it. What that cannot see is a
// library from another tree linked into this program, and that is refused
// here: the sentence for a library that says `f` of itself, naming both
// layouts, or nothing where it is this program's.
std::string Interpreter::layoutRefusal(const Ios32InterpreterFormat& f) {
    const LayoutRow* apart = nullptr;
    const std::vector<LayoutRow> rows = layoutRows(f);
    for (const LayoutRow& row : rows)
        if (row.library != row.program && !apart) apart = &row;
    if (!apart) return {};
    char line[512];
    snprintf(line, sizeof line,
             "ios32: the Rust interpreter linked into this program was built for another layout of the "
             "state it shares with it, and no record can be run: the library has a register file of %u "
             "bytes, a record of %u and a state of %u, with %u opcodes; this program %u, %u and %u, with %u; "
             "the first of them apart is %s, %u in the library and %u here (m32run --interpreter-format)",
             f.cpu_size, f.record_size, f.interpreter_size, f.op_count, uint32_t(sizeof(Ios32Cpu)),
             uint32_t(sizeof(Record)), uint32_t(sizeof(Ios32Interpreter)), uint32_t(OP_COUNT), apart->name,
             apart->library, apart->program);
    return line;
}

// Asked once, as the process starts, before anything can make an interpreter.
namespace {
[[maybe_unused]] const bool kLibraryIsThisLayout = [] {
    const std::string refusal = Interpreter::layoutRefusal(*ios32_interpreter_format());
    if (!refusal.empty()) {
        fprintf(stderr, "%s\n", refusal.c_str());
        abort();
    }
    return true;
}();
}  // namespace

Interpreter::~Interpreter() {
#if IOS32_JIT
    // What it counted of the slices its session's JIT ran, said to the JIT
    // while this interpreter can still say it. Only a session's: a JIT that
    // is one interpreter's has asked already, and the number of a session
    // that is gone may be another's by now.
    if (jit_ != 0 && g_jits[jit_].session.load(std::memory_order_acquire) == &loader_) handInTally();
#endif
    recompilerForgetWatchInterpreter(this);
}

#if IOS32_JIT
// A slice of the JIT's that this interpreter has open, ended as the JIT's
// loop ends one (Jit::run, rust/crates/ios32-jit/src/run.rs): it is counted,
// with the instructions the interpreter has run since it began. For a slice
// that did not end there: one a fault taken in C++ left, under an arrival.
void Interpreter::endTallySlice() {
    if (!tally_.open) return;
    tally_.open = 0;
    ++tally_.slices;
    tally_.steps += steps_ - tally_.from;
}

void Interpreter::handInTally() {
    if (jit_ == 0 || jit_ > kMaxJits) return;
    endTallySlice();
    uint64_t counts[sizeof(Ios32Tally) / sizeof(uint64_t)];
    memcpy(counts, &tally_, sizeof counts);
    // The first two words are of a slice that is open, and none is.
    for (size_t k = 2; k < sizeof counts / sizeof counts[0]; ++k)
        if (counts[k]) g_jits[jit_].handed[k].fetch_add(counts[k], std::memory_order_relaxed);
    tally_ = {};
}

// What the interpreters of JIT `number` have handed in since this was last
// asked, taken into the JIT itself, which is where its counts are read:
// asked by whoever reads them, while the JIT is there.
void takeHandedIn(uint32_t number) {
    if (number == 0 || number > kMaxJits) return;
    Ios32Jit* jit = g_jits[number].jit.load(std::memory_order_acquire);
    if (!jit) return;
    uint64_t counts[sizeof(Ios32Tally) / sizeof(uint64_t)] = {};
    for (size_t k = 2; k < sizeof counts / sizeof counts[0]; ++k)
        counts[k] = g_jits[number].handed[k].exchange(0, std::memory_order_relaxed);
    Ios32Tally tally;
    memcpy(&tally, counts, sizeof tally);
    ios32_jit_take(jit, &tally);
}

void forgetHandedIn(uint32_t number) {
    if (number == 0 || number > kMaxJits) return;
    for (auto& count : g_jits[number].handed) count.store(0, std::memory_order_relaxed);
}

Ios32Jit* jitNumbered(uint32_t number) {
    return number == 0 || number > kMaxJits ? nullptr : g_jits[number].jit.load(std::memory_order_acquire);
}
#endif

// One entry of an image's table of stand-ins: the function at `addr`, bit 0
// saying Thumb, already slid to where its image is, and the stand-in asked
// for. A harness that has no image with the table it wants hands entries in
// here too (addStandin).
void Interpreter::takeStandin(uint32_t addr, uint32_t id) {
    ownCode();
    const uint32_t at = addr & ~1u;
    // The stand-in runs when the guest arrives at this address, and the
    // loop cannot tell an arrival that is a call from one that is not:
    // last_was_call_ is only computed when a recompiler is linked, and on
    // a phone there is none. This is what that check was for -- a
    // function whose first instruction is also its loop head passes
    // through its own entry every iteration, and running the whole
    // function again from there would be wrong.
    //
    // A function that begins by pushing cannot be such a loop: the push
    // would run every iteration and the stack would not survive it. So
    // the entry is required to be one, which is exact rather than
    // heuristic, and costs nothing at run time.
    if (memory_.regionEnd(at) < static_cast<uint64_t>(at) + 4) return;
    const bool thumb = (addr & 1) != 0;
    const uint16_t h = memory_.read<uint16_t>(at);
    const uint32_t w = memory_.read<uint32_t>(at);
    const bool push =
        thumb ? ((h & 0xFE00u) == 0xB400u ||          // PUSH {list}
                 (w & 0x0000FFFFu) == 0x0000E92Du)    // STMDB sp!, wide
              : ((w & 0x0FFF0000u) == 0x092D0000u);   // STMDB sp!, ARM
    if (!push) {
        fprintf(stderr,
                "ios32: standin %u at %#x does not begin by pushing; not "
                "taken, because its entry cannot be shown to be one only "
                "a call reaches\n",
                id, at);
        return;
    }
    standin_entries_.push_back({at, id});
    ios32_standins_note_registered(1);
}

// The table in the order of its addresses, and the Rust loop told of it: how
// many, where they are, and the span one compare asks before the table is
// read (Ios32Interpreter::standin_range). With stand-ins turned off
// (IOS32_NO_STANDINS) the loop is told of none, as runLoop asks about none.
//
// The table is this interpreter's own. An interpreter is made over the images
// its loader has at that moment -- the constructor adds every one -- and runs
// on one thread at a time; nothing adds an image to one that has run. So the
// table is whole before the first slice and no thread reads it half made. A
// library loaded later in the session is in the table of every interpreter
// made after it, which is each callback's and each new thread's: the same
// rule its records and its stubs come by.
void Interpreter::settleStandins() {
    // With none, or with them off, the loop is told nothing: the three are
    // nought as the object was made, which is a span no pc is inside.
    if (standin_entries_.empty()) return;
    have_standins_ = ios32_standins_enabled();
    if (!have_standins_) return;
    std::sort(standin_entries_.begin(), standin_entries_.end(),
              [](const Ios32Standin& a, const Ios32Standin& b) { return a.addr < b.addr; });
    standin_count_ = static_cast<uint32_t>(standin_entries_.size());
    standins_ = standin_entries_.data();
    // Two more than the last is past the first: the last address with bit 0
    // set is inside, and the address after that is not.
    const uint64_t span = uint64_t(standin_entries_.back().addr - standin_entries_.front().addr) + 2;
    standin_range_ = (span << 32) | standin_entries_.front().addr;
    // What a JIT noted of this interpreter's kind is of the table before this.
    jit_seen_ = 0;
}

void Interpreter::addStandin(uint32_t addr, StandinId id) {
    takeStandin(addr, static_cast<uint32_t>(id));
    settleStandins();
}

void Interpreter::addImage(const Image& img, uint32_t slide) {
    ownCode();
    ImageCode im;
    im.slide = slide;
    im.pcmap_base = img.header().pcmap_base + slide;
    im.pcmap_count = img.header().n_pcmap;
    im.code_count = img.header().n_code;
    im.pcmap = img.pcmap();
    im.code = img.code();
    im.linear = img.linearNext();
    images_.push_back(im);
    // What this image says a stand-in exists for. Slid, because a library is
    // loaded wherever it fits and the table holds the address it was built
    // for. An image from before the table existed has none, and so does every
    // image of an app that carries no library this host stands in for.
    for (uint32_t k = 0; k < img.substitutionCount(); ++k) {
        const StandinEntry& e = img.substitutions()[k];
        takeStandin(((e.addr & ~1u) + slide) | (e.addr & 1u), e.id);
    }
    settleStandins();
    // And where this image's import stubs are, so the three instructions each
    // of them spends deciding something the loader already decided can be
    // skipped. See addStubs.

    // The first one is also the cache, so a run that never leaves the
    // executable never looks at the list at all.
    if (images_.size() == 1) {
        pcmap_base_ = im.pcmap_base;
        pcmap_count_ = im.pcmap_count;
        code_count_ = im.code_count;
        pcmap_ = im.pcmap;
        code_ = im.code;
        linear_ = im.linear;
        slide_ = im.slide;
    }
}

// See cpu.h. The form is fixed and is checked word for word rather than
// pattern-matched loosely:
//
//   ldr ip, [pc, #4]     e59fc004
//   add ip, pc, ip       e08fc00c
//   ldr pc, [ip]         e59cf000
//   .word offset
//
// pc for the first is A+8, so ip is the word at A+12 -- the offset. pc for
// the second is A+12, so the pointer is A+12+offset. A stub whose three
// instructions are not exactly these is left alone; there is no partial
// credit for guessing at one.
// The decoded stubs for one image at one slide, worked out once.
//
// callGuest builds an Interpreter for every callback into the guest, and this
// is a function of bytes that do not change -- so doing it per interpreter
// charged every framework callback a full decode of the section before it ran
// an instruction. A guest can have more than a thousand of them.
// The key is the image's serial and the section's guest address, never the
// host pointer to either. A pointer here is a key the allocator reissues: the
// entry outlives the image it was built from, the next session's image is
// mapped moments after that one was freed, and `new` hands back the block it
// just took. Two apps run one after the other showed it -- the second
// app's stubs came back holding the first app's lazy-pointer addresses, every
// static initialiser branched into an image that was no longer there, and the
// app did not launch at all.
std::shared_ptr<const std::vector<uint32_t>> cachedStubs(
    uint64_t image_serial, uint32_t section_addr, uint32_t slide,
    const std::function<std::vector<uint32_t>()>& build) {
    static std::mutex m;
    static std::map<std::tuple<uint64_t, uint32_t, uint32_t>,
                    std::shared_ptr<const std::vector<uint32_t>>> cache;
    const auto k = std::make_tuple(image_serial, section_addr, slide);
    {
        std::lock_guard<std::mutex> g(m);
        auto it = cache.find(k);
        if (it != cache.end()) return it->second;
    }
    // Built outside the lock: two interpreters racing here do the work twice
    // and one of them throws its copy away, which is cheaper than holding a
    // process-wide lock across a decode.
    auto made = std::make_shared<const std::vector<uint32_t>>(build());
    std::lock_guard<std::mutex> g(m);
    auto [it, fresh] = cache.emplace(k, made);
    return it->second;
}

const Interpreter::StubTables* Interpreter::cachedStubTables(
    const Loader& loader, const Interpreter& maker, const Image& img) {
    // The last loader asked for, read without a lock. A session runs one
    // loader and callGuest makes an Interpreter for every callback into the
    // guest, so this is the path that matters and a process-wide acquire on
    // it is what a guest thread beside a callback ends up waiting behind.
    //
    // A thread_local memo was tried first and measured worse -- Darwin
    // reaches a thread_local through a call into __tlv_get_addr, and two of
    // those cost more than the uncontended acquire they replaced. Two atomics
    // and no call is what the straight line can afford.
    static std::atomic<uint64_t> hot_key{0};
    static std::atomic<const StubTables*> hot_val{nullptr};
    if (hot_key.load(std::memory_order_acquire) == loader.serial()) {
        if (const StubTables* v = hot_val.load(std::memory_order_acquire))
            return v;
    }
    // A thread_local memo in front of this was tried, to keep the map's
    // process-wide lock off the path every callback takes, and measured
    // worse: 50-78% on the share harness against 78-80% without it. Darwin
    // reaches a thread_local through a call into __tlv_get_addr, and two of
    // those cost more than the uncontended acquire they were meant to save --
    // the same reason the fault jump buffer is a copy rather than an index.
    static std::mutex m;
    // Owns them for the life of the process; see Interpreter::stubs_.
    static std::map<uint64_t,
                    std::shared_ptr<const Interpreter::StubTables>> cache;
    {
        std::lock_guard<std::mutex> g(m);
        auto it = cache.find(loader.serial());
        if (it != cache.end()) {
            hot_val.store(it->second.get(), std::memory_order_release);
            hot_key.store(loader.serial(), std::memory_order_release);
            return it->second.get();
        }
    }
    // Built here, by the interpreter that asked, and not handed in as a
    // std::function: the lambda that was handed in did not fit its small
    // buffer, so every interpreter made -- one for every call into the guest
    // -- allocated a block for it and freed it, the cached answer above
    // notwithstanding.
    auto made = std::make_shared<const Interpreter::StubTables>([&] {
        StubTables t;
        maker.addStubs(img, 0, t);
        for (const auto& [lib, slide] : loader.images())
            if (lib != &img) maker.addStubs(*lib, slide, t);
        for (const StubSection& sec : t.sec)
            t.flat.push_back({sec.lo, sec.hi, sec.stride, static_cast<uint32_t>(sec.ptr->size()),
                              sec.ptr->data()});
        return t;
    }());
    std::lock_guard<std::mutex> g(m);
    const StubTables* kept =
        cache.emplace(loader.serial(), made).first->second.get();
    hot_val.store(kept, std::memory_order_release);
    hot_key.store(loader.serial(), std::memory_order_release);
    return kept;
}

void Interpreter::addStubs(const Image& img, uint32_t slide,
                           StubTables& into) const {
    // The losing arm, kept for the same reason entrySection keeps one: the
    // claim here is that reading the pointer is the same answer the three
    // instructions would have reached, and the only way to check a claim like
    // that is to be able to run both.
    static const bool off = [] {
        const char* v = getenv("IOS32_NOSTUBS");
        return v && strcmp(v, "0") != 0;
    }();
    if (off) return;
    // All three forms a linker of this era emits, because all three are the
    // same hop and the corpus is split across them: of twenty-eight staged
    // apps, twelve use __symbolstub1, eight __picsymbolstub4, one
    // __symbol_stub4 and seven have no stubs at all. Taking only the sixteen-
    // byte form would have been an optimisation for eight apps wearing a
    // general one's clothes.
    //
    // The stride is the section's reserved2 in the Mach-O and the image does
    // not carry it, so it comes from the name instead. That is safe because
    // the name and the stride are the same fact: a section called
    // __symbolstub1 is four bytes an entry wherever it appears, and the
    // encoding below is checked word for word anyway -- a section whose
    // entries do not all match its form contributes nothing.
    struct Form {
        const char* name;
        uint32_t stride;
    };
    static const Form kForms[] = {
        {"__symbolstub1", 4},      // ldr pc, [pc, #imm]
        {"__picsymbolstub4", 16},  // ldr ip,[pc,#4]; add ip,pc,ip; ldr pc,[ip]
        {"__symbol_stub4", 12},    // ldr ip,[pc,#0]; ldr pc,[ip]
    };
    for (const Form& form : kForms) {
        const ImageSection* sec = img.findSection("__TEXT", form.name);
        if (!sec || sec->size < form.stride) continue;
        const uint32_t stride = form.stride;
        StubSection out;
        out.lo = sec->addr + slide;
        out.stride = stride;
        out.hi = out.lo + sec->size - (sec->size % stride);
        const size_t count = (sec->size - (sec->size % stride)) / stride;
        const uint32_t lo = out.lo;
        out.ptr = cachedStubs(img.serial(), sec->addr, slide,
                              [&]() -> std::vector<uint32_t> {
        std::vector<uint32_t> ptrs(count, 0);
        for (size_t i = 0; i < ptrs.size(); ++i) {
            const uint32_t at = lo + static_cast<uint32_t>(i) * stride;
            if (memory_.regionEnd(at) < static_cast<uint64_t>(at) + stride) continue;
            const uint32_t w0 = memory_.read<uint32_t>(at);
            uint32_t ptr = 0;
            if (stride == 4) {
                // ldr pc, [pc, #imm12]. pc reads as the instruction's address
                // plus eight, so the pointer is there plus the immediate.
                if ((w0 & 0xFFFFF000u) != 0xe59ff000u) continue;
                ptr = at + 8 + (w0 & 0xFFFu);
            } else if (stride == 12) {
                // ldr ip, [pc, #0]; ldr pc, [ip]. The word after them is the
                // pointer's own address, absolute.
                if (w0 != 0xe59fc000u || memory_.read<uint32_t>(at + 4) != 0xe59cf000u)
                    continue;
                ptr = memory_.read<uint32_t>(at + 8);
            } else {
                if (w0 != 0xe59fc004u ||
                    memory_.read<uint32_t>(at + 4) != 0xe08fc00cu ||
                    memory_.read<uint32_t>(at + 8) != 0xe59cf000u)
                    continue;
                ptr = at + 12 + memory_.read<uint32_t>(at + 12);
            }
            // The pointer has to be somewhere the guest really has, and it is
            // read on every call through this stub, so it is checked once
            // here instead.
            if (memory_.regionEnd(ptr) < static_cast<uint64_t>(ptr) + 4) continue;
            ptrs[i] = ptr;
        }
        // A four-byte stub section whose words are not stubs at all: the last
        // page of a crypt range a cracker of the era did not decrypt. Every
        // import call then runs ciphertext as ARM and stops on "unsupported IR
        // op". What each stub would have done is still known -- the linker lays
        // the stubs and the lazy pointers out in one order, an entry each -- so
        // where the pointer table has exactly as many entries, stub i reads
        // pointer i.
        if (stride == 4) {
            size_t missing = 0;
            for (uint32_t v : ptrs) missing += v == 0;
            const ImageSection* lazy = img.findSection("__DATA", "__la_symbol_ptr");
            if (!lazy) lazy = img.findSection("__DATA", "__lazy_symbol");
            if (missing && lazy && lazy->size / 4 == ptrs.size()) {
                for (size_t i = 0; i < ptrs.size(); ++i)
                    if (!ptrs[i]) ptrs[i] = lazy->addr + slide + static_cast<uint32_t>(i) * 4;
                fprintf(stderr,
                        "ios32: %zu of %zu stubs in %s are not stubs -- an undecrypted "
                        "page -- so each is answered from its lazy pointer by position\n",
                        missing, ptrs.size(), form.name);
            }
        }
        return ptrs;
        });
        uint32_t taken = 0;
        for (uint32_t v : *out.ptr) taken += v != 0;
        if (!taken) continue;
        // Once per image, and only when there is something to say. An
        // optimisation that cannot report having fired reads exactly like one
        // that works.
        // Once per image rather than once per process: a `static bool` here
        // said it for the first app of a run and never again, so the second
        // app's stubs -- the ones that turned out to be worth looking at --
        // were silent by construction.
        static std::atomic<uint64_t> said{0};
        if (said.exchange(img.serial()) != img.serial()) {
            fprintf(stderr,
                    "ios32: %u of %zu import stubs answered from their pointer "
                    "rather than run\n",
                    taken, out.ptr->size());
        }
        into.lo = out.lo < into.lo ? out.lo : into.lo;
        const uint32_t top = into.lo + into.span;
        into.span = (out.hi > top ? out.hi : top) - into.lo;
        into.sec.push_back(std::move(out));
    }
}

// How many instructions the stub at `pc` would have run: its whole entry but
// for the trailing word the two indirect forms carry.
uint32_t Interpreter::stubInstructionsAt(uint32_t pc) const {
    if (!stubs_) return 0;
    for (const StubSection& s : stubs_->sec)
        if (pc >= s.lo && pc < s.hi) return s.stride == 16 ? 3 : s.stride / 4;
    return 0;
}

uint32_t Interpreter::stubPointerFor(uint32_t pc) const {
    if (!stubs_) return 0;
    for (const StubSection& s : stubs_->sec) {
        if (pc < s.lo || pc >= s.hi) continue;
        // Relative to the section, not to zero. A guest's __picsymbolstub4 can
        // begin eight past a sixteen-byte boundary, so every stub in it does
        // too -- and an alignment test against the address itself refused every
        // one of them while the table sat there fully built. Nothing said so:
        // the hop simply never happened and the instruction count was identical
        // either way.
        const uint32_t off = pc - s.lo;
        if (off % s.stride != 0) return 0;
        return (*s.ptr)[off / s.stride];
    }
    return 0;
}

uint32_t Interpreter::standinFor(uint32_t pc) const {
    // Linear because the list is one or two entries long and a bisection over
    // that is slower than the compares it replaces. If it ever grows past a
    // handful this wants to become the lower_bound the recompiler's table
    // uses.
    for (const Ios32Standin& s : standinList())
        if (s.addr == pc) return s.id;
    return 0;
}

namespace {
// Interpreter::want_mode_: the instruction set the last arrival named, and
// how. kWantByValue marks a set read off bit 0 of an address the guest had in
// a register or in memory, which is the processor's rule and also the one
// place a pointer that lost its bit somewhere -- the shipped libxml2 keeps
// one in its __data, and the pc map has always absorbed it -- would be
// believed. Without it the set is the instruction's own: a `bl`, a `b`, a
// `blx #imm`, which nothing outside the encoding decides.
constexpr uint8_t kWantArm = 1;
constexpr uint8_t kWantThumb = 2;
constexpr uint8_t kWantByValue = 4;
// Interworking: bit 0 of the address is the instruction set.
inline uint8_t modeOfTarget(uint32_t target) {
    return static_cast<uint8_t>(((target & 1) ? kWantThumb : kWantArm) | kWantByValue);
}
}  // namespace

namespace {
// Code lowered while the guest runs, one run of straight-line instructions at
// a time, each shaped like a small image of its own -- a pcmap over the
// halfwords it covers, its records, and which of them fall through to the
// next -- so that the fetch loop runs it exactly as it runs an image's code,
// fast path and all. See Interpreter::lowerOnDemand.
//
// Process-wide, because every guest thread has an interpreter of its own and a
// run lowered by one is code for all of them; added to and never changed, so
// a run's arrays stay where they are for as long as anything has them
// cached. The previous app's are moved to `retired` rather than freed, for
// the same reason: a thread of that session that has not quite gone may
// still be looking at one.
struct OnDemandRun {
    uint32_t lo = 0, slide = 0;
    std::vector<uint32_t> pcmap;
    std::vector<Record> code;
    std::vector<uint8_t> linear;
};
std::shared_mutex g_ondemand_mu;
std::vector<std::unique_ptr<OnDemandRun>> g_ondemand;   // sorted by lo
std::vector<std::unique_ptr<OnDemandRun>> g_ondemand_retired;
std::atomic<uint32_t> g_ondemand_count{0};

// Ranges outside every image holding a copy of an image's text; see
// noteCodeCopiedOutOfAnImage. Under g_ondemand_mu, with the runs.
struct CodeCopy {
    uint32_t lo = 0, size = 0;
};
std::vector<CodeCopy> g_code_copies;
}  // namespace

void forgetCodeLoweredOnDemand() {
    std::unique_lock<std::shared_mutex> held(g_ondemand_mu);
    for (auto& run : g_ondemand) g_ondemand_retired.push_back(std::move(run));
    g_ondemand.clear();
    g_code_copies.clear();
    g_ondemand_count.store(0, std::memory_order_release);
}

void noteCodeCopiedOutOfAnImage(uint32_t lo, uint32_t size) {
    if (!size) return;
    std::unique_lock<std::shared_mutex> held(g_ondemand_mu);
    g_code_copies.push_back({lo, size});
}

const Record* Interpreter::recordAt(uint32_t addr) const {
    if (addr >= pcmap_base_) {
        const uint32_t slot = (addr - pcmap_base_) / 2;
        if (slot < pcmap_count_) {
            const uint32_t idx = pcmap_[slot];
            if (idx != kNoRecord && idx < code_count_) return &code_[idx];
            // A hole, which is the answer unless a run lowered on demand has
            // taken the address over; see lowerOnDemand.
            if (!g_ondemand_count.load(std::memory_order_acquire)) return nullptr;
        }
    }
    // Somewhere else -- a call into a library, or back out of one. Found once
    // and cached, because the next thousand fetches will be in the same image.
    auto cache = [&](uint32_t base, uint32_t count, const uint32_t* pcmap, const Record* code,
                     uint32_t ncode, const uint8_t* linear, uint32_t slide) {
        pcmap_base_ = base;
        pcmap_count_ = count;
        code_count_ = ncode;
        pcmap_ = pcmap;
        code_ = code;
        linear_ = linear;
        slide_ = slide;
    };
    for (const ImageCode& im : imageList()) {
        if (addr < im.pcmap_base) continue;
        const uint32_t slot = (addr - im.pcmap_base) / 2;
        if (slot >= im.pcmap_count) continue;
        const uint32_t idx = im.pcmap[slot];
        if (idx == kNoRecord || idx >= im.code_count) continue;
        cache(im.pcmap_base, im.pcmap_count, im.pcmap, im.code, im.code_count, im.linear,
              im.slide);
        return &im.code[idx];
    }
    if (!g_ondemand_count.load(std::memory_order_acquire)) return nullptr;
    std::shared_lock<std::shared_mutex> held(g_ondemand_mu);
    // The last run starting at or below the address, then back from there:
    // runs can overlap where one was entered inside another's span.
    auto it = std::upper_bound(g_ondemand.begin(), g_ondemand.end(), addr,
                               [](uint32_t a, const std::unique_ptr<OnDemandRun>& r) {
                                   return a < r->lo;
                               });
    while (it != g_ondemand.begin()) {
        const OnDemandRun& r = **--it;
        const uint32_t slot = (addr - r.lo) / 2;
        if (slot >= r.pcmap.size()) continue;
        const uint32_t idx = r.pcmap[slot];
        if (idx == kNoRecord) continue;
        cache(r.lo, static_cast<uint32_t>(r.pcmap.size()), r.pcmap.data(), r.code.data(),
              static_cast<uint32_t>(r.code.size()), r.linear.data(), r.slide);
        return &r.code[idx];
    }
    return nullptr;
}

uint8_t Interpreter::modeWitness(uint32_t pc) const {
    // A register holding the address with bit 0 set is the pointer a `bx` or
    // a `blx` went through, or the return address a Thumb caller left; one
    // holding it exactly is the ARM kind. Both is no answer.
    bool thumb = false, arm = false;
    for (int r = 0; r < 15; ++r) {
        thumb |= cpu_.r[r] == (pc | 1);
        arm |= cpu_.r[r] == pc;
    }
    return thumb == arm ? 0 : thumb ? kWantThumb : kWantArm;
}

namespace {
// IOS32_ARRIVAL_WHOLE=0: the instruction a run starts on is refused, as every
// later one is, where the walk has a record starting at its second halfword.
bool arrivalIsWhole() {
    static const bool on = [] {
        const char* v = getenv("IOS32_ARRIVAL_WHOLE");
        return !(v && v[0] == '0');
    }();
    return on;
}
}  // namespace

// The code at `pc` in the instruction set the branch that reached it named,
// where the image has it in the other one or not at all.
//
// The image's map of what is code is the offline walk's, and where the walk
// could not follow -- a function entered through a pointer the guest computed,
// a table its loader decrypted, a constructor list held as offsets -- it is the
// sweep's guess, in the mode of the range. Marmalade's games call Thumb
// functions that way from ARM, and every one arrived on ARM records: "no IR",
// "unsupported", or garbage run as code. The branch that arrives is the one
// witness that cannot be wrong, because it is what the processor would
// switch on.
//
// So the run of straight-line code from `pc` is lowered now, in that mode,
// through the same lowering the image was built with, and up to the first
// instruction after which control cannot fall through. Over the sweep's
// guesses and the holes always; over what the walk reached in the other set
// only when the branch named this one itself (`named`), because what the
// registers suggest is a guess too. The run stops before code the walk reached
// in this set. The image's map gives the run's addresses up, and the fetch
// finds them in the run from then on -- for every thread, since the map is
// shared.
const Record* Interpreter::lowerOnDemand(uint32_t pc, bool thumb, OnDemandTrust trust) {
    const ImageCode* owner = nullptr;
    for (const ImageCode& im : imageList()) {
        if (pc < im.pcmap_base) continue;
        if ((pc - im.pcmap_base) / 2 < im.pcmap_count) {
            owner = &im;
            break;
        }
    }
    // Or a copy of an image's text the guest made outside it, which has no map
    // of its own at all: every address in it is a hole, and the run is bounded
    // by the copy instead of the image. Mono's AOT trampolines are the case.
    // The runtime takes two pages, gives back the upper one and has
    // vm_remap put its image's trampoline page there; each trampoline loads
    // what it was made for from the page below it, pc-relative, so it has to
    // be lowered at the copy's address and not run as the image's original.
    uint64_t copy_lo = 0, copy_hi = 0;
    if (!owner) {
        std::shared_lock<std::shared_mutex> held(g_ondemand_mu);
        for (const CodeCopy& c : g_code_copies) {
            if (pc >= c.lo && pc - c.lo < c.size) {
                copy_lo = c.lo;
                copy_hi = static_cast<uint64_t>(c.lo) + c.size;
                break;
            }
        }
    }
    if ((!owner && !copy_hi) || (!thumb && (pc & 3)) || (pc & 1)) return nullptr;
    auto mainSlot = [&](uint32_t a) -> uint32_t* {
        if (!owner || a < owner->pcmap_base) return nullptr;
        const uint32_t slot = (a - owner->pcmap_base) / 2;
        return slot < owner->pcmap_count ? const_cast<uint32_t*>(&owner->pcmap[slot]) : nullptr;
    };
    // What the image's map holds at an address, as far as the run is
    // concerned. The walk's reading in this set is code the run has joined,
    // and stops it. The walk's reading in the other set is given up only to
    // a branch that named this one -- the processor switches on what that
    // branch says and on nothing the walk inferred -- and, where it named it
    // by an address's bit 0, only to a run that starts the way a function
    // does; see below.
    const bool over_walk = trust != OnDemandTrust::kWitness;
    auto walkedThere = [&](uint32_t a, bool same) {
        const uint32_t* slot = mainSlot(a);
        if (!slot) return false;
        const uint32_t idx = __atomic_load_n(slot, __ATOMIC_RELAXED);
        if (idx == kNoRecord || idx >= owner->code_count) return false;
        const Record& r = owner->code[idx];
        if (r.cond & kCondUnverified) return false;
        return (((r.flags & IF_THUMB) != 0) == thumb) == same;
    };
    auto stops = [&](uint32_t a) {
        if (!owner) return a < copy_lo || a >= copy_hi;  // past the copy, the same
        if (!mainSlot(a)) return true;  // past the image: nothing of the run may go there
        return walkedThere(a, true) || (!over_walk && walkedThere(a, false));
    };
    if (stops(pc)) return nullptr;
    const bool takes_walked = walkedThere(pc, false);

    constexpr size_t kMaxRun = 1024;
    const uint64_t image_end =
        owner ? static_cast<uint64_t>(owner->pcmap_base) + owner->pcmap_count * 2 : copy_hi;
    const uint32_t room = static_cast<uint32_t>(std::min<uint64_t>(image_end - pc, kMaxRun * 4));
    if (!memory_.isMapped(pc) || memory_.regionEnd(pc) < static_cast<uint64_t>(pc) + 2) return nullptr;
    const uint32_t readable =
        static_cast<uint32_t>(std::min<uint64_t>(room, memory_.regionEnd(pc) - pc));
    std::vector<Record> got(kMaxRun);
    size_t n = ios32_lower_run(static_cast<const uint8_t*>(memory_.host(pc)), readable, pc, thumb,
                               reinterpret_cast<Ios32Record*>(got.data()), kMaxRun);
    // An encoding the decoder has no name for, where the guest has arrived in
    // code it made outside an image: the record the image's map makes of one
    // (a filler of capstone's SKIPDATA, lowered as UNSUPPORTED with no
    // instruction's number), alone, so that the arrival stops on a record of
    // its own as it would in an image -- and is the SIGILL a device raises
    // there where the guest has a handler for it (ObjCBridge::guestSignalOf)
    // -- rather than on no code at all. A Thumb one is as long as its first
    // halfword says. Inside an image it is no code, as it was: there the map
    // made what it could of the encoding, and an arrival the map has nothing
    // for is somewhere no instruction is.
    if (!n) {
        if (owner) return nullptr;
        const uint16_t first = memory_.read<uint16_t>(pc);
        const uint8_t size = !thumb || (first & 0xF800u) >= 0xE800u ? 4 : 2;
        if (readable < size) return nullptr;
        Record filler{};
        filler.op = OP_UNSUPPORTED;
        filler.cond = COND_AL;
        filler.flags = thumb ? IF_THUMB : 0;
        filler.rd = filler.rn = filler.rm = filler.rs = kNoReg;
        filler.shift_type = 0xFF;
        filler.size = size;
        got[0] = filler;
        n = 1;
    }

    // Where control cannot go on to the next instruction: an unconditional
    // branch or return of any kind, a write to pc, a table branch, a stop.
    auto ends = [](const Record& in) {
        if (in.op == OP_UDF || in.op == OP_UNSUPPORTED || in.op == OP_TBB || in.op == OP_TBH)
            return true;
        if ((in.cond & kCondMask) < COND_AL) return false;
        if (in.op == OP_B || in.op == OP_BX) return true;
        if (in.op == OP_LDM) return (in.imm & (1u << kRegPC)) != 0;
        if (in.op == OP_STR || in.op == OP_STRB || in.op == OP_STRH || in.op == OP_STRD ||
            in.op == OP_STM)
            return false;
        return in.rd == kRegPC;
    };
    // The instruction the guest is at is run whole, whatever the walk has
    // starting at its second halfword: the processor fetches four bytes here
    // and has no way into the middle of them, so a record of the walk's that
    // begins there is a misreading, and it is given up with the rest below.
    // The walk makes such records where it takes the words behind a literal
    // pool for more code -- strings read as Thumb, one of whose "loads" marks
    // two words of a real function as a literal and the word after them as
    // the pool's exit. That exit can be the second half of a `bl`, and a run
    // that stopped in front of the `bl` and then refused it as its own first
    // instruction left the guest with no instruction at an address it had
    // fallen through to, or returned to.
    //
    // Only for an arrival whose instruction set something said: the encoding
    // of the instruction before, or the bit 0 of the address branched
    // through. One read off the registers is a guess, and a record of the
    // walk's inside what it guesses is as good a reading as the guess is.
    // And only for the first: a later instruction of the run is one the guest
    // has not reached, and stops in front of the walk's record as before.
    const bool whole_first = over_walk && arrivalIsWhole();
    auto outside = [&](uint32_t a) {
        return owner ? !mainSlot(a) : a < copy_lo || a >= copy_hi;
    };
    size_t keep = 0;
    uint32_t at = pc;
    for (; keep < n; ++keep) {
        const Record& in = got[keep];
        if (keep && stops(at)) break;
        if (in.size == 4 && (!keep && whole_first ? outside(at + 2) : stops(at + 2))) break;
        at += in.size;
        if (ends(in)) {
            ++keep;
            break;
        }
    }
    if (!keep) return nullptr;
    // A run that takes over what the walk read in the other set, on the word
    // of a pointer's bit 0, has to look like what such a pointer names: a
    // function, which saves lr before it does anything else. A guest's
    // start-up `bx ip` can reach an ARM constructor,
    // `ldr r0, [pc, #k]; push {r4, r5, lr}`, that the walk had read as
    // Thumb. The shipped libxml2's `blx r1` through an even pointer to a Thumb
    // `b.w` reads as `mrclt` in ARM, and is left as the walk has it.
    //
    // Or what a C++ compiler emits in front of one for a second base: the
    // this-adjusting thunk, which pushes nothing because it is not a frame.
    // `ldr ip, [pc, #k]; add ip, pc, ip; sub r0, r0, #n; bx ip`, or the same
    // with `ldr ip, [ip]` for a lazy pointer -- a literal into ip first, a
    // `bx ip` last, a handful of ordinary instructions between. The
    // Adobe AIR runtime reaches its renderer's second-base
    // virtuals through these, and one the walk had read as
    // Thumb: refused here, it ran as `stmia r0!, {r3}; b` into a landing pad
    // of another function, which read a local of a frame that was not there.
    //
    // Or the frame a compiler makes without a push: `sub sp, sp, #n` and then
    // lr stored into it, `str lr, [sp, #k]`. ActionScript methods compiled
    // ahead of time to ARM all begin that way, and one the walk had
    // read as Thumb was entered through the runtime's `bx r4`: refused here,
    // its Thumb reading ran to a halfword that is no instruction.
    //
    // Unless it is a return and no entry at all: what ends at `pc` is a call,
    // in the set the pointer names, and the instruction after a call is what
    // its callee's `bx lr` arrives at. The walk can have taken that one in the
    // other set first, as the exit of a literal pool it saw where the call is.
    // An ARM `blx` into a Thumb function came back to the walk's Thumb reading
    // of its caller's `ldr r1, [pc, #k]`, `asrs; b` into another function, and
    // a Marmalade game went on there with that caller's registers.
    auto returnsHere = [&] {
        for (uint32_t back : {2u, 4u}) {
            if (back == 2 && !thumb) continue;
            const Record* call = pc >= back ? recordAt(pc - back) : nullptr;
            if (call && call->size == back && ((call->flags & IF_THUMB) != 0) == thumb &&
                (call->op == OP_BL || call->op == OP_BLX_IMM || call->op == OP_BLX_REG))
                return true;
        }
        return false;
    };
    // Whether one of the first four of a run saves lr, by a push or in a frame.
    auto savesLr = [&](const Record* run, size_t count) {
        bool entry = false, frame = false;
        for (size_t i = 0; i < count && i < 4 && !entry; ++i) {
            const Record& in = run[i];
            if (in.op == OP_UNSUPPORTED || in.op == OP_UDF) break;
            entry = in.op == OP_STM && in.rn == kRegSP && (in.imm & (1u << kRegLR));
            if (!thumb && (in.cond & kCondMask) == COND_AL) {
                entry |= frame && in.op == OP_STR && in.rd == kRegLR && in.rn == kRegSP &&
                         !(in.flags & (IF_REG_OPERAND | IF_WRITEBACK | IF_SUBTRACT));
                frame |= in.op == OP_SUB && in.rd == kRegSP && in.rn == kRegSP &&
                         !(in.flags & (IF_REG_OPERAND | IF_SETFLAGS));
            }
        }
        return entry;
    };
    if (takes_walked && trust == OnDemandTrust::kValue && !returnsHere()) {
        bool entry = savesLr(got.data(), keep);
        // Or one that puts an argument in place and goes on into such a
        // function, by an ARM `b` to its first instructions: what a compiler
        // makes of a function that ends by calling another. A Marmalade game's
        // `mov r3, #0; b` in front of a `push {r0-r2, r4-r11, lr}` of its own,
        // reached only through its pointer, ran as the walk's Thumb reading of
        // the two words, and its loading thread stopped on an address that is
        // nowhere.
        const Record& tail = got[keep - 1];
        if (!entry && !thumb && tail.op == OP_B && (tail.cond & kCondMask) == COND_AL) {
            bool clean = true;
            for (size_t i = 0; i < keep; ++i)
                clean &= got[i].op != OP_UNSUPPORTED && got[i].op != OP_UDF;
            const uint32_t t = tail.imm & ~3u;
            if (clean && memory_.isMapped(t) && memory_.regionEnd(t) >= static_cast<uint64_t>(t) + 16) {
                Record there[4];
                entry = savesLr(there, ios32_lower_run(static_cast<const uint8_t*>(memory_.host(t)), 16, t, 0,
                                                       reinterpret_cast<Ios32Record*>(there), 4));
            }
        }
        if (!entry && !thumb && keep >= 3 && keep <= 6) {
            constexpr uint8_t kIp = 12;
            const Record& first = got[0];
            const Record& last = got[keep - 1];
            bool ordinary = true;
            for (size_t i = 0; i < keep; ++i)
                ordinary &= got[i].op != OP_UNSUPPORTED && got[i].op != OP_UDF;
            entry = ordinary && first.op == OP_LDR && first.rd == kIp &&
                    ((first.flags & IF_ABSOLUTE) || first.rn == kRegPC) &&
                    last.op == OP_BX && last.rm == kIp &&
                    (last.cond & kCondMask) == COND_AL;
        }
        // Or a leaf, which saves no lr because it calls nothing -- taken only
        // where the two readings cannot both be code: this one runs cleanly to
        // its return, and the walk's reading, followed down its straight line,
        // reaches an instruction that is no instruction before it reaches any
        // unconditional branch or return. Marmalade's
        // s3e_code reaches Thumb leaves the walk had read as ARM: through a
        // veneer's `bx ip` to `push {r4}` ... `pop {r4}; bx lr`, whose last
        // word is undefined as ARM, and through libgcc's `_call_via_r2` to a
        // four-instruction getter whose ARM reading runs on past its `bx lr`
        // into the next function's `adr`. Refused here, the render thread ran
        // the ARM reading and stopped on it before the first frame.
        //
        // Or where the walk's reading, followed the same way, leaves by an
        // unconditional `b` back into the middle of a straight line of the
        // walk's own: a function is not entered at an instruction its
        // neighbour falls into, and a thunk branches to an entry. The walk
        // took the word after a Thumb function's literal pool for more Thumb,
        // and a guest's audio queue property listener -- an ARM leaf,
        // `ldr r3, =k; cmp r2, r3; bxne lr; ...; bx r3`, reached only through
        // its pointer -- read as `adds r0, #16; b` into the middle of an
        // unzip method, which read through a null it had not loaded. The
        // instruction after a call is such a middle as much as any other: it
        // is reached when the callee returns, and the walk goes on after
        // every call. A sort comparator, `ldr r0, [r0, #k];
        // ldr r1, [r1, #k]; cmp r0, r1; ...; bx lr`, read as
        // `lsls r0, r7, #2; b` to the instruction after another function's
        // `bl`, and that function went on with the comparator's registers.
        //
        // Or where the leaf returns by ARM's `bx lr`, whatever the walk's
        // reading does: 0xe12fff1e is a whole word to come by, and what Thumb
        // makes of it is a NEON average of three registers no compiler had a
        // reason to pick. A game's `mov r0, #0; bx lr`, in front of a function
        // that pushes lr, read as `movs r0, r0; b` ahead into another, which
        // read through a null.
        if (!entry && keep > 0 && ends(got[keep - 1])) {
            bool clean = true;
            for (size_t i = 0; i < keep && clean; ++i)
                clean = got[i].op != OP_UNSUPPORTED && got[i].op != OP_UDF;
            // Whether the walk has a record ending exactly at `t`, in the set
            // it read `t` in, that is no branch or return -- so that `t` is
            // reached by falling into it, or by the return of the call that
            // record is.
            auto fallenInto = [&](uint32_t t, bool walk_thumb) {
                for (uint32_t back : {2u, 4u}) {
                    if (t < back) continue;
                    const uint32_t* slot = mainSlot(t - back);
                    if (!slot) continue;
                    const uint32_t idx = __atomic_load_n(slot, __ATOMIC_RELAXED);
                    if (idx == kNoRecord || idx >= owner->code_count) continue;
                    const Record& p = owner->code[idx];
                    if (((p.flags & IF_THUMB) != 0) != walk_thumb || p.size != back) continue;
                    if (p.cond & kCondUnverified) continue;
                    if (ends(p) || p.op == OP_B || p.op == OP_CBZ || p.op == OP_CBNZ) continue;
                    return true;
                }
                return false;
            };
            bool walk_broken = false, walk_lands_inside = false;
            uint32_t a = pc;
            for (int n = 0; clean && !walk_broken && n < 32; ++n) {
                const uint32_t* slot = mainSlot(a);
                if (!slot) break;
                const uint32_t idx = __atomic_load_n(slot, __ATOMIC_RELAXED);
                if (idx == kNoRecord || idx >= owner->code_count) break;
                const Record& r = owner->code[idx];
                if (((r.flags & IF_THUMB) != 0) == thumb) break;
                walk_broken = r.op == OP_UNSUPPORTED || r.op == OP_UDF;
                if (ends(r)) {
                    if (r.op == OP_B && (r.cond & kCondMask) == COND_AL) {
                        const uint32_t t = (r.imm + owner->slide) & ~1u;
                        walk_lands_inside = t < pc && fallenInto(t, !thumb);
                    }
                    break;
                }
                a += r.size ? r.size : 4;
            }
            const Record& last = got[keep - 1];
            const bool returns = !thumb && last.op == OP_BX && last.rm == kRegLR &&
                                 (last.cond & kCondMask) == COND_AL;
            entry = clean && (returns || walk_broken || walk_lands_inside);
        }
        if (!entry) {
            // Said a few times, as a run that is lowered is: the walk's
            // record in the other set is what runs from here.
            static std::atomic<uint32_t> refused{0};
            if (refused.fetch_add(1, std::memory_order_relaxed) < 8) {
                // With the words it did not read as one from: which of the two
                // readings is the code is a question about these.
                char words[8 * 9 + 1] = "";
                for (uint32_t i = 0; i < 8 && i * 4 + 4 <= readable; ++i)
                    snprintf(words + i * 9, sizeof words - i * 9, " %08x",
                             memory_.read<uint32_t>(pc + i * 4));
                fprintf(stderr,
                        "ios32: a pointer names %s at %#x, where the image has %s; the %s there "
                        "does not read as a function, and the image's record runs:%s\n",
                        thumb ? "Thumb" : "ARM", pc, thumb ? "ARM" : "Thumb",
                        thumb ? "Thumb" : "ARM", words);
            }
            return nullptr;
        }
    }
    got.resize(keep);
    for (Record& in : got) in.cond &= static_cast<uint8_t>(~kCondUnverified);

    auto run = std::make_unique<OnDemandRun>();
    run->lo = pc;
    // Lowered where it is, not where the image was built for: its addresses
    // already have the slide in them.
    run->slide = 0;
    const uint32_t span = at - pc;
    run->pcmap.assign(span / 2 + 1, kNoRecord);
    run->linear.assign(keep / 8 + 1, 0);
    uint32_t a = pc;
    for (size_t i = 0; i < keep; ++i) {
        run->pcmap[(a - pc) / 2] = static_cast<uint32_t>(i);
        if (i + 1 < keep && !recordInterworks(got[i]))
            run->linear[i >> 3] |= static_cast<uint8_t>(1u << (i & 7));
        a += got[i].size;
    }
    run->code = std::move(got);
    OnDemandRun* made = run.get();
    {
        std::unique_lock<std::shared_mutex> held(g_ondemand_mu);
        auto where = std::upper_bound(g_ondemand.begin(), g_ondemand.end(), pc,
                                      [](uint32_t v, const std::unique_ptr<OnDemandRun>& r) {
                                          return v < r->lo;
                                      });
        g_ondemand.insert(where, std::move(run));
        g_ondemand_count.fetch_add(1, std::memory_order_release);
    }
    // Then, and only then, the image's map gives the addresses up -- found in
    // the run before they are lost from the image, for a thread fetching here
    // at this moment.
    // Whether any of them was a record somebody had verified -- the walk's
    // reading in the other set, given up to a branch that named this one. An
    // arrival there was the Rust loop's own until now, and a JIT may have
    // made something that stands for it: see tellJitsOfAddressesGivenUp.
    bool was_verified = false;
    auto giveUp = [&](uint32_t at) {
        uint32_t* slot = mainSlot(at);
        if (!slot) return;
        const uint32_t idx = __atomic_load_n(slot, __ATOMIC_RELAXED);
        was_verified |= idx != kNoRecord && idx < owner->code_count &&
                        !(owner->code[idx].cond & kCondUnverified);
        __atomic_store_n(slot, kNoRecord, __ATOMIC_RELEASE);
    };
    a = pc;
    for (const Record& in : made->code) {
        giveUp(a);
        if (in.size == 4) giveUp(a + 2);
        a += in.size;
    }
#if IOS32_JIT
    if (was_verified) tellJitsOfAddressesGivenUp(pc, a - pc);
#else
    (void)was_verified;
#endif
    static std::atomic<uint32_t> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 64) {
        fprintf(stderr,
                owner ? "ios32: lowered %zu %s instructions at %#x as the guest arrived there "
                        "in that mode, where the image had none or the sweep's guess\n"
                      : "ios32: lowered %zu %s instructions at %#x as the guest arrived there "
                        "in that mode, in a copy of an image's text made outside it\n",
                made->code.size(), thumb ? "Thumb" : "ARM", pc);
    }
    pcmap_base_ = 0;  // the cache may be on the image; the next fetch looks again
    pcmap_count_ = 0;
    return recordAt(pc);
}

namespace {
// The ARM condition rules, one predicate each. Only ever evaluated at compile
// time, to fill the table below.
constexpr bool condRule(uint8_t cond, bool n, bool z, bool c, bool v) {
    switch (cond) {
        case COND_EQ: return z;
        case COND_NE: return !z;
        case COND_CS: return c;
        case COND_CC: return !c;
        case COND_MI: return n;
        case COND_PL: return !n;
        case COND_VS: return v;
        case COND_VC: return !v;
        case COND_HI: return c && !z;
        case COND_LS: return !c || z;
        case COND_GE: return n == v;
        case COND_LT: return n != v;
        case COND_GT: return !z && (n == v);
        case COND_LE: return z || (n != v);
        default: return true;  // AL and NV both execute here
    }
}

// Every condition against every NZCV, as one bit each: sixteen 16-bit masks.
//
// Asking the rules directly is a sixteen-way jump table on a value that is
// almost always AL, and the branch is unpredictable when it is not. A profile
// of an interpreted run put 6% of the whole thing in this one test. Built from
// the predicates above rather than written out, so there is still one
// statement of what each condition means.
struct CondTable {
    uint16_t mask[16];
    constexpr CondTable() : mask() {
        for (uint32_t cc = 0; cc < 16; ++cc) {
            for (uint32_t f = 0; f < 16; ++f) {
                if (condRule(static_cast<uint8_t>(cc), f & 8, f & 4, f & 2, f & 1)) {
                    mask[cc] |= static_cast<uint16_t>(1u << f);
                }
            }
        }
    }
};
constexpr CondTable kCondTable;
}  // namespace

bool Interpreter::condHolds(uint8_t cond) const {
    const uint32_t f = (cpu_.n ? 8u : 0u) | (cpu_.z ? 4u : 0u) |
                       (cpu_.c ? 2u : 0u) | (cpu_.v ? 1u : 0u);
    return (kCondTable.mask[cond & kCondMask] >> f) & 1u;
}

StopReason Interpreter::run(uint64_t max_steps) {
    // A guest call can re-enter through an IMP trampoline: guest -> native
    // framework -> guest method. Each nesting level needs its own landing pad,
    // so save and restore the outer one around this run.
    jmp_buf outer;
    memcpy(&outer, &g_fault_jmp, sizeof outer);
    sig_atomic_t outer_armed = g_fault_armed;

    // A slice's end is no stop of the guest's. Whoever runs guest code in
    // slices -- the bridge a callback, a hosted thread its body
    // (kGuestSlice) -- runs code of its own on the thread between two: the
    // stall watch, the turn offered, a clock read as a double. FPSR's
    // cumulative flags, where VMRS reads the guest's, are the thread's, and
    // what that code raised was read as the guest's: the devprobe's sweep of
    // VMLA.F64 said IXC for max + (1 - 2^-53) * inf, an exact infinity, at
    // its 916th call in every mode, where a slice of the case's callback
    // ended between its VMSR and its VMRS. On the device nothing runs between
    // two of the guest's instructions, so the run that goes on from a step
    // limit begins with the flags the last one left; a call begun afresh
    // (call, readyForAnotherCall) takes none of them.
    if (slice_flags_kept_) {
        slice_flags_kept_ = 0;
        fpsrWrite(slice_flags_);
    }
    StopReason r = runInner(max_steps);
    if (r == StopReason::StepLimit && fpMode()) {
        slice_flags_ = static_cast<uint32_t>(fpsrRead()) & kFpscrFlags;
        slice_flags_kept_ = 1;
    }

    // Between slices, which is where the count has moved and where nothing is
    // half-done. The unset deadline is here too, because a guest thread the
    // pump drives never passes through call(): what makes a short call
    // harmless is that call() pushes the deadline back out of reach each time
    // it is entered, and a thread with no call() to do that is one whose whole
    // life is the thing being asked about.
    if (__builtin_expect(self_profile_next_ == ~0ull || steps_ >= self_profile_next_,
                         0)) {
        noteSelfProfile();
    }

    memcpy(&g_fault_jmp, &outer, sizeof outer);
    g_fault_armed = outer_armed;
    return r;
}

namespace {
// What one compiled call costs against a slice's instruction budget.
// Was 400 when a compiled entry was rare; with the whole image open to the
// threads the charge is what caps a decode thread's turn, and 250 entries a
// turn held the music at a fraction of real time. The pump is wall-clock
// bounded now, which is the protection the high charge used to approximate.
// Tunable while the right value is still being measured (in PV mode, where
// playback runs full length): IOS32_CHARGE overrides. 100 looked worse in
// rhythm-mode cycles, but those windows were cut short by the unplayed-game
// life gauge, so the comparison was noise.
static const uint64_t kCompiledStepCharge = [] {
    const char* v = getenv("IOS32_CHARGE");
    return v ? strtoull(v, nullptr, 10) : 400ull;
}();

// Whether guest threads may enter compiled code at all.
//
// At file scope, not inside the loop that reads them. A function-local static
// with a run-time initialiser is guarded, and the guard is an acquire load on
// every single instruction: a profile of the interpreter put 6% of a whole run
// in the three guard checks these three used to cost. Nothing about them can
// change after the first getenv, so there is nothing for a guard to protect.
//
// IOS32_THREAD_COMPILED=0 keeps guest threads fully interpreted, with the same
// guest image. The one-variable experiment: when a regression could be the
// generated code or could be threads newly entering it, this separates the two
// without a rebuild.
static const bool kThreadCompiled = [] {
    const char* v = getenv("IOS32_THREAD_COMPILED");
    return !v || strcmp(v, "0") != 0;
}();
// IOS32_THREAD_COMPILED also accepts "leaf": the old rule, where a thread only
// entered functions that cannot reach a parking import. The default admits
// every translated function, because the waits are all in the outer server
// loops -- which are these threads' root functions, always interpreted -- and a
// wait that is nevertheless reached from compiled code comes back as a spurious
// wakeup, which every POSIX caller must already tolerate.
static const bool kLeafOnly = [] {
    const char* v = getenv("IOS32_THREAD_COMPILED");
    return v && strcmp(v, "leaf") == 0;
}();
// Mid-function re-entry at loop heads, on by default: every verification cycle
// since the last_was_call_ hardening has run with it enabled and green, and it
// shortens boot by several seconds. IOS32_LOOP_ENTRY=0 turns it off.
static const bool kLoopEntry = [] {
    const char* v = getenv("IOS32_LOOP_ENTRY");
    return !v || strcmp(v, "0") != 0;
}();

// The four probe knobs below sit at file scope for the reason the three above
// do: as function-local statics each carried a guard variable, and the guard is
// an acquire load and a branch on every run() -- which is every bridge trap,
// tens of millions of them in a decode workload. Nothing about them can change
// after the first getenv.

// IOS32_ADXPROBE=1 dumps the frame bytes criAdxDecCore_Decode consumes, at its
// entry (the address IOS32_FNPROBE names; run with IOS32_NO_RECOMPILER covering
// the decoder so entries pass through here). The question it answers: is the
// decoder being handed torn input, or clean input it then mangles.
const bool adxprobe = getenv("IOS32_ADXPROBE") != nullptr;
// IOS32_FNPROBE=hexaddr picks which entry the probe above watches.
const uint32_t fnprobe_pc = [] {
    const char* v = getenv("IOS32_FNPROBE");
    return v ? static_cast<uint32_t>(strtoul(v, nullptr, 16)) : 0u;
}();
// IOS32_CNTFN=hexaddr[,...]: count interpreter arrivals at each entry and
// report the vector every few thousand hits. Rate ratios between stages
// (mixer exec vs render callback) are the point.
std::vector<std::pair<uint32_t, uint64_t>> cntfns = [] {
    std::vector<std::pair<uint32_t, uint64_t>> v;
    if (const char* s = getenv("IOS32_CNTFN")) {
        while (*s) {
            char* end = nullptr;
            unsigned long a = strtoul(s, &end, 16);
            if (end == s) break;
            v.push_back({static_cast<uint32_t>(a), 0});
            s = (*end == ',') ? end + 1 : end;
        }
    }
    return v;
}();
// IOS32_SKIPFN=hexaddr[,hexaddr...]: ablation. A listed function returns
// 0 immediately when the interpreter reaches its entry (cover it with
// IOS32_NO_RECOMPILER so entries interpret). For "is this stage the one
// manufacturing the garbage" questions, skipping beats reverse-engineering.
// The losing arm, kept for the reason every other one here is: the claim is
// that two instructions answered as one are the same two instructions, and
// the only way to check a claim like that is to be able to run both.
const bool kFuseCmpBranch = [] {
    const char* v = getenv("IOS32_NOFUSE");
    return !(v && strcmp(v, "0") != 0);
}();

// IOS32_REGPROBE=hexaddr[,hexaddr...]: say the registers on each arrival at a
// listed address -- r0-r12, sp and lr -- the first 400 times in all. The
// general form of the probes above: "what were the arguments" and "what had
// this computed by here" are most of what a stripped binary leaves to ask.
const std::vector<uint32_t> regprobes = [] {
    std::vector<uint32_t> v;
    if (const char* s = getenv("IOS32_REGPROBE")) {
        while (*s) {
            char* end = nullptr;
            unsigned long a = strtoul(s, &end, 16);
            if (end == s) break;
            v.push_back(static_cast<uint32_t>(a) & ~1u);
            s = (*end == ',') ? end + 1 : end;
        }
    }
    return v;
}();

const std::vector<uint32_t> skipfns = [] {
    std::vector<uint32_t> v;
    if (const char* s = getenv("IOS32_SKIPFN")) {
        while (*s) {
            char* end = nullptr;
            unsigned long a = strtoul(s, &end, 16);
            if (end == s) break;
            v.push_back(static_cast<uint32_t>(a));
            s = (*end == ',') ? end + 1 : end;
        }
    }
    return v;
}();

// IOS32_PC_PROFILE=path: one execution count per IR record, snapshotted to
// path.<n> every IOS32_PC_PROFILE_EVERY instructions (a quarter of a billion by
// default; see pcProfileEvery). The question it answers is the one
// --bench cannot ask: where a real run's instructions actually go. Counting
// per record rather than per function is what makes it affordable -- recordAt
// has already computed the index, so the probe is one increment -- and the
// opcode mix falls out of the same file offline, because every record carries
// its op. Snapshots are cumulative and numbered so two of them subtract: a
// window of steady-state play, read clear of the launch that preceded it.
// A name with no slash in it is resolved against $HOME/Documents, which on
// iOS is the app's own container and on a Mac is where a person can find it.
//
// An absolute path was the only form, and on a device that means someone has
// to know the container's UUID -- which changes every time the app is
// installed. It cost a whole instrumented run here: the profile was aimed at
// the container the log had named an hour earlier, the reinstall in between
// moved it, and the profiler wrote nothing at all while everything else about
// the run looked right. The simulator has the same trap and the tree already
// carries a note about it; this is the fix rather than the note.
const char* pcProfilePath() {
    static const std::string path = [] {
        const char* v = getenv("IOS32_PC_PROFILE");
        if (!v || !*v) return std::string();
        if (strchr(v, '/')) return std::string(v);
        const char* home = getenv("HOME");
        return home && *home ? std::string(home) + "/Documents/" + v
                             : std::string(v);
    }();
    return path.empty() ? nullptr : path.c_str();
}
const char* const pc_profile_path = pcProfilePath();
// One array for the process, not one per Interpreter: guest threads are
// separate Interpreters over the same Image, and the profile wanted is the
// app's. Increments across them race and lose counts, which costs a profile
// nothing -- shares are what is read off it.
uint64_t* pc_profile_counts = nullptr;
// The record count the array above was sized for.
//
// It is one array for the process because the guest threads of a session are
// separate Interpreters over one Image -- and a *session* boundary is not that.
// One image has millions of IR records more than another, so an
// array left over from the app before is one the next app writes past the end
// of: `fault at 0x14180a450, outside the guest`, in runLoop<true>, on the first
// launch after a session that had armed the counting. Sized again when the
// count changes, which is once per app.
//
// And it is the size of both arrays: the frame's below is made for the same
// records or not at all, so the one bound the loop tests holds whichever of
// the two it is counting into.
uint32_t pc_profile_for = 0;
// The frame profile's own array, of pc_profile_for records like the one
// above, made the first time a frame is profiled and freed with it.
//
// It was the same array. A frame's profile and a call's own are two
// questions that are asked at once -- a slow frame on the main context while
// a loader's call counts its windows on a thread of its own -- and in one
// array each cleared what the other had counted and reported what the other
// had left: the window of a call's period is at its start, whose counts then
// wait the rest of the period to be read, and a frame armed anywhere in that
// time wiped them.
uint64_t* frame_profile_counts = nullptr;
int64_t pc_profile_left = 0;
uint32_t pc_profile_seq = 0;
// How many instructions between snapshots. IOS32_PC_PROFILE_EVERY overrides it.
//
// A quarter of a billion is about a second and a half of the simulator and
// five and a half of a phone, which is the right size for "where does a run's
// time go" and the wrong size for "what ran in those two seconds". A guest
// that fails two or three seconds after the last thing this side logged is
// one where, at the default, the whole window is inside one snapshot and
// subtracting two of them says nothing about it. Anything below about a
// million makes the write itself the thing being measured -- the dump walks
// every record in the image -- so the floor is there rather than at one.
int64_t pcProfileEvery() {
    static const int64_t every = [] {
        const char* v = getenv("IOS32_PC_PROFILE_EVERY");
        const long long want = v ? atoll(v) : 0;
        return want >= 1000000 ? (int64_t)want : (int64_t)250 * 1000 * 1000;
    }();
    return every;
}

// The same counters, reported into the log instead of a file, and armed by the
// run itself rather than by an environment variable.
//
// IOS32_PC_PROFILE answers "where does a run's time go", and this was written
// believing it could not be asked on a phone, there being no way to set a
// variable there. That is not true and was never true: `devicectl device
// process launch` takes them, either with -e and a JSON dictionary or through
// the DEVICECTL_CHILD_ prefix, exactly as simctl does with SIMCTL_CHILD_.
// Every IOS32_* switch in this tree works on the device.
//
// What is still true is the reason underneath: an app the *user* launches, by
// tapping it, carries no variables, and most of what has been found was found
// by making the emulator say in its own log what it was doing -- the trap a
// fault's register held, the symbol a stall was taking. A diagnostic that
// needs someone at a terminal to start the app is one that is not there when
// the person who can reproduce the fault is holding the phone. This is the
// same thing one level down, for the instructions, and it still earns its
// place: it arms itself.
//
// A guest can need it. A launch can spend tens of seconds executing billions
// of guest instructions at well over a hundred million a second, with only a
// few per cent of that in the bridge. Then the boot is no longer overhead; it
// is the app's own code, and the only question left about it is which code.
//
// Armed by a single guest call running longer than a person would wait. A call
// that long is a stall by definition -- nothing an app does between frames
// takes two hundred million instructions -- and one that never happens costs
// the branch below and nothing else.
// IOS32_HOTARM=<instructions> lowers the trigger, which is the only way to see
// this fire anywhere but on a phone: nothing offline runs a single guest call
// for two hundred million instructions, and a diagnostic nobody has watched
// work is a diagnostic nobody should trust.
const uint64_t kSelfProfileArm = [] {
    const char* v = getenv("IOS32_HOTARM");
    const uint64_t want = v ? strtoull(v, nullptr, 0) : 0;
    return want ? want : 200ull * 1000 * 1000;
}();
const uint64_t kSelfProfileEvery = kSelfProfileArm * 2;
// How much of what a profile is about is counted: one instruction in this many.
//
// The count is taken in the loop of the debug facilities, an instruction at a
// time, and what that costs is a matter of what runs the rest. Beside the plain
// loop it is from half as much again to twice. Beside the JIT's blocks it is
// thirteen times: a game that unpacks its pictures between two presents ran a
// frame of 920 million instructions in 0.8 seconds and the next one, the same
// work with every instruction counted, in 11. A share of a sixteenth, which
// was small against the first tax, came to most of the time of a long call
// against the second. A two hundred and fifty-sixth is a twentieth of the
// time, and of four hundred million instructions still a million and a half.
//
// IOS32_HOTWINDOW=<n> makes it one in n; 1 is all of it.
const uint64_t kProfileOneIn = [] {
    const char* v = getenv("IOS32_HOTWINDOW");
    const uint64_t n = v ? strtoull(v, nullptr, 0) : 0;
    return n ? n : 256;
}();
// Of a long call that share is a window: the first of each report period,
// and the thread has the plain loop or the JIT for the rest. Armed once, the
// thread used to stay in the counting loop, which was written for a stall,
// where nothing is lost by measuring; and the calls that arm it turned out to
// be as often loads -- a level's audio decoded on a loader thread for two and
// a half minutes. Consecutive, because it is many turns of anything worth
// calling a loop, and the records it names for a steady one are those the
// whole period named (m32run --hotwindow holds it to that); and at the start
// of the period because the first opens at the arming, which is the moment
// somebody wanted to know.
const uint64_t kSelfProfileWindow = [] {
    const uint64_t window = kSelfProfileEvery / kProfileOneIn;
    return window ? window : 1;
}();
// Of a frame it is spread, because a frame is not one loop: its first million
// instructions are all counted, so that a frame that has no more is counted
// whole, and after them a piece of four thousand out of each stretch of
// kProfileOneIn pieces, each count of which stands for as many as the piece
// does. So a report's numbers are of the whole frame, exactly for a short one.
constexpr uint64_t kFrameProfileWhole = 1024 * 1024;
constexpr uint64_t kFrameProfilePiece = 4096;
// Where this thread's frame is in that: what is left of the piece being
// counted, what is then left out, and what one count stands for. Set as the
// frame's profile is armed.
struct FrameSample {
    uint64_t counted_left = 0;
    uint64_t skipped_left = 0;
    uint32_t stands_for = 1;
};
thread_local FrameSample g_frame_sample;
// What is left of this thread's window, in instructions. The thread's and not
// the interpreter's for the reason g_self_profile_mine is: a callback's interpreter
// is a stack local, and a thread inside a long call is a nest of them, all
// counted into the one array. It is the self-armed profile's alone: the frame
// profile, which wants the whole of a frame, and IOS32_PC_PROFILE neither
// read it nor write it, so a frame profiled in the middle of a period leaves
// the period's window where it was. kNoProfileWindow is a thread that has
// armed nothing.
constexpr int64_t kNoProfileWindow = INT64_MAX;
thread_local int64_t g_pc_profile_window_left = kNoProfileWindow;
// Instructions run in the instrumented loop on the self-armed profile's
// account, ever. For m32run --hotwindow, which holds it to the window.
std::atomic<uint64_t> g_self_profile_counted{0};
// And on any profile's account by the thread that asks, ever: what m32run
// --hotthreads reads to say which thread a profile was counting.
thread_local uint64_t g_pc_profile_counted_here = 0;
// A thread has armed a profile of its own call, this session, and has not
// ended since.
std::atomic<bool> self_profiling{false};
// Whose call the self-armed profile is about.
//
// It was nobody's, and that is why it kept naming the wrong thread. The array
// below is one for the process, so once any interpreter armed the count every
// interpreter wrote into it and the report mixed all of them -- and on a guest
// with a worker doing ten times the main context's work, the ten busiest
// records are the worker's whatever the reader was asking about. That cost
// three rounds of reading: the report named an OpenCV cascade, then a boost
// spinlock, and neither was on the path that set the frame rate.
//
// Armed by one interpreter, counted for that one, and the report says which by
// printing its stack pointer -- the main context's guest stack and a guest
// thread's are in different regions of the map, so one number tells them
// apart. Null while IOS32_PC_PROFILE is driving instead, which does want every
// thread.
// It is a *thread*, not an interpreter. Interpreter is a stack local: callGuest
// builds a fresh one for every host-to-guest call, so a pointer to the one that
// armed the count is dangling the moment that call returns -- and the next
// callback's interpreter lands at the same stack address and is counted as if
// it were the same. The frame profile was doing exactly that, and reported
// 17.9, 38, 87.8, 134 and 248 million instructions for frames the split beside
// it measured at 88.2 million each.
//
// The thread is what the question is about anyway. "Where does the main
// context's frame go" means every interpreter that runs on the main thread,
// nested calls included, and that is what a thread-local flag counts.
//
// And a claim is the thread's own to make and to drop, with nothing of the
// process's beside it that says "somebody has one". There was such a flag,
// g_pc_profile_selective, and every thread counted while it was clear and
// the array was there: clear was meant to be IOS32_PC_PROFILE's state, and it
// was also the state the frame profile's report left behind it -- the array
// stays for the next frame -- so from the first slow frame's report to the
// end of the session every interpreter on every thread ran the loop of the
// facilities, a call into the library an instruction, counting into an
// array nobody was to read, and no slice was the JIT's or the plain loop's:
// frames of 17 ms were 117 to 457. The same report cleared self_profiling
// under a thread that had armed itself, and the next long call armed beside
// it. What counts every thread now is pc_profile_path and nothing else,
// which is settled before main and never changes; see profileShareHere.
//
// The two claims are two because the two profiles can be out at once, on one
// thread or on two, armed and reported in either order; each has an array of
// its own (frame_profile_counts) and neither touches anything of the
// other's.
//
// And a claim can be dropped by a thread that is not its own, because the one
// thing a thread_local cannot do is be cleared from elsewhere. A call's own
// holds the number of the session it was made in: releaseProfileCounts runs
// on one thread and ends every thread's. A frame's holds the number of its
// arming, and is a claim only while that arming is the one out
// (g_frame_profile_out): a frame armed at a present on one thread and
// reported at the next on another is ended by that report, where a flag of
// the arming thread's would have left that thread counting every frame for
// the rest of the session with nobody able to tell it to stop.
uint32_t g_pc_profile_session = 1;
thread_local uint32_t g_self_profile_mine = 0;
thread_local uint32_t g_frame_profile_mine = 0;
// Which arming of the frame's profile is out, counted from one and never
// given twice, and 0 for none: one at a time, because its array is one.
std::atomic<uint32_t> g_frame_profile_out{0};
std::atomic<uint32_t> g_frame_profile_armings{0};
// Whether the frame's profile that is out is this thread's.
bool frameProfileIsMine() {
    const uint32_t out = g_frame_profile_out.load(std::memory_order_relaxed);
    return out != 0 && g_frame_profile_mine == out;
}
// The arming of a call's own profile is given back when the thread that has
// it ends, so that a loader's long call, over with its thread, is not the
// only call the session ever counts. Touched where a thread arms and nowhere
// else, which is what makes it that thread's to destroy.
struct SelfProfileClaim {
    bool held = false;
    ~SelfProfileClaim() {
        if (held && g_self_profile_mine == g_pc_profile_session) self_profiling = false;
    }
};
thread_local SelfProfileClaim g_self_profile_claim;

// How much of a slice on this thread is counted and into which array, asked
// once a slice and only where an array is there and is this image's.
enum class ProfileShare { None, Whole, Window, Frame };
ProfileShare profileShareHere(uint64_t** into) {
    // IOS32_PC_PROFILE: every thread, the whole of every slice.
    if (pc_profile_path) {
        *into = pc_profile_counts;
        return pc_profile_counts ? ProfileShare::Whole : ProfileShare::None;
    }
    // The frame's comes before the thread's own profile where one thread has
    // both, the stretches it leaves out included.
    if (frameProfileIsMine() && frame_profile_counts) {
        *into = frame_profile_counts;
        return ProfileShare::Frame;
    }
    if (g_self_profile_mine != g_pc_profile_session || !pc_profile_counts) return ProfileShare::None;
    *into = pc_profile_counts;
    return ProfileShare::Window;
}

// Where a record lives in the guest, found by walking the map backwards. Only
// at report time, and the map is the one thing that knows: a record is sixteen
// bytes and none of them is its address.
void reportHotRecords(const uint64_t* counts, const Record* code, uint32_t n_code,
                      const uint32_t* pcmap, uint32_t pcmap_base,
                      uint32_t pcmap_count) {
    struct Hot { uint64_t n; uint32_t idx; };
    Hot top[10] = {};
    uint64_t total = 0;
    for (uint32_t i = 0; i < n_code; ++i) {
        const uint64_t n = counts[i];
        if (!n) continue;
        total += n;
        if (n <= top[9].n) continue;
        int at = 9;
        while (at > 0 && top[at - 1].n < n) { top[at] = top[at - 1]; --at; }
        top[at] = {n, i};
    }
    if (!total) return;
    // index -> guest address, one pass for all ten. A slot is a halfword,
    // which is the smallest an instruction of either width can be -- see
    // image.h, where the map is defined as index = (addr - pcmap_base) / 2.
    // Without the two this printed slot numbers wearing an address's
    // formatting, and the ten they named on the device were each about half
    // as far into the binary as the instruction actually was.
    uint32_t where[10] = {};
    for (uint32_t slot = 0; slot < pcmap_count; ++slot) {
        const uint32_t idx = pcmap[slot];
        if (idx == kNoRecord) continue;
        for (int k = 0; k < 10; ++k)
            if (top[k].n && idx == top[k].idx && !where[k])
                where[k] = pcmap_base + slot * 2;
    }
    std::string line;
    for (int k = 0; k < 10 && top[k].n; ++k) {
        char one[96];
        snprintf(one, sizeof one, "%s%#x %s %.1f%%", k ? ", " : "", where[k],
                 irOpName(code[top[k].idx].op),
                 100.0 * top[k].n / total);
        line += one;
    }
    fprintf(stderr,
            "ios32: hot: %llu instructions in this call; the ten busiest "
            "records are %s\n",
            (unsigned long long)total, line.c_str());
}

// How many snapshots are left on disk. IOS32_PC_PROFILE_KEEP overrides it.
//
// A snapshot is one line per record the guest has reached, so on a Unity game
// it is three megabytes and grows towards the image's own size. Nothing ever
// removed one, and a long instrumented run is a hundred and forty of them: one
// left 643 MB in its container on the phone, which filled the device,
// failed the next install outright -- "Insufficient storage", 2.5 MB short --
// and is a fair suspect for the run that ended without a fault in the log.
//
// The oldest are dropped rather than the newest, and snapshot zero is kept
// whatever happens: two snapshots subtract to a window, and the two that are
// wanted are almost always "the beginning" and "just now". Thirty-two of them
// is about a hundred megabytes, which a diagnostic may have.
uint32_t pcProfileKeep() {
    static const uint32_t keep = [] {
        const char* v = getenv("IOS32_PC_PROFILE_KEEP");
        const long long want = v ? atoll(v) : 0;
        return want >= 2 ? (uint32_t)want : 32u;
    }();
    return keep;
}

// The snapshots a run before this one left behind.
//
// Numbering starts at zero every launch, so a short run over a long one leaves
// the long one's tail in place for ever -- and the tail is the large part. Swept
// once, when the counting arms, because that is the last moment at which every
// file under this prefix is certainly somebody else's.
//
// Stopped by a run of absences rather than by the first one: the cap above
// takes the middle out of a previous run's numbering, so `path.1` can be gone
// while `path.40` is still there.
void pcProfileClearStale() {
    static bool done = false;
    if (done || !pc_profile_path) return;
    done = true;
    char path[1024];
    unsigned missing = 0;
    for (uint32_t i = 0; missing < 16; ++i) {
        snprintf(path, sizeof path, "%s.%u", pc_profile_path, i);
        if (remove(path) != 0) ++missing;
        else missing = 0;
    }
}

void pcProfileDump(uint32_t n_code) {
    char path[1024];
    snprintf(path, sizeof path, "%s.%u", pc_profile_path, pc_profile_seq);
    FILE* f = fopen(path, "w");
    if (!f) return;
    uint64_t total = 0;
    for (uint32_t i = 0; i < n_code; ++i) total += pc_profile_counts[i];
    fprintf(f, "# ios32 pc_profile seq=%u total=%llu\n", pc_profile_seq,
            (unsigned long long)total);
    for (uint32_t i = 0; i < n_code; ++i)
        if (pc_profile_counts[i])
            fprintf(f, "%u %llu\n", i, (unsigned long long)pc_profile_counts[i]);
    fclose(f);
    fprintf(stderr, "ios32: pc_profile snapshot %u, %llu instructions cumulative\n",
            pc_profile_seq, (unsigned long long)total);
    ++pc_profile_seq;
    // And the one that falls off the end, which is the oldest that is not the
    // baseline. Unlinked one per dump rather than swept, so the cost is the
    // same on the thousandth snapshot as on the thirty-third, and a file that
    // is not there is not an error -- a run may have been started with a
    // smaller keep, or somebody may have taken the file away themselves.
    const uint32_t keep = pcProfileKeep();
    if (pc_profile_seq > keep) {
        snprintf(path, sizeof path, "%s.%u", pc_profile_path, pc_profile_seq - keep);
        remove(path);
    }
}

// IOS32_STRICTCODE=1 refuses a swept record outright, the way this used to.
// For bisecting a guest that has gone quietly wrong rather than loudly: it
// turns every hole in the walk back into a stop with an address on it.
static const bool kStrictCode = [] {
    const char* v = getenv("IOS32_STRICTCODE");
    return v && strcmp(v, "0") != 0;
}();

// A record the linear sweep produced, reached at run time.
//
// The flag says one thing -- recursive descent found no path to this address
// -- and nothing whatever about the decode, which came out of the same
// disassembler over the same bytes as every other record. Four guests in a row
// died here on an instruction the sweep had read exactly right; closing the
// last of those holes recovered fifteen thousand records that differed from
// the sweep in this flag and in nothing else.
//
// Arriving here is itself the evidence the walk was looking for. The walk
// calls an address code when it can find a path to it, and a path has just
// been taken -- an argument this project already leans on offline, where an
// encoding capstone cannot even name is recorded as code once a direct branch
// has proved the address is code. Running the record is what that evidence is
// worth.
//
// A genuine misdecode costs little, and the cost is already provided for.
// Nothing is ever compiled from a swept record, so this is a decoder running
// one wrong IR op over a flat image: a wild store lands in MemoryFault, a wild
// branch in NoCode or in another record, a word ARM leaves undefined in
// Undefined. Each of those is the loud stop the refusal was trying to be,
// raised when the decode really was wrong -- where the refusal raised it every
// time the walk merely had a blind spot.
//
// The hole still has to be findable, because closing them is what makes the
// arms compile rather than interpret, so each one is named once.
void verifyOnDemand(const Record* in, uint32_t pc, uint32_t lr) {
    // The IR array is one mmap shared by every interpreter in the process, and
    // this is the only thing that writes it -- so the clear has to be an atomic
    // read-modify-write rather than a plain one. Two threads arriving at the
    // same record write the same value, which is why nothing has ever gone
    // wrong here; that is a fact about this machine and not about the language,
    // and the fetch_and costs one instruction on a path taken once per record
    // for the life of the process.
    __atomic_fetch_and(&const_cast<Record*>(in)->cond,
                       static_cast<uint8_t>(~kCondUnverified), __ATOMIC_RELAXED);
    // Only the address control branched to earns a line. An arm recovered this
    // way runs straight through to its join, and naming all fifty instructions
    // of it buries the one that says where the walk stopped. Relaxed, and
    // deliberately: with several threads in here the "did we just run the
    // instruction before this one" test is answered against whichever thread
    // wrote last, so a few extra lines get named. That is a diagnostic
    // degrading, not a diagnostic lying.
    static std::atomic<uint32_t> ran_to{0};
    const bool entry = pc != ran_to.load(std::memory_order_relaxed);
    ran_to.store(pc + in->size, std::memory_order_relaxed);
    if (!entry) return;
    static std::atomic<uint64_t> holes{0};
    if (holes.fetch_add(1, std::memory_order_relaxed) < 256) {
        fprintf(stderr, "ios32: unverified code run at %08x (%s, lr %08x)\n",
                pc, irOpName(in->op), lr);
    }
}
}  // namespace

// See cpu.h. The array is the one the countdown writes and is cumulative, so
// this is the same snapshot the countdown would have written, taken early;
// pc_profile_for is what says the array belongs to the image still loaded.
void dumpProfileNow() {
    if (!pc_profile_counts || !pc_profile_path || !pc_profile_for) return;
    pcProfileDump(pc_profile_for);
}

// See cpu.h.
void releaseProfileCounts(uint32_t code_count) {
    // Whatever image it was sized for: this is the session's end, the threads
    // that could write into it have stopped, and an array left for the next
    // app is one sized for somebody else's records. Dumped only when it is
    // this image's, which is what the dump's indices mean.
    if (!pc_profile_counts && !frame_profile_counts) return;
    if (pc_profile_counts && pc_profile_path && pc_profile_for && pc_profile_for == code_count)
        pcProfileDump(pc_profile_for);
    free(pc_profile_counts);
    pc_profile_counts = nullptr;
    free(frame_profile_counts);
    frame_profile_counts = nullptr;
    pc_profile_for = 0;
    // And the arming with it, for the reason the size check in run() gives:
    // a stall in this app is not a reason to instrument the next one's launch.
    // Every thread's claim and not this thread's alone: a claim holds the
    // session's number, and this is the next session.
    self_profiling = false;
    g_frame_profile_out = 0;
    ++g_pc_profile_session;
}

// The same counts rolled up by function, which is what a flat record list
// cannot say.
//
// A guest's frame can be 88 million instructions with its ten busiest *records*
// seven per cent of it -- that is a profile with no hot spot, and reading
// it says only "lots of different code". Rolled up by the image's own function
// starts the same counts say which functions, which is the answer. It is what
// tools/pc_profile.py does offline, done here because a phone has no offline.
void Interpreter::reportHotFunctions(const uint64_t* counts) const {
    const uint32_t n_func = img_.functionCount();
    if (!counts || pc_profile_for != code_count_ || !n_func) return;
    const uint32_t* funcs = img_.functionStarts();
    if (!funcs) return;
    // Sorted once and kept. The first version built and sorted a hundred and
    // thirty-five thousand entries on every report and then binary-searched
    // them for each of fourteen million map slots -- seconds of the main
    // thread, every ten seconds, which stopped the guest reaching the screen
    // it was being measured on. A diagnostic that changes the thing it
    // measures is not one.
    static std::vector<uint32_t> starts;
    static const uint32_t* starts_for = nullptr;
    if (starts_for != funcs) {
        starts.assign(funcs, funcs + n_func);
        for (uint32_t& f : starts) f &= ~1u;
        std::sort(starts.begin(), starts.end());
        starts_for = funcs;
    }
    if (starts.empty()) return;
    // One pass, in address order, with a cursor through the function starts
    // rather than a search per slot: the map is dense and ascending and so are
    // the starts, so the two walk together.
    // Timed, and it says so. This walk is over every halfword of the image's
    // text -- fourteen million of them for a Unity game -- and the version
    // that searched the function starts for each one took seconds of the main
    // thread and stopped the guest reaching the screen it was measuring. A
    // number in the line is how that stays visible rather than being
    // rediscovered.
    const auto t0 = std::chrono::steady_clock::now();
    std::vector<uint64_t> by_fn(starts.size(), 0);
    uint64_t total = 0;
    size_t fn = 0;
    for (uint32_t slot = 0; slot < pcmap_count_; ++slot) {
        const uint32_t idx = pcmap_[slot];
        if (idx == kNoRecord || idx >= code_count_) continue;
        const uint64_t n = counts[idx];
        if (!n) continue;
        const uint32_t addr = pcmap_base_ + slot * 2;
        while (fn + 1 < starts.size() && starts[fn + 1] <= addr) ++fn;
        if (starts[fn] > addr) continue;  // before the first function
        by_fn[fn] += n;
        total += n;
    }
    if (!total) return;
    std::vector<std::pair<uint64_t, uint32_t>> top;
    size_t named = 0;
    for (size_t i = 0; i < by_fn.size(); ++i) {
        if (!by_fn[i]) continue;
        ++named;
        top.push_back({by_fn[i], starts[i]});
    }
    // Eight unless IOS32_HOTTOP says how many (at most sixty-four): a flat
    // frame -- a game whose busiest function is five per cent of it -- is
    // only read by how far down the list the share goes.
    static const size_t listed = [] {
        const char* v = getenv("IOS32_HOTTOP");
        const long n = v && *v ? strtol(v, nullptr, 10) : 8;
        return static_cast<size_t>(n < 1 ? 8 : n > 64 ? 64 : n);
    }();
    std::partial_sort(top.begin(),
                      top.begin() + (top.size() < listed ? top.size() : listed),
                      top.end(), std::greater<>());
    std::string line;
    for (size_t i = 0; i < top.size() && i < listed; ++i) {
        char one[64];
        snprintf(one, sizeof one, "%s%#x %.1f%%", i ? ", " : "", top[i].second,
                 100.0 * top[i].first / total);
        line += one;
    }
    const double ms = std::chrono::duration<double, std::milli>(
                          std::chrono::steady_clock::now() - t0).count();
    fprintf(stderr,
            "ios32: hot: %llu instructions over %zu functions (rolled up in "
            "%.1f ms); the busiest are %s\n",
            (unsigned long long)total, named, ms, line.c_str());
#if IOS32_JIT
    // And what the session's JIT has run so far, beside it: a profile counts
    // the slices the interpreter ran for it, which are no slice of the
    // JIT's, and the two together are what the session ran. What an
    // interpreter has counted and not yet handed in is not in it.
    if (jit_ != 0) {
        const std::string ran = Jit::ranSaid(Jit::statsOf(jit_));
        fprintf(stderr, "ios32: hot: the session's JIT so far:%s\n", ran.c_str() + (ran.empty() ? 0 : 1));
    }
#endif
}

// What a report of this thread's frame says of its numbers where not every
// instruction was counted.
std::string frameSampleSaid() {
    if (g_frame_sample.stands_for == 1) return {};
    char said[96];
    snprintf(said, sizeof said, ", counted by one in %llu after its first %llu instructions",
             (unsigned long long)kProfileOneIn, (unsigned long long)kFrameProfileWhole);
    return said;
}

void Interpreter::reportOwnHotRecords() const {
    if (!frame_profile_counts || pc_profile_for != code_count_) return;
    fprintf(stderr, "ios32: hot: the frame below is the one on sp %#x%s\n",
            cpu_.r[13], frameSampleSaid().c_str());
    reportHotFunctions(frame_profile_counts);
    reportHotRecords(frame_profile_counts, code_, code_count_, pcmap_, pcmap_base_,
                     pcmap_count_);
}

// See cpu.h. The same array and the same report the self-armed profile uses,
// pointed at one interpreter on purpose rather than by a stall.
void armFrameProfile(Interpreter* who) {
    if (!who || pc_profile_path) return;  // IOS32_PC_PROFILE is driving; leave it alone
    // One at a time: the array is one.
    uint32_t arming = ++g_frame_profile_armings;
    if (arming == 0) arming = ++g_frame_profile_armings;
    uint32_t none = 0;
    if (!g_frame_profile_out.compare_exchange_strong(none, arming)) return;
    // Of the records the other array is of, where there is one: the loop has
    // one bound for both.
    if (!frame_profile_counts && (!pc_profile_counts || pc_profile_for == who->codeCount())) {
        frame_profile_counts = static_cast<uint64_t*>(
            calloc(who->codeCount(), sizeof(uint64_t)));
        if (frame_profile_counts) pc_profile_for = who->codeCount();
    }
    if (!frame_profile_counts || pc_profile_for != who->codeCount()) {
        g_frame_profile_out = 0;
        return;
    }
    memset(frame_profile_counts, 0, pc_profile_for * sizeof(uint64_t));
    // This thread's, so that the nested interpreters the rest of the frame is
    // made of are counted too. `who` is only the one that happens to be
    // running at the present; the frame is every call on this thread between
    // this present and the next, by the rule of kFrameProfileWhole. And
    // nothing of a call's own profile is touched -- not its arming, not its
    // claim, not its window, not its array -- on this thread or on another.
    g_frame_sample = {kFrameProfileWhole, 0, 1};
    g_frame_profile_mine = arming;
}

void reportFrameProfile(Interpreter* who) {
    if (g_frame_profile_out.load(std::memory_order_relaxed) == 0) return;
    // The frame's own thread says what it counted. Another thread has
    // nothing of that frame to say -- the count is of the thread that armed
    // it, and so is the map that reads it -- and ends it all the same.
    if (who && frameProfileIsMine()) who->reportOwnHotRecords();
    // The claim is dropped and nothing else is. The array stays for the next
    // frame, and with no claim on it no thread counts into it: this is where
    // every thread of the process was left counting.
    g_frame_profile_mine = 0;
    g_frame_profile_out = 0;
}

// See kSelfProfileArm. Here rather than in run() only because the counters it
// reads are declared between the two.
void Interpreter::noteSelfProfile() {
    if (self_profile_next_ == ~0ull) {
        self_profile_next_ =
            steps_ + (self_profiling ? kSelfProfileEvery : kSelfProfileArm);
        return;
    }
    // IOS32_PC_PROFILE is driving, and the array is its: cumulative, every
    // thread's, and not this report's to clear.
    if (pc_profile_path) {
        self_profile_next_ = steps_ + kSelfProfileEvery;
        return;
    }
    const uint32_t session = g_pc_profile_session;
    if (g_self_profile_mine != session && !self_profiling.exchange(true)) {
        g_self_profile_mine = session;
        g_self_profile_claim.held = true;
        g_pc_profile_window_left = static_cast<int64_t>(kSelfProfileWindow);
        self_profile_next_ = steps_ + kSelfProfileEvery;
        fprintf(stderr,
                "ios32: hot: one guest call has run %llu instructions without "
                "returning; counting where they go (sp %#x)\n",
                (unsigned long long)kSelfProfileArm, cpu_.sp());
        return;
    }
    // Somebody else's count. The array is the arming thread's alone, so a
    // second thread whose own call has run this long has nothing in it to
    // report -- and what it did before was print the first thread's records
    // under its own stack pointer and then clear them. With the whole period
    // counted that cost the owner a little of its next report; with a window
    // it could cost it all of one.
    if (g_self_profile_mine != session) {
        self_profile_next_ = steps_ + kSelfProfileEvery;
        return;
    }
    // A frame's profile is out on this very thread, and it is what the
    // period was counted into (see profileShareHere): a frame that has run
    // this long is the stall, and this is its report. The
    // frame's own, if it ever ends, is of what is counted from here.
    if (frameProfileIsMine() && frame_profile_counts && pc_profile_for == code_count_) {
        fprintf(stderr, "ios32: hot: the call below is the one on sp %#x%s\n", cpu_.sp(),
                frameSampleSaid().c_str());
        reportHotRecords(frame_profile_counts, code_, code_count_, pcmap_, pcmap_base_,
                         pcmap_count_);
        memset(frame_profile_counts, 0, code_count_ * sizeof(uint64_t));
        self_profile_next_ = steps_ + kSelfProfileEvery;
        return;
    }
    // Only an array made for this image's code. It is the process's, sized
    // when it was armed for whichever image that was, and read or cleared at
    // this one's length it ran off its end: a guest's long Swift call
    // reported from a context whose code was larger, and the report itself
    // took the launcher down in reportHotRecords.
    if (pc_profile_counts && pc_profile_for == code_count_) {
        // And how much of the period the counts are of, so that a share below
        // is read as a share of that: see kSelfProfileWindow.
        const int64_t left = g_pc_profile_window_left;
        if (left == kNoProfileWindow) {
            fprintf(stderr, "ios32: hot: the call below is the one on sp %#x\n",
                    cpu_.sp());
        } else {
            const uint64_t spent =
                kSelfProfileWindow - static_cast<uint64_t>(left > 0 ? left : 0);
            fprintf(stderr,
                    "ios32: hot: the call below is the one on sp %#x, counted "
                    "over the first %llu of its last %llu instructions\n",
                    cpu_.sp(), (unsigned long long)spent,
                    (unsigned long long)kSelfProfileEvery);
        }
        reportHotRecords(pc_profile_counts, code_, code_count_, pcmap_, pcmap_base_,
                         pcmap_count_);
        memset(pc_profile_counts, 0, code_count_ * sizeof(uint64_t));
    }
    // The next period's window opens here.
    if (g_pc_profile_window_left != kNoProfileWindow)
        g_pc_profile_window_left = static_cast<int64_t>(kSelfProfileWindow);
    self_profile_next_ = steps_ + kSelfProfileEvery;
}

uint64_t selfProfileCounted() {
    return g_self_profile_counted.load(std::memory_order_relaxed);
}
uint64_t profileCountedHere() { return g_pc_profile_counted_here; }
uint64_t selfProfilePeriod() { return kSelfProfileEvery; }
uint64_t selfProfileWindow() { return kSelfProfileWindow; }

#include "interpreter/run.cpp"

#include "interpreter/host_record.cpp"

}  // namespace ios32

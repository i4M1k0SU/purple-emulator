// FPSCR's mode on the host's FPCR: the C++'s half. The Rust's is
// rust/crates/ios32-interpreter/src/fp_mode.rs, which says what is put where
// and why; this is where guest code begins and ends on a thread.
//
// An armv7 iPhone starts every thread with FPSCR 0x03000000 -- flush to zero,
// the default NaN, to nearest -- and the host's FPCR has FPSCR's rounding
// mode, FZ, DN and AHP (bits 22 to 26) at the same places. While guest code
// runs the host's FPCR carries those five bits of the guest's; wherever
// control leaves the guest for code of the host's it is the host's own again,
// which is a framework's, a queue's worker's, the audio thread's -- whatever
// the thread had when the guest was entered.
//
// FpGuestScope is that stretch: made where a run begins (Interpreter::
// runInner, a stand-in or compiled body called from Interpreter::call, a
// harness's step), host() where the host's code runs inside it (an SVC the
// C++ answers, a fault's landing pad), and the host's FPCR back when it ends
// -- by the destructor, so also when a C++ exception goes through. A write
// is made only where the value is not already there: `mrs fpcr` is a cycle
// and a write that changes it some thirty, serialising.
//
// The guest's mode is not put in where the stretch begins but where it first
// needs it. A run from the host's call or a stop's return to the next stop
// is often a few integer instructions, and two writes of FPCR were some
// seventy cycles of each. The scope marks the guest's FPSCR as pending
// (kFpscrPending, a bit of the stored field that is none of the register's)
// and the first of the guest's instructions that answers under FPCR puts
// the mode in and clears the mark: a record of VFP's or NEON's in the Rust
// loop, a block of the JIT's that holds one -- which asks the mark in the
// question it asks of FPSCR already, and is entered again when the loop has
// put the mode in -- an import of libm's or libgcc's floats answered inside
// the run, a stand-in, a compiled body (fpLive here, fp_mode::live in the
// Rust). host() puts the host's back if the mode went in and marks FPSCR
// pending again; a run that was integers alone writes FPCR at neither end,
// and the host's code never sees the guest's mode where it did not before.
// Outside a scope the mark is clear, and FPCR is whatever the thread has.
//
// IOS32_FP_MODE=0 (read once a process) is the interpreter as it was: no
// write of FPCR or FPSR, and every thread starting at FPSCR 0.
#pragma once

#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>

#include "ios32/cpu.h"

namespace ios32 {

// FPSCR's bits FPCR has at the same places: RMode, FZ, DN, AHP.
constexpr uint32_t kFpscrMirrored = 0x07C00000u;
// FPSCR as every thread of an armv7 iPhone starts: FZ, DN, to nearest.
constexpr uint32_t kFpscrStandard = 0x03000000u;
// The cumulative flags FPSR has where FPSCR has them: IOC DZC OFC UFC IXC IDC,
// and QC (bit 27), which a saturating NEON instruction of the host's sets
// there. The Rust's fp_mode::FLAGS.
constexpr uint32_t kFpscrFlags = 0x0800009Fu;
// In CpuState::fpscr, whose bits 28 to 31 are none of the register's (the
// four flags are kept apart): a run of guest code is under way and its mode
// is still to be put in the host's FPCR. fp_mode::PENDING in the Rust.
constexpr uint32_t kFpscrPending = 0x10000000u;

// A mistake asked for by m32run --fp-mutate, so that a check can be seen to
// catch it; IOS32_FP_MUTATE_* of core/include/ios32/rust/interpreter.h. None
// in the app.
enum class FpMutation : uint8_t {
    None = IOS32_FP_MUTATE_NONE,
    Exit = IOS32_FP_MUTATE_EXIT,          // a run ends with the guest's mode left in FPCR
    Pad = IOS32_FP_MUTATE_PAD,            // a fault's landing pad leaves FPCR as it found it
    Bracket = IOS32_FP_MUTATE_BRACKET,    // NEON's float arithmetic under the guest's mode
    Question = IOS32_FP_MUTATE_QUESTION,  // a block with NEON float arithmetic asks LEN and STRIDE alone
    Start = IOS32_FP_MUTATE_START,        // a thread starts at FPSCR 0
    Svc = IOS32_FP_MUTATE_SVC,            // an SVC the C++ answers runs under the guest's mode
    Vmsr = IOS32_FP_MUTATE_VMSR,          // VMSR leaves FPCR as it was
    Inherit = IOS32_FP_MUTATE_INHERIT,    // a callback inside a trap starts at 0x03000000, not its caller's
    Live = IOS32_FP_MUTATE_LIVE,          // a run's first float instruction leaves FPCR the host's
    Enter = IOS32_FP_MUTATE_ENTER,        // a block with float arithmetic does not ask whether the mode is in
};

namespace detail {
extern bool g_fp_mode;
extern FpMutation g_fp_mutation;
}  // namespace detail

// Whether the guest's mode is the host's FPCR's while guest code runs.
inline bool fpMode() { return detail::g_fp_mode; }
// For a harness holding a record made before there was a mode (m32run
// --interpreter-diff gen, corpus, lockstep): before any guest code runs.
void setFpMode(bool on);
inline FpMutation fpMutation() { return detail::g_fp_mutation; }
void setFpMutation(FpMutation kind);
// A mistake by m32run's name for it, or None.
inline FpMutation fpMutationNamed(const char* name) {
    static const struct {
        const char* name;
        FpMutation kind;
    } kNames[] = {{"exit", FpMutation::Exit},
                  {"pad", FpMutation::Pad},
                  {"bracket", FpMutation::Bracket},
                  {"question", FpMutation::Question},
                  {"start", FpMutation::Start},
                  {"svc", FpMutation::Svc},
                  {"vmsr", FpMutation::Vmsr},
                  {"inherit", FpMutation::Inherit},
                  {"live", FpMutation::Live},
                  {"enter", FpMutation::Enter}};
    for (const auto& n : kNames)
        if (!strcmp(name, n.name)) return n.kind;
    return FpMutation::None;
}

// What a thread's FPSCR is when it starts: the main thread's, a pthread's
// whatever its maker's was, a callback's on a thread of the host's.
inline uint32_t fpscrAtStart() {
    return fpMode() && fpMutation() != FpMutation::Start ? kFpscrStandard : 0u;
}

inline uint64_t fpcrRead() {
    uint64_t v;
    __asm__ volatile("mrs %0, fpcr" : "=r"(v));
    return v;
}
inline void fpcrWrite(uint64_t v) { __asm__ volatile("msr fpcr, %0" : : "r"(v) : "memory"); }
inline uint64_t fpsrRead() {
    uint64_t v;
    __asm__ volatile("mrs %0, fpsr" : "=r"(v));
    return v;
}
inline void fpsrWrite(uint64_t v) { __asm__ volatile("msr fpsr, %0" : : "r"(v) : "memory"); }

// The host's FPCR with the guest's five bits in it.
inline uint64_t fpcrMirroring(uint64_t host, uint32_t fpscr) {
    return (host & ~uint64_t(kFpscrMirrored)) | (fpscr & kFpscrMirrored);
}

// The guest's mode into the host's FPCR, where a run that has not put it in
// yet is about to answer under it in the C++: an import of libgcc's floats
// (Interpreter::fastImport), a compiled body. One test of a bit where it is
// in already, and outside a run. FPCR is the host's own until here, so what
// is read is what the mode is mirrored into.
inline void fpLive(CpuState& c) {
    if (!(c.fpscr & kFpscrPending)) return;
    const uint64_t host = fpcrRead(), want = fpcrMirroring(host, c.fpscr);
    if (want != host && fpMutation() != FpMutation::Live) fpcrWrite(want);
    c.fpscr &= ~kFpscrPending;
}

// FPSCR as the guest reads it -- VMRS, fegetenv, fetestexcept: the stored
// fields with the flags this thread has raised.
inline uint32_t guestFpscr(const CpuState& c) {
    return fpMode() ? c.fpscrValue() | (static_cast<uint32_t>(fpsrRead()) & kFpscrFlags) : c.fpscrValue();
}
// And written: the flags are the thread's FPSR's from here. The mode goes
// into FPCR where the guest's code next begins. FPSR is written whole, its QC
// cleared, which nothing reads: reading it first waits for every float
// instruction in flight and costs half again what the write does.
inline void setGuestFpscr(CpuState& c, uint32_t v) {
    c.setFpscr(v);
    if (fpMode()) fpsrWrite(v & kFpscrFlags);
}
// A thread of the guest's begins with no flag raised.
inline void clearGuestFlags() {
    if (fpMode()) fpsrWrite(0);
}

// FZ in FPSCR, and UFC, the flag VFP raises where FZ makes nought of a
// result.
constexpr uint32_t kFpscrFlushToZero = 0x01000000u;
constexpr uint32_t kFpscrUnderflow = 0x00000008u;

// Whether the guest that called has FZ: the thread's FPSCR as it stood at
// the call, which is what the device's framework computed under.
inline bool guestFlushesToZero(const CpuState& c) { return (c.fpscr & kFpscrFlushToZero) != 0; }

inline bool isDenormal(float v) {
    uint32_t b;
    std::memcpy(&b, &v, sizeof b);
    return (b & 0x7F800000u) == 0 && (b & 0x007FFFFFu) != 0;
}
inline bool isDenormal(double v) {
    uint64_t b;
    std::memcpy(&b, &v, sizeof b);
    return (b & 0x7FF0000000000000ull) == 0 && (b & 0x000FFFFFFFFFFFFFull) != 0;
}

// The zero of a denormal's sign, with UFC raised in the thread's FPSR, where
// VMRS reads the guest's flags from: what VFP leaves of a result FZ flushed.
// Nothing is raised with FPSCR's mode off (IOS32_FP_MODE=0), as nothing else
// is.
template <class T>
inline T flushedAnswer(T v) {
    static_assert(sizeof(T) == 4 || sizeof(T) == 8, "a float or a double");
    if (fpMode()) fpsrWrite(fpsrRead() | kFpscrUnderflow);
    return std::signbit(v) ? -T(0) : T(0);
}

// A float, a double or a CGFloat a framework answers the guest with, as the
// device's framework left it. The frameworks' armv7 code ran under the
// caller's FPSCR, and under FZ VFP made the zero of its sign of a result that
// was denormal: on an iPhone 5 under the FPSCR a thread starts with,
// -[NSString floatValue] of "1.5e-45" was 0x00000000, and -doubleValue and
// CFStringGetDoubleValue of "1e-310" were 0 (libc.numbers.NSString:*). Here
// the frameworks run under the host's FPCR, which flushes nothing, and the
// denormal came back as it was made. So the bridge flushes the answer where
// it hands it to a caller with FZ: a generated bridge's float, double,
// CGFloat and the floats of a struct it answers (gen::Frame::answer), and an
// Objective-C send's (msgSendBody, the NSInvocation path). UFC is raised as
// VFP's flush raises it; where the host's arithmetic made the denormal
// inexactly it raised UFC already, and the flag is the same flag.
//
// What it cannot tell is a denormal the framework only handed back -- a
// stored CGFloat, an NSNumber's double -- which VFP never touched on the
// device and which was kept there; those are flushed here too. libm, whose
// answers were measured function by function and keep their denormals where
// the device's did, is not answered through this; nor is CoreGraphics'
// geometry, which was NEON's (CgBridge::neonResult).
template <class T>
inline T frameworkAnswer(const CpuState& c, T v) {
    if (!isDenormal(v) || !guestFlushesToZero(c)) return v;
    return flushedAnswer(v);
}

// FPCR with the guest's mode in it for as long as one answer of the bridge's
// takes: a `...vfp` helper the bridge answers by name, which on the device
// was a VFP instruction under the caller's FPSCR (the loop's own answer has
// the mode in FPCR already: fpLive). The host's FPCR is back when it ends.
// The flags the answer raises are the thread's FPSR's, which is where VMRS
// reads them.
class FpGuestModeFor {
public:
    explicit FpGuestModeFor(const CpuState& c) {
        if (!fpMode()) return;
        host_ = fpcrRead();
        const uint64_t want = fpcrMirroring(host_, c.fpscr);
        if (want != host_) {
            fpcrWrite(want);
            wrote_ = true;
        }
    }
    ~FpGuestModeFor() {
        if (wrote_) fpcrWrite(host_);
    }
    FpGuestModeFor(const FpGuestModeFor&) = delete;
    FpGuestModeFor& operator=(const FpGuestModeFor&) = delete;

private:
    uint64_t host_ = 0;
    bool wrote_ = false;
};

// The compiler's `...vfp` helpers, each the one host instruction the
// device's helper is: compiler-rt's are a VMOV in, one VFP instruction and a
// VMOV out, and the host's instruction answers under FPCR as that one did
// under FPSCR -- FZ, DN and the rounding mode, and the flags it raises
// (IDC for an input flushed, IOC for a NaN or a value past an integer's
// range, IXC where the result is not exact). An `asm volatile` each, and not
// the language's `x + y`: where one expression chose among the four sums,
// the compiler made all four and kept one, and the flags were the four's --
// a sum of 1 and 0 raised DZC, from the 1/0 it was never asked for.
namespace vfp_op {
inline float add(float x, float y) {
    float r;
    __asm__ volatile("fadd %s0, %s1, %s2" : "=w"(r) : "w"(x), "w"(y));
    return r;
}
inline float sub(float x, float y) {
    float r;
    __asm__ volatile("fsub %s0, %s1, %s2" : "=w"(r) : "w"(x), "w"(y));
    return r;
}
inline float mul(float x, float y) {
    float r;
    __asm__ volatile("fmul %s0, %s1, %s2" : "=w"(r) : "w"(x), "w"(y));
    return r;
}
inline float div(float x, float y) {
    float r;
    __asm__ volatile("fdiv %s0, %s1, %s2" : "=w"(r) : "w"(x), "w"(y));
    return r;
}
inline double add(double x, double y) {
    double r;
    __asm__ volatile("fadd %d0, %d1, %d2" : "=w"(r) : "w"(x), "w"(y));
    return r;
}
inline double sub(double x, double y) {
    double r;
    __asm__ volatile("fsub %d0, %d1, %d2" : "=w"(r) : "w"(x), "w"(y));
    return r;
}
inline double mul(double x, double y) {
    double r;
    __asm__ volatile("fmul %d0, %d1, %d2" : "=w"(r) : "w"(x), "w"(y));
    return r;
}
inline double div(double x, double y) {
    double r;
    __asm__ volatile("fdiv %d0, %d1, %d2" : "=w"(r) : "w"(x), "w"(y));
    return r;
}
// VNEG is a sign flip: no flag, no flush and a NaN's payload kept.
inline float neg(float x) {
    float r;
    __asm__ volatile("fneg %s0, %s1" : "=w"(r) : "w"(x));
    return r;
}
inline double neg(double x) {
    double r;
    __asm__ volatile("fneg %d0, %d1" : "=w"(r) : "w"(x));
    return r;
}
inline double extend(float x) {
    double r;
    __asm__ volatile("fcvt %d0, %s1" : "=w"(r) : "w"(x));
    return r;
}
inline float trunc(double x) {
    float r;
    __asm__ volatile("fcvt %s0, %d1" : "=w"(r) : "w"(x));
    return r;
}
// VCVT to an integer, toward nought and saturating, a NaN nought.
inline int32_t fix(float x) {
    int32_t r;
    __asm__ volatile("fcvtzs %w0, %s1" : "=r"(r) : "w"(x));
    return r;
}
inline int32_t fix(double x) {
    int32_t r;
    __asm__ volatile("fcvtzs %w0, %d1" : "=r"(r) : "w"(x));
    return r;
}
inline uint32_t fixuns(float x) {
    uint32_t r;
    __asm__ volatile("fcvtzu %w0, %s1" : "=r"(r) : "w"(x));
    return r;
}
inline uint32_t fixuns(double x) {
    uint32_t r;
    __asm__ volatile("fcvtzu %w0, %d1" : "=r"(r) : "w"(x));
    return r;
}
inline float floatSingle(int32_t v) {
    float r;
    __asm__ volatile("scvtf %s0, %w1" : "=w"(r) : "r"(v));
    return r;
}
inline double floatDouble(int32_t v) {
    double r;
    __asm__ volatile("scvtf %d0, %w1" : "=w"(r) : "r"(v));
    return r;
}
inline float floatSingle(uint32_t v) {
    float r;
    __asm__ volatile("ucvtf %s0, %w1" : "=w"(r) : "r"(v));
    return r;
}
inline double floatDouble(uint32_t v) {
    double r;
    __asm__ volatile("ucvtf %d0, %w1" : "=w"(r) : "r"(v));
    return r;
}
}  // namespace vfp_op

// m32run --fpcr-boundary's question of the host's code: told FPCR as
// ObjCBridge::dispatch finds it at each trap, with the guest's state and the
// import, and as an SVC the C++ answers inside a run finds it
// (Interpreter::hostRecord), with kFpcrAtSupervisorCall for the import. Null
// in the app, where it is one load a trap.
using FpcrAtDispatch = void (*)(uint64_t fpcr, const Interpreter& in, uint32_t import_index);
constexpr uint32_t kFpcrAtSupervisorCall = UINT32_MAX;
namespace detail {
extern std::atomic<FpcrAtDispatch> g_fpcr_at_dispatch;
}  // namespace detail
inline void setFpcrAtDispatch(FpcrAtDispatch hook) {
    detail::g_fpcr_at_dispatch.store(hook, std::memory_order_release);
}
inline void fpcrAtDispatch(const Interpreter& in, uint32_t import_index) {
    if (const FpcrAtDispatch hook = detail::g_fpcr_at_dispatch.load(std::memory_order_relaxed))
        hook(fpcrRead(), in, import_index);
}

// One stretch of guest code on this thread, by one interpreter. A scope made
// inside another of the same interpreter's -- a run begun from a fault's
// landing pad, a stand-in run while a compiled body is under way -- is that
// one's: it shares its host value and leaves FPCR, and the mark, as the
// guest has them when it ends.
class FpGuestScope {
public:
    explicit FpGuestScope(Interpreter& in)
        : in_(in), outer_(in.fpScope()), on_(fpMode()) {
        if (on_) {
            host_ = outer_ ? outer_->host_ : fpcrRead();
            // FPCR is the host's here: the guest's mode goes in where the
            // guest first needs it.
            if (!outer_) in.cpu().fpscr |= kFpscrPending;
        }
        in.fpScope() = this;
    }
    ~FpGuestScope() {
        in_.fpScope() = outer_;
        if (outer_) return;
        if (fpMutation() != FpMutation::Exit) host();
        // Clear between runs, where the field is read as the register's.
        in_.cpu().fpscr &= ~kFpscrPending;
    }
    FpGuestScope(const FpGuestScope&) = delete;
    FpGuestScope& operator=(const FpGuestScope&) = delete;

    // The guest's mode now, as its FPSCR is, for what answers under it and
    // does not ask the mark itself: a compiled body, a harness's block.
    void live() {
        if (on_) fpLive(in_.cpu());
    }
    // The host's own, as the scope found it, and the guest's mode to be put
    // in again where the guest next needs it. FPCR is read whatever the mark
    // says: a fault may have landed between the write and the mark.
    void host() {
        if (!on_) return;
        if (fpcrRead() != host_) fpcrWrite(host_);
        in_.cpu().fpscr |= kFpscrPending;
    }
    uint64_t hostValue() const { return host_; }

private:
    Interpreter& in_;
    FpGuestScope* const outer_;
    const bool on_;
    uint64_t host_ = 0;
};

}  // namespace ios32

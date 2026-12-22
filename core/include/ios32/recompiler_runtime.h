// The contract between recompiled guest code and the runtime.
//
// tools/m32/recompiler.py turns each guest function into a C function taking a
// CpuState*, which clang then compiles and register-allocates. Guest memory is
// one contiguous window, so a load is `*(uint32_t*)(base + addr)` and the
// compiler can fold the base into the addressing mode.
//
// Anything the emitter cannot translate -- a SIMD form it does not know, an
// instruction the code map only swept -- becomes a call back into the
// interpreter for that one instruction. Recompiled and interpreted code share
// the same CpuState, so the two can interleave freely.
#pragma once

#include <limits.h>
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

// Mirrors ios32::CpuState. Kept as a C struct so generated code needs no C++.
typedef struct RecompilerCpu {
    // Sixteen guest registers and a scratch slot. The array is 32 long so an
    // operand field the opcode does not use -- kNoReg, 0xFF -- can be masked
    // to slot 31 rather than tested for; see CpuState::reg. Slot 16 is
    // TPIDRURW, the thread's word MRC_TPIDRURW and MCR_TPIDRURW read and
    // write, which compiled code leaves to the interpreter; slots 17-30 are
    // never touched.
    uint32_t r[32];
    uint8_t n, z, c, v;
    uint64_t d[32];
    uint8_t fn, fz, fc, fv;
    uint32_t excl_addr;
    uint32_t excl_val;
    uint8_t excl_valid;
    uint8_t excl_size;
    // Set when the guest must stop: an unbridged import, a fault, anything the
    // interpreter would have reported as a StopReason. Compiled code has no
    // return value to carry that, so it checks this at every dispatch and
    // unwinds by returning.
    uint8_t halted;
    // See CpuState: backward-branch fuel and the pc to resume at when it runs
    // out. Zero fuel disables the check's effect (the decrement wraps, which
    // takes years to matter and costs no branch to avoid).
    uint32_t fuel;
    uint32_t resume_pc;
    // Non-zero asks the function's prologue to jump to this label instead of
    // running from the top -- how the interpreter re-enters compiled code at
    // a loop head instead of only at a call. A function that does not know
    // the label puts the value back and returns, which the gate reads as
    // "keep interpreting".
    uint32_t entry_pc;
    // See CpuState::fpscr: FPSCR less its condition flags. Compiled code never
    // reads it -- an instruction that does is deferred to the interpreter --
    // but it is part of the state the two share, so it has to sit here too.
    uint32_t fpscr;
    // See CpuState::excl_val_hi: LDREXD's upper word.
    uint32_t excl_val_hi;
    // See CpuState::ge: APSR.GE, which only interpreted instructions touch.
    uint32_t ge;
} RecompilerCpu;

// The out-of-fuel path, out of line so the backedge check stays two
// instructions. Raises halted with resume_pc set; the gate that entered the
// outermost compiled body turns that into "continue interpreting here".
extern unsigned long long ios32_fuel_outs;
// The guest pc a return goes to, written by every compiled return path.
// Distinct from a bare c->r[15] store because the emitter rewrites reads of
// r15 into constants and must not touch this.
static inline void g_setpc(RecompilerCpu* c, uint32_t v) { c->r[15] = v & ~1u; }
static inline int g_fuel(RecompilerCpu* c, uint32_t target) {
    if (__builtin_expect(c->fuel == 0, 1)) return 0;
    if (__builtin_expect(--c->fuel != 0, 1)) return 0;
    ++ios32_fuel_outs;
    c->resume_pc = target;
    c->halted = 1;
    return 1;
}

// Base of the guest window. Set once before any recompiled code runs.
extern uint8_t* ios32_guest_base;

// Every guest function the emitter produced, indexed for indirect branches.
typedef void (*Ios32Fn)(RecompilerCpu*);

// How a generated table reaches the runtime. A single-app build registers
// itself from a constructor rather than being referenced by name, so a host
// linked without any generated code links unchanged and simply runs everything
// interpreted. A host carrying several apps cannot do that -- every table
// would claim the runtime at load time -- so each app's table is emitted with
// its symbols namespaced and registers from an entry point the launcher calls.
// `leafsafe[i]` is 1 when that function, and everything it calls, can never
// reach the bridge -- see Interpreter::setRecompilerInner for why a guest thread
// may only enter those.
void ios32_register_loop_entries(const uint32_t* pcs,
                                 void (*const* impls)(RecompilerCpu*),
                                 unsigned count);
void ios32_register_functions(const uint32_t* addrs, const Ios32Fn* impls,
                              const unsigned char* leafsafe, unsigned count);
// Empties both tables. A host that holds more than one app's translation
// registers only the app it is launching, so the tables belong to the session
// rather than to the process, and the next session starts from nothing. Guest
// addresses are per-image: leaving the previous app's entries in place would
// have the new one dispatch to whatever happened to live at the same address.
void recompilerReset(void);

// Runtime services the generated code calls.
//
// dispatch: an indirect branch. Looks the target up in the function table and
// calls it; falls back to the interpreter when the address is not a translated
// function entry.
void ios32_dispatch(RecompilerCpu* c, uint32_t target);
// A direct call to another translated function, with the escape hatch that
// makes IOS32_NO_RECOMPILER usable: normally this is the bare call, but a target
// inside the disabled range is routed through the dispatcher and interpreted.
extern uint32_t ios32_no_recompiler_lo, ios32_no_recompiler_hi;
static inline void g_call(RecompilerCpu* c, uint32_t addr, void (*fn)(RecompilerCpu*)) {
    if (__builtin_expect(addr >= ios32_no_recompiler_lo && addr < ios32_no_recompiler_hi, 0)) {
        ios32_dispatch(c, addr);
        return;
    }
    fn(c);
}

// True once the guest has been halted; generated code returns immediately.
static inline int g_halted(const RecompilerCpu* c) { return c->halted; }
// One instruction the emitter declined to translate. Returns the next pc, so
// the generated code can honour an interpreted branch.
uint32_t ios32_interpreter_one(RecompilerCpu* c, uint32_t pc);
// An imported function: the guest branched into the trap page.
void ios32_import(RecompilerCpu* c, uint32_t trap_addr);

// ---- memory -------------------------------------------------------------
// Unaligned by construction: armv7 permits unaligned access and the guest uses
// it, so these go through memcpy and let the compiler pick the instruction.

static inline uint32_t g_r32(uint32_t a) {
    uint32_t v;
    memcpy(&v, ios32_guest_base + a, 4);
    return v;
}
static inline uint16_t g_r16(uint32_t a) {
    uint16_t v;
    memcpy(&v, ios32_guest_base + a, 2);
    return v;
}
static inline uint8_t g_r8(uint32_t a) { return ios32_guest_base[a]; }
static inline uint64_t g_r64(uint32_t a) {
    uint64_t v;
    memcpy(&v, ios32_guest_base + a, 8);
    return v;
}
// The memory watch has to be honoured here as well as in the interpreter.
// Compiled code is now almost everything the guest runs, so a watch that only
// saw interpreted stores reported "nothing ever writes this address" about a
// field that was in fact written during initialisation -- which sent an
// investigation the wrong way for two runs.
//
// The cost is one compare against a global that is zero unless a watch is
// armed, so the common case is a load and a never-taken branch.
extern uint32_t ios32_mwatch_lo, ios32_mwatch_hi;
void ios32_mwatch_note(uint32_t addr, unsigned size, uint64_t value);

static inline void g_watch(uint32_t a, unsigned n, uint64_t v) {
    if (__builtin_expect(a < ios32_mwatch_hi && a + n > ios32_mwatch_lo, 0))
        ios32_mwatch_note(a, n, v);
}

static inline void g_w32(uint32_t a, uint32_t v) {
    g_watch(a, 4, v);
    memcpy(ios32_guest_base + a, &v, 4);
}
static inline void g_w16(uint32_t a, uint16_t v) {
    g_watch(a, 2, v);
    memcpy(ios32_guest_base + a, &v, 2);
}
static inline void g_w8(uint32_t a, uint8_t v) {
    g_watch(a, 1, v);
    ios32_guest_base[a] = v;
}
static inline void g_w64(uint32_t a, uint64_t v) {
    g_watch(a, 8, v);
    memcpy(ios32_guest_base + a, &v, 8);
}

// ---- flags --------------------------------------------------------------

static inline void g_nz(RecompilerCpu* c, uint32_t r) {
    c->n = (uint8_t)(r >> 31);
    c->z = (uint8_t)(r == 0);
}
// Addition with carry-in, setting all four flags. Subtraction is the same
// operation with the operand complemented and carry in set, which is how ARM
// itself defines it.
static inline uint32_t g_addc(RecompilerCpu* c, uint32_t a, uint32_t b, uint32_t ci,
                              int setf) {
    uint64_t wide = (uint64_t)a + b + ci;
    uint32_t r = (uint32_t)wide;
    if (setf) {
        g_nz(c, r);
        c->c = (uint8_t)((wide >> 32) & 1);
        c->v = (uint8_t)(((~(a ^ b) & (a ^ r)) >> 31) & 1);
    }
    return r;
}

static inline uint32_t g_ror(uint32_t v, uint32_t n) {
    n &= 31;
    return n ? ((v >> n) | (v << (32 - n))) : v;
}

// ---- floating point -----------------------------------------------------
// Single-precision registers alias the halves of the first sixteen doubles, so
// everything goes through the same uint64_t d[32] the interpreter uses. That
// sharing is the point: an instruction the emitter skips is interpreted in
// place and its result is visible to the compiled code around it.

static inline uint32_t g_sb(const RecompilerCpu* c, unsigned i) {
    return (uint32_t)(c->d[i >> 1] >> ((i & 1) * 32));
}
static inline void g_setsb(RecompilerCpu* c, unsigned i, uint32_t bits) {
    uint64_t* slot = &c->d[i >> 1];
    if (i & 1) *slot = (*slot & 0xFFFFFFFFull) | ((uint64_t)bits << 32);
    else *slot = (*slot & ~0xFFFFFFFFull) | bits;
}
static inline float g_sf(const RecompilerCpu* c, unsigned i) {
    uint32_t b = g_sb(c, i);
    float f;
    memcpy(&f, &b, 4);
    return f;
}
static inline void g_setsf(RecompilerCpu* c, unsigned i, float f) {
    uint32_t b;
    memcpy(&b, &f, 4);
    g_setsb(c, i, b);
}
static inline double g_df(const RecompilerCpu* c, unsigned i) {
    double v;
    memcpy(&v, &c->d[i], 8);
    return v;
}
static inline void g_setdf(RecompilerCpu* c, unsigned i, double v) {
    memcpy(&c->d[i], &v, 8);
}

// ARM's floating-point compare, whose unordered case sets N=0 Z=0 C=1 V=1 --
// that combination is what makes the "not equal or unordered" conditions come
// out right.
static inline void g_fcmp(RecompilerCpu* c, double a, double b) {
    if (a != a || b != b) { c->fn = 0; c->fz = 0; c->fc = 1; c->fv = 1; }
    else if (a == b) { c->fn = 0; c->fz = 1; c->fc = 1; c->fv = 0; }
    else if (a < b) { c->fn = 1; c->fz = 0; c->fc = 0; c->fv = 0; }
    else { c->fn = 0; c->fz = 0; c->fc = 1; c->fv = 0; }
}
static inline void g_vmrs(RecompilerCpu* c) {
    c->n = c->fn; c->z = c->fz; c->c = c->fc; c->v = c->fv;
}

// Float-to-integer conversion truncates toward zero and saturates, and NaN
// becomes zero -- none of which C's cast does on its own.
static inline uint32_t g_f2s(double v) {
    if (v != v) return 0;
    if (v >= 2147483647.0) return (uint32_t)INT32_MAX;
    if (v <= -2147483648.0) return (uint32_t)INT32_MIN;
    return (uint32_t)(int32_t)v;
}
static inline uint32_t g_f2u(double v) {
    if (v != v) return 0;
    if (v >= 4294967295.0) return UINT32_MAX;
    if (v <= 0.0) return 0;
    return (uint32_t)v;
}

// ---- NEON lanes ---------------------------------------------------------
// A vector operand is a run of bytes in the register file: eight for a D
// register, sixteen for a Q, which works because d[32] is contiguous and a Q
// register is always two consecutive D registers.

static inline uint8_t* g_vec(RecompilerCpu* c, unsigned reg) {
    return (uint8_t*)&c->d[reg & 31];
}
static inline uint64_t g_lane(const uint8_t* p, unsigned i, unsigned esize) {
    uint64_t v = 0;
    memcpy(&v, p + i * esize, esize);
    return v;
}
static inline void g_setlane(uint8_t* p, unsigned i, unsigned esize, uint64_t v) {
    memcpy(p + i * esize, &v, esize);
}
static inline int64_t g_sext(uint64_t v, unsigned esize) {
    unsigned bits = esize * 8;
    if (bits >= 64) return (int64_t)v;
    uint64_t m = 1ull << (bits - 1);
    return (int64_t)((v ^ m) - m);
}
// Clamp a wide intermediate down to one lane; see satSigned in the
// interpreter, which these mirror. 128-bit because `vqadd.s64` overflows
// anything narrower before it can be clamped.
static inline uint64_t g_sat_s(__int128 v, unsigned esize) {
    unsigned bits = esize * 8;
    __int128 hi = ((__int128)1 << (bits - 1)) - 1;
    __int128 lo = -((__int128)1 << (bits - 1));
    if (v > hi) v = hi;
    if (v < lo) v = lo;
    uint64_t r = (uint64_t)v;
    return bits >= 64 ? r : (r & ((1ull << bits) - 1));
}
static inline uint64_t g_sat_u(__int128 v, unsigned esize) {
    unsigned bits = esize * 8;
    __int128 hi = ((__int128)1 << bits) - 1;
    if (v < 0) return 0;
    if (v > hi) v = hi;
    return (uint64_t)v;
}
// vcvtr's rounding: by FPSCR's mode, before the conversion truncates nothing.
static inline double g_round_fpscr(const RecompilerCpu* c, double v) {
    switch ((c->fpscr >> 22) & 3) {
        case 0: return __builtin_nearbyint(v);
        case 1: return __builtin_ceil(v);
        case 2: return __builtin_floor(v);
        default: return __builtin_trunc(v);
    }
}
// A lane shifted left as far as a saturating shift needs; see shlForClamp in
// the interpreter, which this mirrors.
static inline __int128 g_shl_clamp(__int128 v, unsigned sh) {
    __int128 far = (__int128)1 << 100;
    if (v == 0) return 0;
    if (sh >= 64) return v < 0 ? -far : far;
    unsigned __int128 mag = v < 0 ? (unsigned __int128)(-v) : (unsigned __int128)v;
    if ((mag >> (100 - sh)) != 0) return v < 0 ? -far : far;
    return v < 0 ? -(__int128)(mag << sh) : (__int128)(mag << sh);
}

static inline float g_bits2f(uint64_t v) {
    uint32_t b = (uint32_t)v;
    float f;
    memcpy(&f, &b, 4);
    return f;
}
static inline uint64_t g_f2bits(float f) {
    uint32_t b;
    memcpy(&b, &f, 4);
    return b;
}

// ---- condition codes ----------------------------------------------------

static inline int g_cond(const RecompilerCpu* c, int cc) {
    switch (cc) {
        case 0: return c->z;
        case 1: return !c->z;
        case 2: return c->c;
        case 3: return !c->c;
        case 4: return c->n;
        case 5: return !c->n;
        case 6: return c->v;
        case 7: return !c->v;
        case 8: return c->c && !c->z;
        case 9: return !c->c || c->z;
        case 10: return c->n == c->v;
        case 11: return c->n != c->v;
        case 12: return !c->z && (c->n == c->v);
        case 13: return c->z || (c->n != c->v);
        default: return 1;
    }
}

#ifdef __cplusplus
}
#endif

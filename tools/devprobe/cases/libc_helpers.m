// The compiler's helpers in libcompiler_rt (O3): what armv7 code calls for
// an integer divide, a 64-bit conversion, and -- in code built for softfp,
// as Thumb-1 code of the era was -- every floating-point operation. Each is
// called by its name, its operands and result as raw bits (a float or a
// double travels in core registers in the softfp convention the helpers
// use, so the declarations below are of integers and the compiler computes
// nothing), and the divides and conversions also as the C expressions the
// compiler turns into the same calls, their operands volatile.
//
// The VFP helpers run on the VFP unit, under FPSCR: each is called under
// FPSCR as the process has it ("launch"), with FZ and DN clear ("FZ0DN0")
// and with both set ("FZ1DN1"), the cumulative flags cleared before the
// call and read after it. The fourteen comparisons are called in a build of
// traps alone, one step each: an emulator with no answer for one stops
// there, and the run goes on after it when launched again. A divide by zero
// is a trap case too, each a step run with its signals caught (DPTrapCall):
// a helper that raised one would end the process otherwise.
//
// Which of these iOS 9 has is not certain -- its libSystem has no
// ___negdf2vfp, and dyld refused a build that imported it strongly before
// main -- so every helper is a weak import, its address asked before it is
// called, and the C expressions are functions of their own, called only
// where the helper they turn into is there. A helper that is not there is an
// answer of its own, {"absent": true}, where its result would be.
// __udivmoddi4 is not imported at all but asked for by name (DPSym), since
// an emulator binds every import, weak or not, and has no answer for it.
//
// A line is libc.helper.<name>:<operands>, or libc.expr.<expression>:...
// for the C expression. The divides of a divisor that is not zero are abi,
// arithmetic every library answers alike; everything else is behaviour,
// what this library chose: the conversions of a NaN or of a value out of
// range, whether a VFP helper runs on the unit under the caller's FPSCR,
// and a divide by zero.

#import <Foundation/Foundation.h>
#include <stdint.h>
#include <string.h>

#import "devprobe.h"

// ------------------------------------------------------------------ the helpers, as integers

// A weak import: its address is NULL where the system has no such name.
#define DP_WEAK __attribute__((weak_import))
#define DP_HAS(fn_) ((const void *)(fn_) != NULL)

static NSString *const kAbsent = @"{\"absent\":true}";

extern int32_t __divsi3(int32_t, int32_t) DP_WEAK;
extern int32_t __modsi3(int32_t, int32_t) DP_WEAK;
extern uint32_t __udivsi3(uint32_t, uint32_t) DP_WEAK;
extern uint32_t __umodsi3(uint32_t, uint32_t) DP_WEAK;
extern int64_t __divdi3(int64_t, int64_t) DP_WEAK;
extern int64_t __moddi3(int64_t, int64_t) DP_WEAK;
extern uint64_t __udivdi3(uint64_t, uint64_t) DP_WEAK;
extern uint64_t __umoddi3(uint64_t, uint64_t) DP_WEAK;
extern int32_t __divmodsi4(int32_t, int32_t, int32_t *) DP_WEAK;
extern uint32_t __udivmodsi4(uint32_t, uint32_t, uint32_t *) DP_WEAK;
// __udivmoddi4 is asked for by name: an emulator that has no answer for it
// says it is absent rather than stopping (DPSym).
typedef uint64_t (*DPUDivModDi4)(uint64_t, uint64_t, uint64_t *);

// A double is two words, a float one: the bits, as softfp passes them.
extern int64_t __fixdfdi(uint64_t) DP_WEAK;
extern int64_t __fixsfdi(uint32_t) DP_WEAK;
extern uint64_t __fixunsdfdi(uint64_t) DP_WEAK;
extern uint64_t __fixunssfdi(uint32_t) DP_WEAK;
extern uint64_t __floatdidf(int64_t) DP_WEAK;
extern uint64_t __floatundidf(uint64_t) DP_WEAK;
extern uint32_t __floatdisf(int64_t) DP_WEAK;
extern uint32_t __floatundisf(uint64_t) DP_WEAK;

extern uint32_t __addsf3vfp(uint32_t, uint32_t) DP_WEAK;
extern uint32_t __subsf3vfp(uint32_t, uint32_t) DP_WEAK;
extern uint32_t __mulsf3vfp(uint32_t, uint32_t) DP_WEAK;
extern uint32_t __divsf3vfp(uint32_t, uint32_t) DP_WEAK;
extern uint64_t __adddf3vfp(uint64_t, uint64_t) DP_WEAK;
extern uint64_t __subdf3vfp(uint64_t, uint64_t) DP_WEAK;
extern uint64_t __muldf3vfp(uint64_t, uint64_t) DP_WEAK;
extern uint64_t __divdf3vfp(uint64_t, uint64_t) DP_WEAK;
extern uint32_t __negsf2vfp(uint32_t) DP_WEAK;
extern uint64_t __negdf2vfp(uint64_t) DP_WEAK;
extern uint64_t __extendsfdf2vfp(uint32_t) DP_WEAK;
extern uint32_t __truncdfsf2vfp(uint64_t) DP_WEAK;
extern int32_t __fixsfsivfp(uint32_t) DP_WEAK;
extern int32_t __fixdfsivfp(uint64_t) DP_WEAK;
extern uint32_t __fixunssfsivfp(uint32_t) DP_WEAK;
extern uint32_t __fixunsdfsivfp(uint64_t) DP_WEAK;
extern uint32_t __floatsisfvfp(int32_t) DP_WEAK;
extern uint64_t __floatsidfvfp(int32_t) DP_WEAK;
extern uint32_t __floatunssisfvfp(uint32_t) DP_WEAK;
extern uint64_t __floatunssidfvfp(uint32_t) DP_WEAK;

extern int __eqsf2vfp(uint32_t, uint32_t) DP_WEAK;
extern int __nesf2vfp(uint32_t, uint32_t) DP_WEAK;
extern int __ltsf2vfp(uint32_t, uint32_t) DP_WEAK;
extern int __lesf2vfp(uint32_t, uint32_t) DP_WEAK;
extern int __gtsf2vfp(uint32_t, uint32_t) DP_WEAK;
extern int __gesf2vfp(uint32_t, uint32_t) DP_WEAK;
extern int __unordsf2vfp(uint32_t, uint32_t) DP_WEAK;
extern int __eqdf2vfp(uint64_t, uint64_t) DP_WEAK;
extern int __nedf2vfp(uint64_t, uint64_t) DP_WEAK;
extern int __ltdf2vfp(uint64_t, uint64_t) DP_WEAK;
extern int __ledf2vfp(uint64_t, uint64_t) DP_WEAK;
extern int __gtdf2vfp(uint64_t, uint64_t) DP_WEAK;
extern int __gedf2vfp(uint64_t, uint64_t) DP_WEAK;
extern int __unorddf2vfp(uint64_t, uint64_t) DP_WEAK;

// ------------------------------------------------------------------ FPSCR

#define DP_FZ (1u << 24)
#define DP_DN (1u << 25)

static const struct {
    const char *name;
    int fixed;      // FZ and DN as below, or as the process has them
    uint32_t bits;  // FZ and DN
} kModes[] = {{"launch", 0, 0}, {"FZ0DN0", 1, 0}, {"FZ1DN1", 1, DP_FZ | DP_DN}};
enum { kModeCount = 3 };

// FPSCR for a mode, its cumulative flags and NZCV clear.
static uint32_t modeFPSCR(uint32_t saved, int mode) {
    uint32_t v = saved & ~DP_FPSCR_FLAGS;
    if (kModes[mode].fixed) v = (v & ~(DP_FZ | DP_DN)) | kModes[mode].bits;
    return v;
}

// ------------------------------------------------------------------ the C expressions

// Each expression the compiler turns into a helper call, as a function of
// its own: called only where that helper is there, and never folded into
// its caller, so no call of it runs ahead of the check.
#define DP_EXPR(name_, type_, in_, body_)                                                   \
    __attribute__((noinline)) static type_ name_(volatile in_ *a, volatile in_ *b) {        \
        (void)b;                                                                             \
        return body_;                                                                        \
    }

DP_EXPR(exprDivS32, int32_t, int32_t, *a / *b)          // ___divsi3
DP_EXPR(exprModS32, int32_t, int32_t, *a % *b)          // ___modsi3
DP_EXPR(exprDivU32, uint32_t, uint32_t, *a / *b)        // ___udivsi3
DP_EXPR(exprModU32, uint32_t, uint32_t, *a % *b)        // ___umodsi3
DP_EXPR(exprDivS64, int64_t, int64_t, *a / *b)          // ___divdi3
DP_EXPR(exprModS64, int64_t, int64_t, *a % *b)          // ___moddi3
DP_EXPR(exprDivU64, uint64_t, uint64_t, *a / *b)        // ___udivdi3
DP_EXPR(exprModU64, uint64_t, uint64_t, *a % *b)        // ___umoddi3
DP_EXPR(exprFixDfDi, int64_t, double, (int64_t)*a)      // ___fixdfdi
DP_EXPR(exprFixUnsDfDi, uint64_t, double, (uint64_t)*a) // ___fixunsdfdi
DP_EXPR(exprFixSfDi, int64_t, float, (int64_t)*a)       // ___fixsfdi
DP_EXPR(exprFixUnsSfDi, uint64_t, float, (uint64_t)*a)  // ___fixunssfdi

// Integers to floating point, the result as its bits.
__attribute__((noinline)) static uint64_t exprFloatDiDf(volatile int64_t *v) {   // ___floatdidf
    const double d = (double)*v;
    uint64_t b;
    memcpy(&b, &d, sizeof b);
    return b;
}
__attribute__((noinline)) static uint32_t exprFloatDiSf(volatile int64_t *v) {   // ___floatdisf
    const float f = (float)*v;
    uint32_t b;
    memcpy(&b, &f, sizeof b);
    return b;
}
__attribute__((noinline)) static uint64_t exprFloatUnDiDf(volatile uint64_t *v) { // ___floatundidf
    const double d = (double)*v;
    uint64_t b;
    memcpy(&b, &d, sizeof b);
    return b;
}
__attribute__((noinline)) static uint32_t exprFloatUnDiSf(volatile uint64_t *v) { // ___floatundisf
    const float f = (float)*v;
    uint32_t b;
    memcpy(&b, &f, sizeof b);
    return b;
}

// ------------------------------------------------------------------ integer divides

static NSString *hex32(uint32_t v) { return DPJHex32(v); }
static NSString *hex64(uint64_t v) { return DPJHex64(v); }

DP_CASE(libc_helpers_divide, abi) {
    static const int32_t s32[][2] = {{7, 2},   {-7, 2},     {7, -2},           {-7, -2},
                                     {INT32_MIN, -1}, {INT32_MIN, 1}, {0, 5}, {INT32_MAX, INT32_MIN}};
    for (size_t i = 0; i < sizeof s32 / sizeof s32[0]; i++) {
        const int32_t a = s32[i][0], b = s32[i][1];
        volatile int32_t va = a, vb = b;
        NSString *divmod = kAbsent;
        if (DP_HAS(__divmodsi4)) {
            int32_t rem = 0x5a5a5a5a;
            const int32_t q4 = __divmodsi4(a, b, &rem);
            divmod = DPJArray(@[ DPJInt(q4), DPJInt(rem) ]);
        }
        char name[96];
        snprintf(name, sizeof name, "libc.helper.divide.s32:%d,%d", a, b);
        DPReport(c, name, YES, nil,
                 DPJObject(@"__divsi3", DP_HAS(__divsi3) ? DPJInt(__divsi3(a, b)) : kAbsent,
                           @"__modsi3", DP_HAS(__modsi3) ? DPJInt(__modsi3(a, b)) : kAbsent,
                           @"__divmodsi4", divmod,
                           @"a/b", DP_HAS(__divsi3) ? DPJInt(exprDivS32(&va, &vb)) : kAbsent,
                           @"a%b", DP_HAS(__modsi3) ? DPJInt(exprModS32(&va, &vb)) : kAbsent, nil));
    }
    static const uint32_t u32[][2] = {{7, 2}, {0xffffffffu, 1}, {0xffffffffu, 0x10000}, {5, 0xffffffffu},
                                      {0x80000000u, 3}};
    for (size_t i = 0; i < sizeof u32 / sizeof u32[0]; i++) {
        const uint32_t a = u32[i][0], b = u32[i][1];
        volatile uint32_t va = a, vb = b;
        NSString *divmod = kAbsent;
        if (DP_HAS(__udivmodsi4)) {
            uint32_t rem = 0x5a5a5a5a;
            const uint32_t q4 = __udivmodsi4(a, b, &rem);
            divmod = DPJArray(@[ DPJUInt(q4), DPJUInt(rem) ]);
        }
        char name[96];
        snprintf(name, sizeof name, "libc.helper.divide.u32:0x%x,0x%x", a, b);
        DPReport(c, name, YES, nil,
                 DPJObject(@"__udivsi3", DP_HAS(__udivsi3) ? DPJUInt(__udivsi3(a, b)) : kAbsent,
                           @"__umodsi3", DP_HAS(__umodsi3) ? DPJUInt(__umodsi3(a, b)) : kAbsent,
                           @"__udivmodsi4", divmod,
                           @"a/b", DP_HAS(__udivsi3) ? DPJUInt(exprDivU32(&va, &vb)) : kAbsent,
                           @"a%b", DP_HAS(__umodsi3) ? DPJUInt(exprModU32(&va, &vb)) : kAbsent, nil));
    }
    static const int64_t s64[][2] = {{7, 2},
                                     {-7, 2},
                                     {7, -2},
                                     {INT64_MIN, -1},
                                     {INT64_MIN, 1},
                                     {0x123456789abcdefLL, -0x1000},
                                     {-0x123456789abcdefLL, 0x100000001LL}};
    for (size_t i = 0; i < sizeof s64 / sizeof s64[0]; i++) {
        const int64_t a = s64[i][0], b = s64[i][1];
        volatile int64_t va = a, vb = b;
        char name[96];
        snprintf(name, sizeof name, "libc.helper.divide.s64:%lld,%lld", a, b);
        DPReport(c, name, YES, nil,
                 DPJObject(@"__divdi3", DP_HAS(__divdi3) ? hex64((uint64_t)__divdi3(a, b)) : kAbsent,
                           @"__moddi3", DP_HAS(__moddi3) ? hex64((uint64_t)__moddi3(a, b)) : kAbsent,
                           @"a/b", DP_HAS(__divdi3) ? hex64((uint64_t)exprDivS64(&va, &vb)) : kAbsent,
                           @"a%b", DP_HAS(__moddi3) ? hex64((uint64_t)exprModS64(&va, &vb)) : kAbsent, nil));
    }
    static const uint64_t u64[][2] = {{UINT64_MAX, 3},
                                      {1ULL << 63, 7},
                                      {5, UINT64_MAX},
                                      {0x100000000ULL, 0xffffffffULL},
                                      {0xfedcba9876543210ULL, 0x123456789ULL}};
    DPUDivModDi4 udivmoddi4 = (DPUDivModDi4)DPSym("__udivmoddi4");
    for (size_t i = 0; i < sizeof u64 / sizeof u64[0]; i++) {
        const uint64_t a = u64[i][0], b = u64[i][1];
        volatile uint64_t va = a, vb = b;
        DPFence f;
        uint64_t *rem = DPFenceArm(&f);
        const uint64_t q4 = udivmoddi4 ? udivmoddi4(a, b, rem) : 0;
        char name[96];
        snprintf(name, sizeof name, "libc.helper.divide.u64:0x%llx,0x%llx", a, b);
        DPReport(c, name, YES, udivmoddi4 ? DPFenceHex(&f, 8) : nil,
                 DPJObject(@"__udivdi3", DP_HAS(__udivdi3) ? hex64(__udivdi3(a, b)) : kAbsent,
                           @"__umoddi3", DP_HAS(__umoddi3) ? hex64(__umoddi3(a, b)) : kAbsent,
                           @"__udivmoddi4", udivmoddi4 ? hex64(q4) : kAbsent,
                           @"a/b", DP_HAS(__udivdi3) ? hex64(exprDivU64(&va, &vb)) : kAbsent,
                           @"a%b", DP_HAS(__umoddi3) ? hex64(exprModU64(&va, &vb)) : kAbsent, nil));
    }
}

// ------------------------------------------------------------------ 64-bit conversions

DP_CASE(libc_helpers_convert, behaviour) {
    static const struct {
        const char *what;
        uint64_t bits;
    } doubles[] = {
        {"nan", 0x7ff8000000000000ULL},   {"-nan", 0xfff8000000000000ULL}, {"snan", 0x7ff0000000000001ULL},
        {"inf", 0x7ff0000000000000ULL},   {"-inf", 0xfff0000000000000ULL}, {"2^63", 0x43e0000000000000ULL},
        {"-2^63", 0xc3e0000000000000ULL}, {"2^64", 0x43f0000000000000ULL}, {"below2^63", 0x43dfffffffffffffULL},
        {"below2^64", 0x43efffffffffffffULL}, {"-0.5", 0xbfe0000000000000ULL}, {"-1", 0xbff0000000000000ULL},
        {"1.5", 0x3ff8000000000000ULL},   {"-1.5", 0xbff8000000000000ULL}, {"2^32+0.5", 0x41f0000000080000ULL},
        {"denorm", 0x0000000000000001ULL}, {"-0", 0x8000000000000000ULL},
    };
    for (size_t i = 0; i < sizeof doubles / sizeof doubles[0]; i++) {
        const uint64_t b = doubles[i].bits;
        volatile double vd;
        memcpy((void *)&vd, &b, sizeof b);
        char name[96];
        snprintf(name, sizeof name, "libc.helper.convert.double:%s", doubles[i].what);
        DPReport(c, name, YES, nil,
                 DPJObject(@"__fixdfdi", DP_HAS(__fixdfdi) ? hex64((uint64_t)__fixdfdi(b)) : kAbsent,
                           @"__fixunsdfdi", DP_HAS(__fixunsdfdi) ? hex64(__fixunsdfdi(b)) : kAbsent,
                           @"(int64_t)d", DP_HAS(__fixdfdi) ? hex64((uint64_t)exprFixDfDi(&vd, &vd)) : kAbsent,
                           @"(uint64_t)d", DP_HAS(__fixunsdfdi) ? hex64(exprFixUnsDfDi(&vd, &vd)) : kAbsent, nil));
    }
    static const struct {
        const char *what;
        uint32_t bits;
    } floats[] = {
        {"nan", 0x7fc00000},  {"-nan", 0xffc00000}, {"snan", 0x7f800001},  {"inf", 0x7f800000},
        {"-inf", 0xff800000}, {"2^63", 0x5f000000}, {"-2^63", 0xdf000000}, {"2^64", 0x5f800000},
        {"below2^63", 0x5effffff}, {"below2^64", 0x5f7fffff}, {"-0.5", 0xbf000000}, {"-1", 0xbf800000},
        {"1.5", 0x3fc00000}, {"denorm", 0x00000001},
    };
    for (size_t i = 0; i < sizeof floats / sizeof floats[0]; i++) {
        const uint32_t b = floats[i].bits;
        volatile float vf;
        memcpy((void *)&vf, &b, sizeof b);
        char name[96];
        snprintf(name, sizeof name, "libc.helper.convert.float:%s", floats[i].what);
        DPReport(c, name, YES, nil,
                 DPJObject(@"__fixsfdi", DP_HAS(__fixsfdi) ? hex64((uint64_t)__fixsfdi(b)) : kAbsent,
                           @"__fixunssfdi", DP_HAS(__fixunssfdi) ? hex64(__fixunssfdi(b)) : kAbsent,
                           @"(int64_t)f", DP_HAS(__fixsfdi) ? hex64((uint64_t)exprFixSfDi(&vf, &vf)) : kAbsent,
                           @"(uint64_t)f", DP_HAS(__fixunssfdi) ? hex64(exprFixUnsSfDi(&vf, &vf)) : kAbsent, nil));
    }
    // Integers to floating point: the boundaries of rounding, and values a
    // conversion that goes through a double first rounds twice (2^60 + 2^36
    // + 1 is a float of 2^60 + 2^37 rounded once, and 2^60 rounded twice).
    static const int64_t signedValues[] = {
        0,
        -1,
        (1LL << 53) + 1,
        (1LL << 53) + 3,
        -((1LL << 53) + 1),
        (1LL << 62) + (1LL << 9),
        (1LL << 62) + (3LL << 9),
        INT64_MAX,
        INT64_MIN,
        (1LL << 24) + 1,
        (1LL << 24) + 3,
        -((1LL << 24) + 1),
        (1LL << 60) + (1LL << 36) + 1,
        -((1LL << 60) + (1LL << 36) + 1),
    };
    for (size_t i = 0; i < sizeof signedValues / sizeof signedValues[0]; i++) {
        const int64_t v = signedValues[i];
        volatile int64_t vv = v;
        char name[96];
        snprintf(name, sizeof name, "libc.helper.convert.int64:%lld", v);
        DPReport(c, name, YES, nil,
                 DPJObject(@"__floatdidf", DP_HAS(__floatdidf) ? hex64(__floatdidf(v)) : kAbsent,
                           @"__floatdisf", DP_HAS(__floatdisf) ? hex32(__floatdisf(v)) : kAbsent,
                           @"(double)i", DP_HAS(__floatdidf) ? hex64(exprFloatDiDf(&vv)) : kAbsent,
                           @"(float)i", DP_HAS(__floatdisf) ? hex32(exprFloatDiSf(&vv)) : kAbsent, nil));
    }
    static const uint64_t unsignedValues[] = {
        UINT64_MAX,
        (1ULL << 63) | 1,
        (1ULL << 53) + 1,
        0x8000000000000400ULL,
        0x8000000000000c00ULL,
        (1ULL << 63) + (1ULL << 39) + 1,
        0xffffff8000000000ULL,
        0xffffff7fffffffffULL,
    };
    for (size_t i = 0; i < sizeof unsignedValues / sizeof unsignedValues[0]; i++) {
        const uint64_t v = unsignedValues[i];
        volatile uint64_t vv = v;
        char name[96];
        snprintf(name, sizeof name, "libc.helper.convert.uint64:0x%llx", v);
        DPReport(c, name, YES, nil,
                 DPJObject(@"__floatundidf", DP_HAS(__floatundidf) ? hex64(__floatundidf(v)) : kAbsent,
                           @"__floatundisf", DP_HAS(__floatundisf) ? hex32(__floatundisf(v)) : kAbsent,
                           @"(double)u", DP_HAS(__floatundidf) ? hex64(exprFloatUnDiDf(&vv)) : kAbsent,
                           @"(float)u", DP_HAS(__floatundisf) ? hex32(exprFloatUnDiSf(&vv)) : kAbsent, nil));
    }
}

// ------------------------------------------------------------------ the VFP helpers

// An operand pair of the single helpers and of the double ones.
static const struct {
    const char *what;
    uint32_t a, b;
} kSinglePairs[] = {
    {"1,2^-24", 0x3f800000, 0x33800000},     {"denorm,0", 0x00000001, 0x00000000},
    {"minNormal,-denorm", 0x00800000, 0x80000001}, {"minNormal,0.5", 0x00800000, 0x3f000000},
    {"qnan:payload,1", 0x7fc00123, 0x3f800000}, {"snan,1", 0x7f800001, 0x3f800000},
    {"inf,-inf", 0x7f800000, 0xff800000},    {"1,0", 0x3f800000, 0x00000000},
    {"0,0", 0x00000000, 0x00000000},         {"max,2", 0x7f7fffff, 0x40000000},
    {"0.1,0.2", 0x3dcccccd, 0x3e4ccccd},
};
static const struct {
    const char *what;
    uint64_t a, b;
} kDoublePairs[] = {
    {"1,2^-53", 0x3ff0000000000000ULL, 0x3ca0000000000000ULL},
    {"denorm,0", 0x0000000000000001ULL, 0x0000000000000000ULL},
    {"minNormal,-denorm", 0x0010000000000000ULL, 0x8000000000000001ULL},
    {"minNormal,0.5", 0x0010000000000000ULL, 0x3fe0000000000000ULL},
    {"qnan:payload,1", 0x7ff8000000000123ULL, 0x3ff0000000000000ULL},
    {"snan,1", 0x7ff0000000000001ULL, 0x3ff0000000000000ULL},
    {"inf,-inf", 0x7ff0000000000000ULL, 0xfff0000000000000ULL},
    {"1,0", 0x3ff0000000000000ULL, 0x0000000000000000ULL},
    {"0,0", 0x0000000000000000ULL, 0x0000000000000000ULL},
    {"max,2", 0x7fefffffffffffffULL, 0x4000000000000000ULL},
    {"0.1,0.2", 0x3fb999999999999aULL, 0x3fc999999999999aULL},
};

typedef uint64_t (*DPHelper)(uint64_t a, uint64_t b, int single);

// Each helper as one shape: operands widened to 64 bits, the result too.
#define DP_SINGLE2(fn_) static uint64_t call_##fn_(uint64_t a, uint64_t b, int s) { (void)s; return fn_((uint32_t)a, (uint32_t)b); }
#define DP_DOUBLE2(fn_) static uint64_t call_##fn_(uint64_t a, uint64_t b, int s) { (void)s; return fn_(a, b); }

DP_SINGLE2(__addsf3vfp)
DP_SINGLE2(__subsf3vfp)
DP_SINGLE2(__mulsf3vfp)
DP_SINGLE2(__divsf3vfp)
DP_DOUBLE2(__adddf3vfp)
DP_DOUBLE2(__subdf3vfp)
DP_DOUBLE2(__muldf3vfp)
DP_DOUBLE2(__divdf3vfp)

// The two words a helper returned, as hex of its width.
static NSString *resultHex(uint64_t v, int width) { return width == 4 ? hex32((uint32_t)v) : hex64(v); }

// One helper on one pair, under each mode: {"launch": [result, flags], ...};
// or {"absent": true} where the system has no such helper.
static NSString *underModes(BOOL there, uint64_t (^call)(void), int width) {
    if (!there) return kAbsent;
    NSMutableArray *parts = [NSMutableArray array];
    for (int m = 0; m < kModeCount; m++) {
        const uint32_t saved = dp_fp_control();
        dp_set_fp_control(modeFPSCR(saved, m));
        const uint64_t r = call();
        const uint32_t after = dp_fp_control();
        dp_set_fp_control(saved);
        [parts addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(kModes[m].name),
                                                    DPJArray(@[ resultHex(r, width), hex32(after & DP_FPSCR_FLAGS) ])]];
    }
    return [NSString stringWithFormat:@"{%@}", [parts componentsJoinedByString:@","]];
}

DP_CASE(libc_helpers_vfp_arithmetic, behaviour) {
    static const struct {
        const char *name;
        DPHelper fn;
        int single;
    } binary[] = {
        {"__addsf3vfp", call___addsf3vfp, 1}, {"__subsf3vfp", call___subsf3vfp, 1},
        {"__mulsf3vfp", call___mulsf3vfp, 1}, {"__divsf3vfp", call___divsf3vfp, 1},
        {"__adddf3vfp", call___adddf3vfp, 0}, {"__subdf3vfp", call___subdf3vfp, 0},
        {"__muldf3vfp", call___muldf3vfp, 0}, {"__divdf3vfp", call___divdf3vfp, 0},
    };
    // Whether each is there, in the same order: a weak import's address is
    // not a constant, so it is read when the case runs.
    const void *const there[] = {(const void *)__addsf3vfp, (const void *)__subsf3vfp, (const void *)__mulsf3vfp,
                                 (const void *)__divsf3vfp, (const void *)__adddf3vfp, (const void *)__subdf3vfp,
                                 (const void *)__muldf3vfp, (const void *)__divdf3vfp};
    for (size_t h = 0; h < sizeof binary / sizeof binary[0]; h++) {
        const size_t pairs = binary[h].single ? sizeof kSinglePairs / sizeof kSinglePairs[0]
                                              : sizeof kDoublePairs / sizeof kDoublePairs[0];
        for (size_t p = 0; p < pairs; p++) {
            const uint64_t a = binary[h].single ? kSinglePairs[p].a : kDoublePairs[p].a;
            const uint64_t b = binary[h].single ? kSinglePairs[p].b : kDoublePairs[p].b;
            const char *what = binary[h].single ? kSinglePairs[p].what : kDoublePairs[p].what;
            DPHelper fn = binary[h].fn;
            const int single = binary[h].single;
            NSString *value = underModes(there[h] != NULL, ^{ return fn(a, b, single); }, single ? 4 : 8);
            char name[96];
            snprintf(name, sizeof name, "libc.helper.%s:%s", binary[h].name, what);
            DPReport(c, name, YES, nil, value);
        }
    }
}

// The helpers of one operand, each on its own values.
DP_CASE(libc_helpers_vfp_convert, behaviour) {
    static const uint32_t singles[] = {0x00000001, 0x807fffff, 0x7fc00123, 0x7f800001, 0xff800000,
                                       0x4f000000, 0xcf000001, 0x4f800000, 0xbf000000, 0xbf800000,
                                       0x3fc00000, 0x4b800001};
    static const uint64_t doubles[] = {0x0000000000000001ULL, 0x36a0000000000000ULL, 0x7ff8000000000123ULL,
                                       0x7ff0000000000001ULL, 0x41e0000000000000ULL, 0xc1e0000000200000ULL,
                                       0x41f0000000000000ULL, 0xbfe0000000000000ULL, 0x3ff8000000000000ULL,
                                       0x3ff0000010000000ULL, 0x47efffffe0000000ULL, 0x47efffffffffffffULL};
    static const uint32_t ints[] = {0, 1, 0x7fffffff, 0x80000000, 0x01000001, 0x01000003, 0xffffffff, 0x80000001};
    for (size_t i = 0; i < sizeof singles / sizeof singles[0]; i++) {
        const uint32_t v = singles[i];
        char name[96];
        snprintf(name, sizeof name, "libc.helper.single:0x%08x", v);
        DPReport(c, name, YES, nil,
                 DPJObject(@"__negsf2vfp", underModes(DP_HAS(__negsf2vfp), ^{ return (uint64_t)__negsf2vfp(v); }, 4),
                           @"__extendsfdf2vfp", underModes(DP_HAS(__extendsfdf2vfp), ^{ return __extendsfdf2vfp(v); }, 8),
                           @"__fixsfsivfp",
                           underModes(DP_HAS(__fixsfsivfp), ^{ return (uint64_t)(uint32_t)__fixsfsivfp(v); }, 4),
                           @"__fixunssfsivfp",
                           underModes(DP_HAS(__fixunssfsivfp), ^{ return (uint64_t)__fixunssfsivfp(v); }, 4), nil));
    }
    for (size_t i = 0; i < sizeof doubles / sizeof doubles[0]; i++) {
        const uint64_t v = doubles[i];
        char name[96];
        snprintf(name, sizeof name, "libc.helper.double:0x%016llx", v);
        DPReport(c, name, YES, nil,
                 DPJObject(@"__negdf2vfp", underModes(DP_HAS(__negdf2vfp), ^{ return __negdf2vfp(v); }, 8),
                           @"__truncdfsf2vfp",
                           underModes(DP_HAS(__truncdfsf2vfp), ^{ return (uint64_t)__truncdfsf2vfp(v); }, 4),
                           @"__fixdfsivfp",
                           underModes(DP_HAS(__fixdfsivfp), ^{ return (uint64_t)(uint32_t)__fixdfsivfp(v); }, 4),
                           @"__fixunsdfsivfp",
                           underModes(DP_HAS(__fixunsdfsivfp), ^{ return (uint64_t)__fixunsdfsivfp(v); }, 4), nil));
    }
    for (size_t i = 0; i < sizeof ints / sizeof ints[0]; i++) {
        const uint32_t v = ints[i];
        char name[96];
        snprintf(name, sizeof name, "libc.helper.int:0x%08x", v);
        DPReport(c, name, YES, nil,
                 DPJObject(@"__floatsisfvfp",
                           underModes(DP_HAS(__floatsisfvfp), ^{ return (uint64_t)__floatsisfvfp((int32_t)v); }, 4),
                           @"__floatsidfvfp",
                           underModes(DP_HAS(__floatsidfvfp), ^{ return __floatsidfvfp((int32_t)v); }, 8),
                           @"__floatunssisfvfp",
                           underModes(DP_HAS(__floatunssisfvfp), ^{ return (uint64_t)__floatunssisfvfp(v); }, 4),
                           @"__floatunssidfvfp",
                           underModes(DP_HAS(__floatunssidfvfp), ^{ return __floatunssidfvfp(v); }, 8), nil));
    }
}

// ------------------------------------------------------------------ the comparisons, in a build of traps

static const struct {
    const char *what;
    uint32_t a, b;
} kCompareSingles[] = {
    {"1,2", 0x3f800000, 0x40000000},  {"2,1", 0x40000000, 0x3f800000},  {"1,1", 0x3f800000, 0x3f800000},
    {"0,-0", 0x00000000, 0x80000000}, {"qnan,1", 0x7fc00000, 0x3f800000}, {"1,qnan", 0x3f800000, 0x7fc00000},
    {"snan,snan", 0x7f800001, 0x7f800001}, {"denorm,0", 0x00000001, 0x00000000},
    {"-denorm,denorm", 0x80000001, 0x00000001}, {"inf,inf", 0x7f800000, 0x7f800000},
};
static const struct {
    const char *what;
    uint64_t a, b;
} kCompareDoubles[] = {
    {"1,2", 0x3ff0000000000000ULL, 0x4000000000000000ULL},
    {"2,1", 0x4000000000000000ULL, 0x3ff0000000000000ULL},
    {"1,1", 0x3ff0000000000000ULL, 0x3ff0000000000000ULL},
    {"0,-0", 0x0000000000000000ULL, 0x8000000000000000ULL},
    {"qnan,1", 0x7ff8000000000000ULL, 0x3ff0000000000000ULL},
    {"1,qnan", 0x3ff0000000000000ULL, 0x7ff8000000000000ULL},
    {"snan,snan", 0x7ff0000000000001ULL, 0x7ff0000000000001ULL},
    {"denorm,0", 0x0000000000000001ULL, 0x0000000000000000ULL},
    {"-denorm,denorm", 0x8000000000000001ULL, 0x0000000000000001ULL},
    {"inf,inf", 0x7ff0000000000000ULL, 0x7ff0000000000000ULL},
};

DP_TRAP_CASE(libc_helpers_vfp_compare, behaviour) {
    // Not static: a weak import's address is read when the case runs, NULL
    // where the system has no such helper.
    const struct {
        const char *name;
        int (*single)(uint32_t, uint32_t);
        int (*dbl)(uint64_t, uint64_t);
    } compares[] = {
        {"__eqsf2vfp", __eqsf2vfp, NULL},   {"__nesf2vfp", __nesf2vfp, NULL}, {"__ltsf2vfp", __ltsf2vfp, NULL},
        {"__lesf2vfp", __lesf2vfp, NULL},   {"__gtsf2vfp", __gtsf2vfp, NULL}, {"__gesf2vfp", __gesf2vfp, NULL},
        {"__unordsf2vfp", __unordsf2vfp, NULL}, {"__eqdf2vfp", NULL, __eqdf2vfp}, {"__nedf2vfp", NULL, __nedf2vfp},
        {"__ltdf2vfp", NULL, __ltdf2vfp},   {"__ledf2vfp", NULL, __ledf2vfp}, {"__gtdf2vfp", NULL, __gtdf2vfp},
        {"__gedf2vfp", NULL, __gedf2vfp},   {"__unorddf2vfp", NULL, __unorddf2vfp},
    };
    for (size_t h = 0; h < sizeof compares / sizeof compares[0]; h++) {
        char step[64];
        snprintf(step, sizeof step, "libc.helper.%s", compares[h].name);
        if (!DPStep(c, step)) continue;
        const BOOL single = h < 7;
        const size_t pairs = single ? sizeof kCompareSingles / sizeof kCompareSingles[0]
                                    : sizeof kCompareDoubles / sizeof kCompareDoubles[0];
        for (size_t p = 0; p < pairs; p++) {
            NSString *value;
            const char *what;
            if (single) {
                int (*fn)(uint32_t, uint32_t) = compares[h].single;
                const uint32_t a = kCompareSingles[p].a, b = kCompareSingles[p].b;
                what = kCompareSingles[p].what;
                value = underModes(fn != NULL, ^{ return (uint64_t)(uint32_t)fn(a, b); }, 4);
            } else {
                int (*fn)(uint64_t, uint64_t) = compares[h].dbl;
                const uint64_t a = kCompareDoubles[p].a, b = kCompareDoubles[p].b;
                what = kCompareDoubles[p].what;
                value = underModes(fn != NULL, ^{ return (uint64_t)(uint32_t)fn(a, b); }, 4);
            }
            char name[96];
            snprintf(name, sizeof name, "libc.helper.%s:%s", compares[h].name, what);
            DPReport(c, name, YES, nil, value);
        }
    }
}

// ------------------------------------------------------------------ a divide by zero, in a build of traps

typedef struct {
    int which;
    uint64_t a;
    uint64_t result;
    uint64_t rest;
    DPUDivModDi4 udivmoddi4;
} DPDivZero;

// Plain C, no object: the handler leaves it by siglongjmp. Run only where
// the helper it calls is there (see present()).
static void divideByZero(void *arg) {
    DPDivZero *d = arg;
    volatile int32_t a32 = (int32_t)d->a, zero32 = 0;
    volatile uint32_t u32 = (uint32_t)d->a, zeroU32 = 0;
    volatile int64_t a64 = (int64_t)d->a, zero64 = 0;
    switch (d->which) {
    case 0: d->result = (uint32_t)__divsi3(a32, 0); break;
    case 1: d->result = (uint32_t)__modsi3(a32, 0); break;
    case 2: d->result = __udivsi3((uint32_t)a32, 0); break;
    case 3: d->result = __umodsi3((uint32_t)a32, 0); break;
    case 4: d->result = (uint64_t)__divdi3(a64, 0); break;
    case 5: d->result = (uint64_t)__moddi3(a64, 0); break;
    case 6: d->result = __udivdi3((uint64_t)a64, 0); break;
    case 7: d->result = __umoddi3((uint64_t)a64, 0); break;
    case 8: {
        int32_t rem = 0x5a5a5a5a;
        d->result = (uint32_t)__divmodsi4(a32, 0, &rem);
        d->rest = (uint32_t)rem;
        break;
    }
    case 9: {
        uint32_t rem = 0x5a5a5a5a;
        d->result = __udivmodsi4((uint32_t)a32, 0, &rem);
        d->rest = rem;
        break;
    }
    case 10: {
        uint64_t rem = 0x5a5a5a5a5a5a5a5aULL;
        d->result = d->udivmoddi4((uint64_t)a64, 0, &rem);
        d->rest = rem;
        break;
    }
    case 11: d->result = (uint32_t)exprDivS32(&a32, &zero32); break;
    case 12: d->result = (uint32_t)exprModS32(&a32, &zero32); break;
    case 13: d->result = (uint64_t)exprDivS64(&a64, &zero64); break;
    case 14: d->result = (uint64_t)exprModS64(&a64, &zero64); break;
    case 15: d->result = exprDivU32(&u32, &zeroU32); break;
    case 16: d->result = exprModU32(&u32, &zeroU32); break;
    }
}

// Whether the helper a form of divideByZero calls is there.
static BOOL present(int which, DPUDivModDi4 udivmoddi4) {
    switch (which) {
    case 0: case 11: return DP_HAS(__divsi3);
    case 1: case 12: return DP_HAS(__modsi3);
    case 2: case 15: return DP_HAS(__udivsi3);
    case 3: case 16: return DP_HAS(__umodsi3);
    case 4: case 13: return DP_HAS(__divdi3);
    case 5: case 14: return DP_HAS(__moddi3);
    case 6: return DP_HAS(__udivdi3);
    case 7: return DP_HAS(__umoddi3);
    case 8: return DP_HAS(__divmodsi4);
    case 9: return DP_HAS(__udivmodsi4);
    case 10: return udivmoddi4 != NULL;
    }
    return NO;
}

DP_TRAP_CASE(libc_helpers_divide_by_zero, behaviour) {
    static const char *const names[] = {"__divsi3", "__modsi3", "__udivsi3", "__umodsi3", "__divdi3", "__moddi3",
                                        "__udivdi3", "__umoddi3", "__divmodsi4", "__udivmodsi4", "__udivmoddi4",
                                        "a/b.s32", "a%b.s32", "a/b.s64", "a%b.s64", "a/b.u32", "a%b.u32"};
    static const int64_t dividends[] = {7, -7};
    DPUDivModDi4 udivmoddi4 = (DPUDivModDi4)DPSym("__udivmoddi4");
    for (size_t w = 0; w < sizeof names / sizeof names[0]; w++) {
        for (size_t i = 0; i < sizeof dividends / sizeof dividends[0]; i++) {
            char name[96];
            const BOOL expr = names[w][0] == 'a';
            snprintf(name, sizeof name, "libc.%s.%s:%lld,0", expr ? "expr" : "helper", names[w], dividends[i]);
            if (!present((int)w, udivmoddi4)) {
                DPReport(c, name, NO, nil, kAbsent);
                continue;
            }
            DPDivZero d = {(int)w, (uint64_t)dividends[i], 0x5a5a5a5a5a5a5a5aULL, 0x5a5a5a5a5a5a5a5aULL, udivmoddi4};
            DPTrapState r;
            if (!DPTrapCall(c, name, &r, divideByZero, &d)) continue;
            DPReport(c, name, r.returned != 0, nil,
                     DPJObject(@"trap", DPJTrap(&r, (const void *)divideByZero, &d),
                               @"result", r.returned ? hex64(d.result) : @"null",
                               @"rest", r.returned && w >= 8 && w <= 10 ? hex64(d.rest) : @"null", nil));
        }
    }
}

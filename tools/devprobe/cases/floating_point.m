// Floating point as the processor answers it: FPSCR as a process and its
// threads start with it, and what scalar VFP and NEON make of denormals,
// NaNs and FPSCR's rounding mode -- each result as its raw bits, with the
// cumulative flags it raised.
//
// A case that read the four bytes 0x00000010 as a float printed 0 on an
// iPhone 5 and 2.2420775429197073e-44 under Purple Emulator, which
// emulates neither FPSCR's flush-to-zero (FZ, bit 24) nor its default-NaN
// mode (DN, bit 25) and reads its rounding mode for VCVTR alone
// (docs/architecture.md, "Floating point in the interpreter"). These say
// what the device does.
//
// Each operation is a naked ARM function of its own (DP_FP_OP) whose
// operands come from memory, so the compiler folds nothing: it reads FPSCR,
// writes it with the bits the frame asks cleared and set -- NZCV, QC and the
// cumulative flags always cleared -- reads back what took, runs the
// instruction (or four of one kind), reads FPSCR again, stores the result
// and puts FPSCR back as it found it. It uses r0-r3 and d0-d5, which any
// call may change.
//
// An operation is run under FPSCR as the process has it ("launch"), with FZ
// and DN both clear ("FZ0DN0") and both set ("FZ1DN1"); the conversions and
// sums that round, under each of the four rounding modes ("RN", "RP", "RM",
// "RZ"), FZ and DN as the process has them. A line is
// fp.<instruction>:<operands>.<mode>; its value has the operands and the
// result as hex ("0x%08x" a single or a lane, "0x%016llx" a double), FPSCR as
// the operation ran ("fpscr") and right after it ("after"), the cumulative
// flags in "after" by name, and a compare's NZCV; its bytes are the result
// in memory order; ok is whether FPSCR had the mode asked while it ran.

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#import "devprobe.h"

#define DP_FZ (1u << 24)
#define DP_DN (1u << 25)
#define DP_RMODE (3u << 22)
// What every operation starts with clear: NZCV, QC, and IDC, IXC, UFC, OFC,
// DZC and IOC. So "after" holds what the one operation raised, and a
// compare's flags.
#define DP_CLEARED 0xF800009Fu

static inline uint32_t fpscrRead(void) {
    uint32_t v;
    __asm volatile("vmrs %0, fpscr" : "=r"(v) : : "memory");
    return v;
}

static inline void fpscrWrite(uint32_t v) {
    __asm volatile("vmsr fpscr, %0" : : "r"(v) : "memory");
}

// ------------------------------------------------------------------ the operations

typedef struct {
    uint32_t clear;  // 0   FPSCR's bits cleared for the operation...
    uint32_t set;    // 4   ...and those then set
    uint32_t saved;  // 8   FPSCR as the function found it, put back as it leaves
    uint32_t during; // 12  FPSCR as the operation ran, read back after the write
    uint32_t after;  // 16  FPSCR right after the operation
    uint32_t unused[3];
    uint32_t a[4];   // 32  q0: d0 and d1, s0-s3
    uint32_t b[4];   // 48  q1: d2 and d3, s4-s7
    uint32_t r[4];   // 64  q2: d4 and d5, s8-s11; 0xA5 where nothing is written
} DPFPFrame;

_Static_assert(offsetof(DPFPFrame, set) == 4 && offsetof(DPFPFrame, saved) == 8 &&
                   offsetof(DPFPFrame, during) == 12 && offsetof(DPFPFrame, after) == 16 &&
                   offsetof(DPFPFrame, a) == 32 && offsetof(DPFPFrame, b) == 48 &&
                   offsetof(DPFPFrame, r) == 64,
               "the offsets DP_FP_ENTER and DP_FP_LEAVE use");

#define DP_FP_ENTER                                                                         \
    "vmrs r2, fpscr\n\t"                                                                    \
    "str r2, [r0, #8]\n\t"                                                                  \
    "ldr r1, [r0, #0]\n\t"                                                                  \
    "bic r3, r2, r1\n\t"                                                                    \
    "ldr r1, [r0, #4]\n\t"                                                                  \
    "orr r3, r3, r1\n\t"                                                                    \
    "vldr d0, [r0, #32]\n\t"                                                                \
    "vldr d1, [r0, #40]\n\t"                                                                \
    "vldr d2, [r0, #48]\n\t"                                                                \
    "vldr d3, [r0, #56]\n\t"                                                                \
    "vldr d4, [r0, #64]\n\t"                                                                \
    "vldr d5, [r0, #72]\n\t"                                                                \
    "vmsr fpscr, r3\n\t"                                                                    \
    "vmrs r3, fpscr\n\t"                                                                    \
    "str r3, [r0, #12]\n\t"

#define DP_FP_LEAVE                                                                         \
    "vmrs r3, fpscr\n\t"                                                                    \
    "str r3, [r0, #16]\n\t"                                                                 \
    "vstr d4, [r0, #64]\n\t"                                                                \
    "vstr d5, [r0, #72]\n\t"                                                                \
    "ldr r2, [r0, #8]\n\t"                                                                  \
    "vmsr fpscr, r2\n\t"                                                                    \
    "bx lr\n\t"

#define DP_FP_OP(fn_, body_)                                                                \
    __attribute__((naked, noinline)) static void fn_(DPFPFrame *f) {                        \
        __asm volatile(DP_FP_ENTER body_ DP_FP_LEAVE);                                      \
    }

DP_FP_OP(fp_vadd_f32, "vadd.f32 s8, s0, s4\n\t")
DP_FP_OP(fp_vmul_f32, "vmul.f32 s8, s0, s4\n\t")
DP_FP_OP(fp_vcmp_f32, "vcmp.f32 s0, s4\n\t")
DP_FP_OP(fp_vadd_f64, "vadd.f64 d4, d0, d2\n\t")
DP_FP_OP(fp_vmul_f64, "vmul.f64 d4, d0, d2\n\t")
DP_FP_OP(fp_vcmp_f64, "vcmp.f64 d0, d2\n\t")
DP_FP_OP(fp_vcvt_f64_f32, "vcvt.f64.f32 d4, s0\n\t")
DP_FP_OP(fp_vcvt_f32_f64, "vcvt.f32.f64 s8, d0\n\t")
DP_FP_OP(fp_vadd_f32_q, "vadd.f32 q2, q0, q1\n\t")
DP_FP_OP(fp_vmul_f32_q, "vmul.f32 q2, q0, q1\n\t")
DP_FP_OP(fp_vrecpe_f32_q, "vrecpe.f32 q2, q0\n\t")
DP_FP_OP(fp_vadd_f32_x4,
         "vadd.f32 s8, s0, s4\n\t"
         "vadd.f32 s9, s1, s5\n\t"
         "vadd.f32 s10, s2, s6\n\t"
         "vadd.f32 s11, s3, s7\n\t")
DP_FP_OP(fp_vcvtr_s32_f32_x4,
         "vcvtr.s32.f32 s8, s0\n\t"
         "vcvtr.s32.f32 s9, s1\n\t"
         "vcvtr.s32.f32 s10, s2\n\t"
         "vcvtr.s32.f32 s11, s3\n\t")
DP_FP_OP(fp_vcvt_s32_f32_x4,
         "vcvt.s32.f32 s8, s0\n\t"
         "vcvt.s32.f32 s9, s1\n\t"
         "vcvt.s32.f32 s10, s2\n\t"
         "vcvt.s32.f32 s11, s3\n\t")

// How an operand or a result is read: not at all, a single (one word), a
// double (two, the low one first) or four words (a Q register's lanes, or
// four S registers).
typedef enum { DPFPNone, DPFPSingle, DPFPDouble, DPFPQuad } DPFPShape;
#define S DPFPSingle
#define D DPFPDouble
#define Q DPFPQuad
#define NONE DPFPNone
// A double as the two words it is in memory.
#define D64(x) (uint32_t)(x##ull), (uint32_t)((x##ull) >> 32)

typedef struct {
    const char *name;
    void (*fn)(DPFPFrame *);
    DPFPShape a, b, r;
    uint32_t av[4], bv[4];
} DPFPOp;

// Denormals in and out. 0x00000010 is the single the case of the line
// bounds options read; 2^-64 (0x1f800000) squared is 2^-128, a denormal
// single exactly (0x00200000), and 2^-512 squared 2^-1024, a denormal double
// exactly (0x0004000000000000); a unit more in the last place of one makes
// the product inexact. 2^-140 (0x3730000000000000) narrows to the denormal
// single 0x00000200. The NEON lanes: a denormal, a negative one, 1 plus a
// denormal, and two denormals whose sum is the least normal single; then
// products as the scalar ones, and the reciprocal estimate of two denormals,
// a negative one and 1.
static const DPFPOp kDenormalOps[] = {
    {"vadd.f32:denormal,+0", fp_vadd_f32, S, S, S, {0x00000010}, {0}},
    {"vadd.f32:denormal,denormal", fp_vadd_f32, S, S, S, {0x00400000}, {0x00400000}},
    {"vmul.f32:denormal,1", fp_vmul_f32, S, S, S, {0x00000010}, {0x3f800000}},
    {"vmul.f32:2^-64,2^-64", fp_vmul_f32, S, S, S, {0x1f800000}, {0x1f800000}},
    {"vmul.f32:2^-64+ulp,2^-64", fp_vmul_f32, S, S, S, {0x1f800001}, {0x1f800000}},
    {"vcmp.f32:denormal,+0", fp_vcmp_f32, S, S, NONE, {0x00000010}, {0}},
    {"vcvt.f64.f32:denormal", fp_vcvt_f64_f32, S, NONE, D, {0x00000010}, {0}},
    {"vcvt.f32.f64:2^-140", fp_vcvt_f32_f64, D, NONE, S, {D64(0x3730000000000000)}, {0}},
    {"vadd.f64:denormal,+0", fp_vadd_f64, D, D, D, {D64(0x0000000000000010)}, {D64(0)}},
    {"vadd.f64:denormal,denormal", fp_vadd_f64, D, D, D, {D64(0x0008000000000000)},
     {D64(0x0008000000000000)}},
    {"vmul.f64:denormal,1", fp_vmul_f64, D, D, D, {D64(0x0000000000000010)}, {D64(0x3ff0000000000000)}},
    {"vmul.f64:2^-512,2^-512", fp_vmul_f64, D, D, D, {D64(0x1ff0000000000000)}, {D64(0x1ff0000000000000)}},
    {"vmul.f64:2^-512+ulp,2^-512", fp_vmul_f64, D, D, D, {D64(0x1ff0000000000001)},
     {D64(0x1ff0000000000000)}},
    {"vcmp.f64:denormal,+0", fp_vcmp_f64, D, D, NONE, {D64(0x0000000000000010)}, {D64(0)}},
    {"vcvt.f32.f64:denormal", fp_vcvt_f32_f64, D, NONE, S, {D64(0x0000000000000010)}, {0}},
    {"vadd.f32.q:denormals", fp_vadd_f32_q, Q, Q, Q, {0x00000010, 0x80000010, 0x3f800000, 0x00400000},
     {0x00000000, 0x00000000, 0x00000001, 0x00400000}},
    {"vmul.f32.q:denormals", fp_vmul_f32_q, Q, Q, Q, {0x00000010, 0x1f800000, 0x1f800001, 0x00400000},
     {0x3f800000, 0x1f800000, 0x1f800000, 0x40000000}},
    {"vrecpe.f32.q:denormals", fp_vrecpe_f32_q, Q, NONE, Q, {0x00000010, 0x00400000, 0x80000001, 0x3f800000},
     {0}},
};

// NaNs: two quiet ones with payloads and signs that tell them apart (the
// first operand's, or the default NaN 0x7fc00000), a signalling one with a
// number and after a quiet one (quieted and propagated, or the default), a
// quiet single widened (its payload moved up, or the default double), and
// the same of NEON's lanes: two quiet NaNs, a NaN on either side of 1, and a
// signalling NaN with 1.
static const DPFPOp kNaNOps[] = {
    {"vadd.f32:qNaN,-qNaN", fp_vadd_f32, S, S, S, {0x7fc00001}, {0xffc00002}},
    {"vadd.f32:sNaN,1", fp_vadd_f32, S, S, S, {0x7f800001}, {0x3f800000}},
    {"vadd.f32:qNaN,sNaN", fp_vadd_f32, S, S, S, {0x7fc00001}, {0x7f800002}},
    {"vcvt.f64.f32:qNaN", fp_vcvt_f64_f32, S, NONE, D, {0x7fc00001}, {0}},
    {"vadd.f64:qNaN,-qNaN", fp_vadd_f64, D, D, D, {D64(0x7ff8000000000001)}, {D64(0xfff8000000000002)}},
    {"vadd.f64:sNaN,1", fp_vadd_f64, D, D, D, {D64(0x7ff0000000000001)}, {D64(0x3ff0000000000000)}},
    {"vadd.f32.q:NaNs", fp_vadd_f32_q, Q, Q, Q, {0x7fc00001, 0x7fc00001, 0x3f800000, 0x7f800001},
     {0xffc00002, 0x3f800000, 0xffc00002, 0x3f800000}},
};

// The rounding mode: VCVTR of 2.5, -2.5, 1.5 and -0.5 by FPSCR's mode, VCVT
// of the same toward zero whatever the mode, and 1 + 2^-24, -1 - 2^-24,
// 1 + 3*2^-25 and -1 - 3*2^-25 -- a tie and a sum past it, each sign -- as
// four scalar VADDs and as one NEON VADD.
static const DPFPOp kRoundingOps[] = {
    {"vcvtr.s32.f32:2.5,-2.5,1.5,-0.5", fp_vcvtr_s32_f32_x4, Q, NONE, Q,
     {0x40200000, 0xc0200000, 0x3fc00000, 0xbf000000}, {0}},
    {"vcvt.s32.f32:2.5,-2.5,1.5,-0.5", fp_vcvt_s32_f32_x4, Q, NONE, Q,
     {0x40200000, 0xc0200000, 0x3fc00000, 0xbf000000}, {0}},
    {"vadd.f32.x4:1+2^-24,-1-2^-24,1+3*2^-25,-1-3*2^-25", fp_vadd_f32_x4, Q, Q, Q,
     {0x3f800000, 0xbf800000, 0x3f800000, 0xbf800000}, {0x33800000, 0xb3800000, 0x33c00000, 0xb3c00000}},
    {"vadd.f32.q:1+2^-24,-1-2^-24,1+3*2^-25,-1-3*2^-25", fp_vadd_f32_q, Q, Q, Q,
     {0x3f800000, 0xbf800000, 0x3f800000, 0xbf800000}, {0x33800000, 0xb3800000, 0x33c00000, 0xb3c00000}},
};

#undef S
#undef D
#undef Q
#undef NONE

typedef struct {
    const char *name;
    uint32_t clear, set;
} DPFPMode;

static const DPFPMode kModes[] = {
    {"launch", 0, 0},
    {"FZ0DN0", DP_FZ | DP_DN, 0},
    {"FZ1DN1", DP_FZ | DP_DN, DP_FZ | DP_DN},
};

static const DPFPMode kRoundings[] = {
    {"RN", DP_RMODE, 0u << 22},
    {"RP", DP_RMODE, 1u << 22},
    {"RM", DP_RMODE, 2u << 22},
    {"RZ", DP_RMODE, 3u << 22},
};

// ------------------------------------------------------------------ the lines

static NSString *words(const uint32_t *w, DPFPShape s) {
    switch (s) {
        case DPFPSingle: return DPJHex32(w[0]);
        case DPFPDouble: return DPJHex64((uint64_t)w[1] << 32 | w[0]);
        case DPFPQuad: return DPJArray(@[ DPJHex32(w[0]), DPJHex32(w[1]), DPJHex32(w[2]), DPJHex32(w[3]) ]);
        case DPFPNone: break;
    }
    return @"null";
}

static size_t width(DPFPShape s) {
    switch (s) {
        case DPFPSingle: return 4;
        case DPFPDouble: return 8;
        case DPFPQuad: return 16;
        case DPFPNone: break;
    }
    return 0;
}

// The cumulative flags of an FPSCR, by name.
static NSString *flags(uint32_t v) {
    static const struct {
        uint32_t bit;
        const char *name;
    } names[] = {{1u << 0, "IOC"}, {1u << 1, "DZC"}, {1u << 2, "OFC"}, {1u << 3, "UFC"},
                 {1u << 4, "IXC"}, {1u << 7, "IDC"}, {1u << 27, "QC"}};
    NSMutableArray *out = [NSMutableArray array];
    for (size_t i = 0; i < sizeof names / sizeof names[0]; i++)
        if (v & names[i].bit) [out addObject:DPJCStr(names[i].name)];
    return DPJArray(out);
}

// The mode bits of FPSCR -- AHP, DN, FZ, RMode, Stride, Len and the trap
// enables -- field by field. NZCV, QC and the cumulative flags are left out:
// they say what the thread computed before the read, which on the main thread
// and a queue's is the system's work and differs from run to run and from one
// system to another, and are no part of the mode a thread is started in.
static const uint32_t kFPSCRMode = 0x07F79F00;

static NSString *fpscrJSON(uint32_t v) {
    return DPJObject(@"mode", DPJHex32(v & kFPSCRMode),
                     @"AHP", DPJInt((v >> 26) & 1), @"DN", DPJInt((v >> 25) & 1), @"FZ", DPJInt((v >> 24) & 1),
                     @"RMode", DPJInt((v >> 22) & 3), @"Stride", DPJInt((v >> 20) & 3),
                     @"Len", DPJInt((v >> 16) & 7), @"trapEnables", DPJHex32(v & 0x9F00), nil);
}

static void runOp(DPCase *c, const DPFPOp *op, const DPFPMode *mode) {
    DPFPFrame f;
    memset(&f, 0xA5, sizeof f);
    f.clear = DP_CLEARED | mode->clear;
    f.set = mode->set;
    memcpy(f.a, op->av, sizeof f.a);
    memcpy(f.b, op->bv, sizeof f.b);
    op->fn(&f);
    char name[128];
    snprintf(name, sizeof name, "fp.%s.%s", op->name, mode->name);
    const BOOL asked = (f.during & mode->clear) == mode->set;
    NSString *value;
    NSString *bytes;
    if (op->r == DPFPNone) {
        // A compare: its result is FPSCR's NZCV.
        value = DPJObject(@"a", words(f.a, op->a), @"b", words(f.b, op->b),
                          @"nzcv", [NSString stringWithFormat:@"\"0x%x\"", f.after >> 28],
                          @"fpscr", DPJHex32(f.during), @"after", DPJHex32(f.after), @"flags", flags(f.after), nil);
        bytes = DPHex(&f.after, 4);
    } else {
        value = DPJObject(@"a", words(f.a, op->a), @"b", words(f.b, op->b), @"r", words(f.r, op->r),
                          @"fpscr", DPJHex32(f.during), @"after", DPJHex32(f.after), @"flags", flags(f.after), nil);
        bytes = DPHex(f.r, width(op->r));
    }
    DPReport(c, name, asked, bytes, value);
}

// ------------------------------------------------------------------ FPSCR as a thread starts

// FPSCR before main: read by an initialiser of the executable, which dyld
// runs before main and so before UIKit or anything of the app's has run.
static uint32_t gFPSCRAtLoad;
static BOOL gFPSCRAtLoadRead;

__attribute__((constructor)) static void fpscrAtLoad(void) {
    gFPSCRAtLoad = fpscrRead();
    gFPSCRAtLoadRead = YES;
}

DP_LAUNCH_CASE(fp_fpscr_at_launch, abi) {
    if (gFPSCRAtLoadRead)
        { const uint32_t m = gFPSCRAtLoad & kFPSCRMode;
          DPReport(c, "fp.FPSCR.atLoad", YES, DPHex(&m, 4), fpscrJSON(gFPSCRAtLoad)); }
    else
        DPReport(c, "fp.FPSCR.atLoad", NO, nil, DPJStr(@"the initialiser did not run"));
    const uint32_t now = fpscrRead() & kFPSCRMode;
    DPReport(c, "fp.FPSCR.didFinishLaunching", YES, DPHex(&now, 4), fpscrJSON(now));
}

typedef struct {
    void *c;            // the case, retained until the line is said
    const char *name;
    uint32_t creator;   // FPSCR of the thread that made this one, as it made it
} DPFPThread;

static void *fpscrOnANewThread(void *p) {
    DPFPThread *t = p;
    const uint32_t seen = fpscrRead() & kFPSCRMode;
    dispatch_async(dispatch_get_main_queue(), ^{
        DPCase *c = (__bridge_transfer DPCase *)t->c;
        DPReport(c, t->name, YES, DPHex(&seen, 4),
                 DPJObject(@"fpscr", fpscrJSON(seen), @"creator", fpscrJSON(t->creator), nil));
        free(t);
        DPLetGo(c);
    });
    return NULL;
}

// A pthread of the app's own, made while this thread's FPSCR is as it is or,
// with `altered`, with FZ and DN clear and the mode toward zero: whether a
// thread starts with the system's FPSCR or its maker's.
static void startThread(DPCase *c, const char *name, BOOL altered) {
    DPFPThread *t = calloc(1, sizeof *t);
    t->name = name;
    t->c = (__bridge_retained void *)c;
    DPHold(c);
    const uint32_t mine = fpscrRead();
    if (altered) fpscrWrite((mine & ~(DP_FZ | DP_DN | DP_RMODE)) | (3u << 22));
    t->creator = fpscrRead();
    pthread_t thread;
    const int err = pthread_create(&thread, NULL, fpscrOnANewThread, t);
    if (altered) fpscrWrite(mine);
    if (err != 0) {
        DPReport(c, name, NO, nil, DPJObject(@"pthread_create", DPJInt(err), nil));
        CFRelease(t->c);
        free(t);
        DPLetGo(c);
        return;
    }
    pthread_detach(thread);
}

DP_CASE(fp_fpscr_threads, abi) {
    const uint32_t onMain = fpscrRead() & kFPSCRMode;
    DPReport(c, "fp.FPSCR.mainThread", YES, DPHex(&onMain, 4), fpscrJSON(onMain));
    startThread(c, "fp.FPSCR.newPthread", NO);
    startThread(c, "fp.FPSCR.newPthread.madeUnderFZ0DN0RZ", YES);
    DPHold(c);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        const uint32_t seen = fpscrRead() & kFPSCRMode;
        dispatch_async(dispatch_get_main_queue(), ^{
            DPReport(c, "fp.FPSCR.dispatchGlobalQueue", YES, DPHex(&seen, 4), fpscrJSON(seen));
            DPLetGo(c);
        });
    });
}

// ------------------------------------------------------------------ the arithmetic

DP_CASE(fp_denormals, abi) {
    for (size_t m = 0; m < sizeof kModes / sizeof kModes[0]; m++)
        for (size_t i = 0; i < sizeof kDenormalOps / sizeof kDenormalOps[0]; i++)
            runOp(c, &kDenormalOps[i], &kModes[m]);
}

DP_CASE(fp_nans, abi) {
    for (size_t m = 0; m < sizeof kModes / sizeof kModes[0]; m++)
        for (size_t i = 0; i < sizeof kNaNOps / sizeof kNaNOps[0]; i++)
            runOp(c, &kNaNOps[i], &kModes[m]);
}

DP_CASE(fp_rounding_modes, abi) {
    for (size_t m = 0; m < sizeof kRoundings / sizeof kRoundings[0]; m++)
        for (size_t i = 0; i < sizeof kRoundingOps / sizeof kRoundingOps[0]; i++)
            runOp(c, &kRoundingOps[i], &kRoundings[m]);
}

// A framework's arithmetic under the caller's FPSCR: CGAffineTransformScale
// of the identity by the denormal 0x00000010 and 1 multiplies in
// CoreGraphics' own code, which on the device runs under the thread's FPSCR
// and under Purple Emulator is the host's. "a" is the scaled entry's bits,
// "d" the other's (1); "after" is FPSCR when the call has returned.
_Static_assert(sizeof(CGFloat) == 4, "a CGFloat is a single on armv7");

DP_CASE(fp_framework_under_the_callers_mode, abi) {
    for (size_t m = 0; m < sizeof kModes / sizeof kModes[0]; m++) {
        const DPFPMode *mode = &kModes[m];
        volatile uint32_t bits = 0x00000010;
        const uint32_t raw = bits;
        CGFloat sx;
        memcpy(&sx, &raw, sizeof sx);
        const uint32_t saved = fpscrRead();
        fpscrWrite((saved & ~(DP_CLEARED | mode->clear)) | mode->set);
        const uint32_t during = fpscrRead();
        const CGAffineTransform t = CGAffineTransformScale(CGAffineTransformIdentity, sx, 1);
        const uint32_t after = fpscrRead();
        fpscrWrite(saved);
        uint32_t a, d;
        memcpy(&a, &t.a, sizeof a);
        memcpy(&d, &t.d, sizeof d);
        char name[96];
        snprintf(name, sizeof name, "fp.CGAffineTransformScale:identity,denormal,1.%s", mode->name);
        DPReport(c, name, (during & mode->clear) == mode->set, DPHex(&a, 4),
                 DPJObject(@"sx", DPJHex32(raw), @"a", DPJHex32(a), @"d", DPJHex32(d), @"fpscr", DPJHex32(during),
                           @"after", DPJHex32(after), @"flags", flags(after), nil));
    }
}

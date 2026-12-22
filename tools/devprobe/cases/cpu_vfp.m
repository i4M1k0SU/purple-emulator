// VFP and NEON as the processor computes them, beyond what
// cases/floating_point.m asks: every function of cases/tables/cpu_vfp.py
// (scalar, single and double) and cpu_neon.py (Advanced SIMD) run on pools
// of operands chosen for their edges, under FPSCR's modes, and said by the
// raw bits of each result with the flags it raised; the reciprocal and
// reciprocal square root estimates on tables of their inputs; and which
// bits of FPSCR a write keeps.
//
// What it asks (the survey's C2): which instructions FZ flushes (VABS, VNEG
// and VMOV are no arithmetic and are not to), whether NEON keeps to the
// standard FPSCR value (FZ, DN, round to nearest) whatever FPSCR says; which
// NaN two NaNs give, a multiply-accumulate's product's or its addend's, and
// whether VNEG and VABS of a NaN keep it under DN; VMAX and VMIN of NaNs, of
// +0 and -0, of denormals; VCVT's saturation and its NaN, to integers and to
// fixed point of every width, and half precision with and without AHP;
// VRECPE and VRSQRTE, every input's estimate; NEON's saturating integers and
// QC; and every instruction's cumulative flags.
//
// The pools (cpu.vfp.pools says them): S, 24 singles -- the zeros,
// denormals, the least normal, 1, -1, 1.5, pi, the greatest, the
// infinities, quiet and signalling NaNs of both signs with payloads of
// their own, 2^31, -2^31, 2^32, 0.5, 2^-103 and 2^63 (whose products
// underflow and overflow); T, 14 of them for the operands of a
// multiply-accumulate, with 1 + 2^-23 and 1 - 2^-24, whose product a fused
// operation keeps and a multiply rounds; A, 10 addends; U, S and 20 more
// for conversions -- values next to 2^31 and 2^32, halfway cases, the
// greatest half, halves' least normal and denormal and the tie below it;
// I, integers; H, halves; D, TD, AD and UD the same of doubles.
//
// The modes: FZ0DN0 (FZ and DN clear, to nearest) and FZ1DN1 (both set);
// a rounding instruction (a shape ending in "r") under FZ0DN0.RP, .RM and
// .RZ as well; a half conversion under FZ0DN0.AHP as well. NEON's floating
// point runs under FZ0DN0, FZ1DN1 and FZ0DN0.RZ, which on a processor that
// keeps the standard value answer alike; its integers once. Each run
// clears NZCV, QC and the cumulative flags first and reads FPSCR back
// afterwards.
//
// A line is cpu.vfp.<function>.<mode>, cpu.neon.<function>.<mode> or
// cpu.neon.<function> (integers), cpu.neon.<function>.<table> for an
// estimate, a large one; a function is a step (cpu.vfp.<function>), its
// modes with it, so that an instruction a system does not run costs one
// launch. Its value is {"mode": ..., "fpscr":
// FPSCR as the first operation ran, "tuples": n, "fnv": FNV-1a of "out",
// "out": ...}; "out" an entry an operation separated by spaces, the result
// in hex (a single 8 digits, a double 16, NEON's lanes 8 each joined by
// dots), a colon, and FPSCR afterwards in four hex digits:
// ((fpscr >> 27) << 8) | (fpscr & 0x9f) -- NZCV and QC, then IDC and IXC,
// UFC, OFC, DZC, IOC. A compare's entry is the four digits alone. ok is
// whether FPSCR had the mode asked while the first operation ran. The kind
// is abi.

#import "devprobe.h"
#import "generated_cpu_neon.h"
#import "generated_cpu_vfp.h"

#include <stdlib.h>
#include <string.h>

#include "runner_core.h"

// cpu_integer.m's inputs, for NEON's integers.
size_t dpcpu_int_tuples(void);
void dpcpu_int_frame(size_t i, uint32_t apsrOr, DPGenFrame *f);

#define FZ (1u << 24)
#define DN (1u << 25)
#define AHP (1u << 26)
#define RMODE(m) ((uint32_t)(m) << 22)
// Every mode bit the runs set, and LEN and STRIDE, which none is to have.
#define MODE_BITS (AHP | DN | FZ | RMODE(3) | 0x00370000u)

// ------------------------------------------------------------------ pools

static const uint32_t kS[] = {
    0x00000000, 0x80000000, 0x00000001, 0x00400000, 0x807fffff, 0x00800000, 0x3f800000, 0xbf800000,
    0x3fc00000, 0x40490fdb, 0x7f7fffff, 0xff7fffff, 0x7f800000, 0xff800000, 0x7fc00001, 0xffc00002,
    0x7f800003, 0xff800004, 0x4f000000, 0xcf000000, 0x4f800000, 0x3f000000, 0x0c000000, 0x5f000000,
};
static const uint32_t kT[] = {
    0x00000000, 0x80000000, 0x00000001, 0x00400000, 0x00800000, 0x3f800000, 0xbf800000,
    0x3fc00000, 0x3f800001, 0x3f7fffff, 0x7f7fffff, 0x7f800000, 0x7fc00001, 0x7f800003,
};
static const uint32_t kA[] = {
    0x00000000, 0x80000000, 0x00400000, 0xbf800000, 0x3fc00000,
    0x7f7fffff, 0x7f800000, 0xff800000, 0x7fc00005, 0x7f800006,
};
// S and twenty more: 2^31 - 128, 2^32 - 256, -(1 - 2^-24), 2.5, -2.5,
// -0.5, 2^23 + 1, below -2^31, 65504 (the greatest half), 65520 (a half's
// infinity), 2^-14 and 2^-24 (a half's least normal and denormal), 2^-25
// (the tie below), a half's greatest denormal, 4, 0.25, -4, 2^127, 2^64,
// 2^30.
static const uint32_t kU[] = {
    0x00000000, 0x80000000, 0x00000001, 0x00400000, 0x807fffff, 0x00800000, 0x3f800000, 0xbf800000,
    0x3fc00000, 0x40490fdb, 0x7f7fffff, 0xff7fffff, 0x7f800000, 0xff800000, 0x7fc00001, 0xffc00002,
    0x7f800003, 0xff800004, 0x4f000000, 0xcf000000, 0x4f800000, 0x3f000000, 0x0c000000, 0x5f000000,
    0x4effffff, 0x4f7fffff, 0xbf7fffff, 0x40200000, 0xc0200000, 0xbf000000, 0x4b000001, 0xcf000001,
    0x477fe000, 0x477ff000, 0x38800000, 0x33800000, 0x33000000, 0x387fc000, 0x40800000, 0x3e800000,
    0xc0800000, 0x7f000000, 0x5f800000, 0x4e800000,
};
// The integer edges, 2^24 + 1 and + 3 and 2^24 - 1 (a single's rounding),
// values next to 2^31 and -2^31, and a few more.
static const uint32_t kI[] = {
    0x00000000, 0x00000001, 0x00000002, 0x0000007f, 0x00000080, 0x000000ff, 0x00007fff, 0x00008000,
    0x0000ffff, 0x7fffffff, 0x80000000, 0x80000001, 0xfffffffe, 0xffffffff, 0x0000001f, 0x00000020,
    0x01000001, 0x01000003, 0x00ffffff, 0x7fffffc0, 0x7fffff80, 0x80000080, 0xfffffff0, 0x00010000,
    0xffff0000, 0x40000000, 0x00000003, 0x00000000,
};
static const uint16_t kH[] = {
    0x0000, 0x8000, 0x0001, 0x03ff, 0x0400, 0x3c00, 0xbc00, 0x3e00,
    0x7bff, 0xfbff, 0x7c00, 0xfc00, 0x7e01, 0xfe02, 0x7c03, 0x7fff,
};
static const uint64_t kD[] = {
    0x0000000000000000ull, 0x8000000000000000ull, 0x0000000000000001ull, 0x0008000000000000ull,
    0x800fffffffffffffull, 0x0010000000000000ull, 0x3ff0000000000000ull, 0xbff0000000000000ull,
    0x3ff8000000000000ull, 0x400921fb54442d18ull, 0x7fefffffffffffffull, 0xffefffffffffffffull,
    0x7ff0000000000000ull, 0xfff0000000000000ull, 0x7ff8000000000001ull, 0xfff8000000000002ull,
    0x7ff0000000000003ull, 0xfff0000000000004ull, 0x41e0000000000000ull, 0xc1e0000000000000ull,
    0x41f0000000000000ull, 0x3fe0000000000000ull, 0x2000000000000000ull, 0x5ff0000000000000ull,
};
static const uint64_t kTD[] = {
    0x0000000000000000ull, 0x8000000000000000ull, 0x0000000000000001ull, 0x0008000000000000ull,
    0x0010000000000000ull, 0x3ff0000000000000ull, 0xbff0000000000000ull, 0x3ff0000000000001ull,
    0x3fefffffffffffffull, 0x7fefffffffffffffull, 0x7ff0000000000000ull, 0x7ff8000000000001ull,
    0x7ff0000000000003ull,
};
static const uint64_t kAD[] = {
    0x0000000000000000ull, 0x8000000000000000ull, 0x0008000000000000ull, 0xbff0000000000000ull,
    0x7fefffffffffffffull, 0x7ff0000000000000ull, 0x7ff8000000000005ull, 0x7ff0000000000006ull,
};
// D and twelve more: 2^31 - 1, 2^32 - 1, -0.5, 2.5, -2.5, a single's
// least normal and least denormal, just above it and the tie below it, a
// single's greatest, the one that rounds to a single's infinity, 2^52 + 1.
static const uint64_t kUD[] = {
    0x0000000000000000ull, 0x8000000000000000ull, 0x0000000000000001ull, 0x0008000000000000ull,
    0x800fffffffffffffull, 0x0010000000000000ull, 0x3ff0000000000000ull, 0xbff0000000000000ull,
    0x3ff8000000000000ull, 0x400921fb54442d18ull, 0x7fefffffffffffffull, 0xffefffffffffffffull,
    0x7ff0000000000000ull, 0xfff0000000000000ull, 0x7ff8000000000001ull, 0xfff8000000000002ull,
    0x7ff0000000000003ull, 0xfff0000000000004ull, 0x41e0000000000000ull, 0xc1e0000000000000ull,
    0x41f0000000000000ull, 0x3fe0000000000000ull, 0x2000000000000000ull, 0x5ff0000000000000ull,
    0x41dfffffffc00000ull, 0x41efffffffe00000ull, 0xbfe0000000000000ull, 0x4004000000000000ull,
    0xc004000000000000ull, 0x3810000000000000ull, 0x36a0000000000000ull, 0x36a0000000000001ull,
    0x3690000000000000ull, 0x47efffffe0000000ull, 0x47effffff0000000ull, 0x4330000000000001ull,
};

#define COUNT(a) (sizeof(a) / sizeof((a)[0]))

// ------------------------------------------------------------------ modes

typedef struct {
    const char *name;
    uint32_t set;  // over MODE_BITS cleared
} DPCpuMode;

static const DPCpuMode kFZ0DN0 = {"FZ0DN0", 0};
static const DPCpuMode kFZ1DN1 = {"FZ1DN1", FZ | DN};
static const DPCpuMode kRoundings[] = {{"FZ0DN0.RP", RMODE(1)}, {"FZ0DN0.RM", RMODE(2)}, {"FZ0DN0.RZ", RMODE(3)}};
static const DPCpuMode kAHP = {"FZ0DN0.AHP", AHP};

// ------------------------------------------------------------------ text

static char *hex8(char *o, uint32_t v) {
    for (int i = 7; i >= 0; i--) {
        o[i] = "0123456789abcdef"[v & 15];
        v >>= 4;
    }
    return o + 8;
}

static char *hex4(char *o, uint32_t v) {
    for (int i = 3; i >= 0; i--) {
        o[i] = "0123456789abcdef"[v & 15];
        v >>= 4;
    }
    return o + 4;
}

static char *hex16(char *o, uint64_t v) { return hex8(hex8(o, (uint32_t)(v >> 32)), (uint32_t)v); }

static char *decimal(char *o, uint32_t v) {
    char digits[12];
    int n = 0;
    do {
        digits[n++] = (char)('0' + v % 10);
        v /= 10;
    } while (v);
    while (n) *o++ = digits[--n];
    return o;
}

static char *text(char *o, const char *s) {
    while (*s) *o++ = *s++;
    return o;
}

static uint32_t flags16(uint32_t fpscr) { return ((fpscr >> 27) & 0x1F) << 8 | (fpscr & 0x9F); }

// A run's text: the entries, what FPSCR was as the first ran, and how many.
typedef struct {
    char *out, *o;
    uint32_t firstFpscr;
    uint32_t count;
} DPCpuRun;

static void entryBegin(DPCpuRun *r, const DPGenFrame *f) {
    if (r->count++) *r->o++ = ' ';
    else r->firstFpscr = f->fpscr;
}

static void entryEnd(DPCpuRun *r, const DPGenFrame *f) {
    *r->o++ = ':';
    r->o = hex4(r->o, flags16(f->outFpscr));
}

static void frameFor(DPGenFrame *f, const DPCpuMode *m) {
    memset(f, 0, sizeof *f);
    f->fpscrClear = DP_FPSCR_FLAGS | MODE_BITS;
    f->fpscrSet = m->set;
    for (int i = 0; i < 16; i++) f->d[i] = 0xa5a5a5a5a5a5a5a5ull;
}

static void setS(DPGenFrame *f, int s, uint32_t v) {
    uint64_t *d = &f->d[s / 2];
    const int shift = (s & 1) * 32;
    *d = (*d & ~(0xffffffffull << shift)) | ((uint64_t)v << shift);
}

static uint32_t outS(const DPGenFrame *f, int s) { return (uint32_t)(f->outD[s / 2] >> ((s & 1) * 32)); }

// ------------------------------------------------------------------ scalar

typedef enum { OutS, OutD, OutFlags } DPCpuOut;

static void scalarOne(DPCpuRun *r, const DPGenEntry *e, const DPCpuMode *m, DPGenFrame *f, DPCpuOut out) {
    DPGenCall(e, f);
    entryBegin(r, f);
    if (out == OutFlags) {
        r->o = hex4(r->o, flags16(f->outFpscr));
        return;
    }
    r->o = out == OutS ? hex8(r->o, outS(f, 0)) : hex16(r->o, f->outD[0]);
    entryEnd(r, f);
}

// The shape's inputs, each run once. Returns NO for a shape this does not
// know.
static BOOL runScalar(DPCpuRun *r, const DPGenEntry *e, const char *shape, const DPCpuMode *m) {
    DPGenFrame f;
#define EACH(pool) for (size_t i = 0; i < COUNT(pool); i++)
    if (!strcmp(shape, "b32") || !strcmp(shape, "c32")) {
        EACH(kS) for (size_t j = 0; j < COUNT(kS); j++) {
            frameFor(&f, m);
            setS(&f, 2, kS[i]);
            setS(&f, 4, kS[j]);
            scalarOne(r, e, m, &f, shape[0] == 'c' ? OutFlags : OutS);
        }
    } else if (!strcmp(shape, "t32")) {
        EACH(kT) for (size_t j = 0; j < COUNT(kT); j++) for (size_t k = 0; k < COUNT(kA); k++) {
            frameFor(&f, m);
            setS(&f, 0, kA[k]);
            setS(&f, 2, kT[i]);
            setS(&f, 4, kT[j]);
            scalarOne(r, e, m, &f, OutS);
        }
    } else if (!strcmp(shape, "u32") || !strcmp(shape, "s32") || !strcmp(shape, "h32") ||
               !strcmp(shape, "w32") || !strcmp(shape, "k32")) {
        EACH(kU) {
            frameFor(&f, m);
            setS(&f, 2, kU[i]);
            scalarOne(r, e, m, &f, shape[0] == 'w' ? OutD : shape[0] == 'k' ? OutFlags : OutS);
        }
    } else if (!strcmp(shape, "i32") || !strcmp(shape, "j64")) {
        EACH(kI) {
            frameFor(&f, m);
            setS(&f, 2, kI[i]);
            scalarOne(r, e, m, &f, shape[0] == 'j' ? OutD : OutS);
        }
    } else if (!strcmp(shape, "g32")) {
        // vcvtb reads the low half and vcvtt the high: each input holds two.
        EACH(kH) {
            frameFor(&f, m);
            setS(&f, 2, (uint32_t)kH[i] | (uint32_t)kH[(i + 7) % COUNT(kH)] << 16);
            scalarOne(r, e, m, &f, OutS);
        }
    } else if (!strcmp(shape, "xf32")) {
        EACH(kU) {
            frameFor(&f, m);
            setS(&f, 0, kU[i]);
            scalarOne(r, e, m, &f, OutS);
        }
    } else if (!strcmp(shape, "xi32")) {
        EACH(kI) {
            frameFor(&f, m);
            setS(&f, 0, kI[i]);
            scalarOne(r, e, m, &f, OutS);
        }
    } else if (!strcmp(shape, "b64") || !strcmp(shape, "c64")) {
        EACH(kD) for (size_t j = 0; j < COUNT(kD); j++) {
            frameFor(&f, m);
            f.d[1] = kD[i];
            f.d[2] = kD[j];
            scalarOne(r, e, m, &f, shape[0] == 'c' ? OutFlags : OutD);
        }
    } else if (!strcmp(shape, "t64")) {
        EACH(kTD) for (size_t j = 0; j < COUNT(kTD); j++) for (size_t k = 0; k < COUNT(kAD); k++) {
            frameFor(&f, m);
            f.d[0] = kAD[k];
            f.d[1] = kTD[i];
            f.d[2] = kTD[j];
            scalarOne(r, e, m, &f, OutD);
        }
    } else if (!strcmp(shape, "u64") || !strcmp(shape, "s64") || !strcmp(shape, "n64") ||
               !strcmp(shape, "k64")) {
        EACH(kUD) {
            frameFor(&f, m);
            f.d[1] = kUD[i];
            scalarOne(r, e, m, &f, shape[0] == 'u' ? OutD : shape[0] == 'k' ? OutFlags : OutS);
        }
    } else if (!strcmp(shape, "xf64")) {
        EACH(kUD) {
            frameFor(&f, m);
            f.d[0] = kUD[i];
            scalarOne(r, e, m, &f, OutD);
        }
    } else if (!strcmp(shape, "xi64")) {
        // The fixed-point value is the low word; the high one is to be
        // read as nothing.
        EACH(kI) {
            frameFor(&f, m);
            f.d[0] = 0xa5a5a5a500000000ull | kI[i];
            scalarOne(r, e, m, &f, OutD);
        }
    } else {
        return NO;
    }
#undef EACH
    return YES;
}

// ------------------------------------------------------------------ NEON

static void setQ(DPGenFrame *f, int q, const uint32_t lanes[4]) {
    f->d[2 * q] = (uint64_t)lanes[1] << 32 | lanes[0];
    f->d[2 * q + 1] = (uint64_t)lanes[3] << 32 | lanes[2];
}

static void neonOne(DPCpuRun *r, const DPGenEntry *e, DPGenFrame *f, int lanes) {
    DPGenCall(e, f);
    entryBegin(r, f);
    for (int l = 0; l < lanes; l++) {
        if (l) *r->o++ = '.';
        r->o = hex8(r->o, (uint32_t)(f->outD[l / 2] >> ((l & 1) * 32)));
    }
    entryEnd(r, f);
}

// Four lanes of a pool, from `at`, the last lanes 0 past its end.
static void lanesOf(const uint32_t *pool, size_t count, size_t at, uint32_t out[4]) {
    for (int l = 0; l < 4; l++) out[l] = at + (size_t)l < count ? pool[at + (size_t)l] : 0;
}

static BOOL runNeon(DPCpuRun *r, const DPGenEntry *e, const char *shape, const DPCpuMode *m) {
    DPGenFrame f;
    uint32_t a[4], b[4], acc[4];
    if (!strcmp(shape, "qb") || !strcmp(shape, "qd")) {
        // The pairs of S against S, in order, four (or, pairwise, two) a call.
        const size_t pairs = COUNT(kS) * COUNT(kS);
        const size_t step = shape[1] == 'b' ? 4 : 2;
        for (size_t p = 0; p < pairs; p += step) {
            for (int l = 0; l < 4; l++) {
                const size_t k = p + (size_t)l;
                a[l] = k < pairs ? kS[k / COUNT(kS)] : 0;
                b[l] = k < pairs ? kS[k % COUNT(kS)] : 0;
            }
            frameFor(&f, m);
            if (step == 4) {
                setQ(&f, 1, a);
                setQ(&f, 2, b);
            } else {
                // d2 = {a0, b0} and d4 = {a1, b1}: VPMAX d0, d2, d4 is
                // {max(a0, b0), max(a1, b1)}.
                f.d[2] = (uint64_t)b[0] << 32 | a[0];
                f.d[4] = (uint64_t)b[1] << 32 | a[1];
            }
            neonOne(r, e, &f, step == 4 ? 4 : 2);
        }
    } else if (!strcmp(shape, "qt")) {
        const size_t n = COUNT(kT) * COUNT(kT) * COUNT(kA);
        for (size_t p = 0; p < n; p += 4) {
            for (int l = 0; l < 4; l++) {
                const size_t k = p + (size_t)l;
                a[l] = kT[k / (COUNT(kT) * COUNT(kA))];
                b[l] = kT[(k / COUNT(kA)) % COUNT(kT)];
                acc[l] = kA[k % COUNT(kA)];
            }
            frameFor(&f, m);
            setQ(&f, 0, acc);
            setQ(&f, 1, a);
            setQ(&f, 2, b);
            neonOne(r, e, &f, 4);
        }
    } else if (!strcmp(shape, "qu") || !strcmp(shape, "qn")) {
        for (size_t p = 0; p < COUNT(kU); p += 4) {
            lanesOf(kU, COUNT(kU), p, a);
            frameFor(&f, m);
            setQ(&f, 1, a);
            neonOne(r, e, &f, shape[1] == 'u' ? 4 : 2);
        }
    } else if (!strcmp(shape, "qi")) {
        for (size_t p = 0; p < COUNT(kI); p += 4) {
            lanesOf(kI, COUNT(kI), p, a);
            frameFor(&f, m);
            setQ(&f, 1, a);
            neonOne(r, e, &f, 4);
        }
    } else if (!strcmp(shape, "qh")) {
        for (size_t p = 0; p < COUNT(kH); p += 4) {
            frameFor(&f, m);
            f.d[2] = (uint64_t)kH[p] | (uint64_t)kH[p + 1] << 16 | (uint64_t)kH[p + 2] << 32 | (uint64_t)kH[p + 3] << 48;
            neonOne(r, e, &f, 4);
        }
    } else if (shape[0] == 'z') {
        // Integers: the lanes of cpu_integer.m's inputs.
        for (size_t i = 0; i < dpcpu_int_tuples(); i++) {
            DPGenFrame in;
            dpcpu_int_frame(i, 0, &in);
            const uint32_t *x = in.r;
            const uint32_t q1[4] = {x[1], x[2], x[4], x[5]};
            const uint32_t q2[4] = {x[2], x[1], x[5], x[0]};
            const uint32_t shifts[4] = {x[3], (uint32_t)-(int32_t)x[3], x[3] * 0x01010101u, (x[3] ^ 0x80u) * 0x00010001u};
            const uint32_t q0[4] = {x[0], x[3], x[4], x[5]};
            frameFor(&f, m);
            setQ(&f, 1, q1);
            setQ(&f, 2, shape[1] == 's' ? shifts : q2);
            if (shape[1] == 'a') setQ(&f, 0, q0);
            neonOne(r, e, &f, 4);
        }
    } else {
        return NO;
    }
    return YES;
}

// ------------------------------------------------------------------ the estimates' tables

// The estimates read a single's sign, exponent and the top eight bits of its
// fraction (the rest is passed over: here it is 0x2aaa); a word's top nine
// bits. A table is the inputs of one sign and exponent, or for a word every
// pattern of its top nine bits.
typedef struct {
    const char *name;
    int sign;      // -1 for the U32 forms
    int exponent;
} DPCpuEstimateTable;

static const DPCpuEstimateTable kRecpeTables[] = {
    {"e+0", 0, 0}, {"e+1", 0, 1}, {"e+64", 0, 64}, {"e+126", 0, 126}, {"e+127", 0, 127}, {"e+128", 0, 128},
    {"e+189", 0, 189}, {"e+252", 0, 252}, {"e+253", 0, 253}, {"e+254", 0, 254},
    {"e-0", 1, 0}, {"e-1", 1, 1}, {"e-127", 1, 127}, {"e-253", 1, 253},
};
static const DPCpuEstimateTable kRsqrteTables[] = {
    {"e+0", 0, 0}, {"e+1", 0, 1}, {"e+2", 0, 2}, {"e+125", 0, 125}, {"e+126", 0, 126}, {"e+127", 0, 127},
    {"e+128", 0, 128}, {"e+253", 0, 253}, {"e+254", 0, 254},
};
static const DPCpuEstimateTable kWordTables[] = {{"top9", -1, 0}};

static void runEstimate(DPCpuRun *r, const DPGenEntry *e, const DPCpuEstimateTable *t) {
    const size_t n = t->sign < 0 ? 512 : 256;
    for (size_t p = 0; p < n; p += 4) {
        uint32_t a[4];
        for (int l = 0; l < 4; l++) {
            const uint32_t k = (uint32_t)(p + (size_t)l);
            a[l] = t->sign < 0 ? k << 23 | 0x2aaaaau : (uint32_t)t->sign << 31 | (uint32_t)t->exponent << 23 | k << 15 | 0x2aaau;
        }
        DPGenFrame f;
        frameFor(&f, &kFZ0DN0);
        setQ(&f, 1, a);
        neonOne(r, e, &f, 4);
    }
}

// ------------------------------------------------------------------ the case

typedef enum { JobScalar, JobNeon, JobEstimate } DPCpuJobKind;

typedef struct {
    const DPGenEntry *e;
    DPCpuJobKind kind;
    char shape[8];
    const DPCpuMode *mode;               // NULL: NEON's integers, said without a mode
    const DPCpuEstimateTable *table;
    BOOL first;                          // the function's first: its step begins here
} DPCpuJob;

static DPCpuJob *gJobs;
static size_t gJobCount;

static void addJob(const DPGenEntry *e, DPCpuJobKind kind, const char *shape, const DPCpuMode *mode,
                   const DPCpuEstimateTable *table) {
    DPCpuJob *j = &gJobs[gJobCount];
    j->first = gJobCount == 0 || gJobs[gJobCount - 1].e != e;
    gJobCount++;
    j->e = e;
    j->kind = kind;
    snprintf(j->shape, sizeof j->shape, "%s", shape);
    j->mode = mode;
    j->table = table;
}

// A function's shape: its name up to the first "_", less a final "r", which
// says it rounds.
static BOOL shapeOf(const char *name, char *shape, size_t size, BOOL *rounds) {
    const char *u = strchr(name, '_');
    size_t n = u ? (size_t)(u - name) : 0;
    if (!n || n >= size) return NO;
    memcpy(shape, name, n);
    shape[n] = 0;
    *rounds = shape[n - 1] == 'r';
    if (*rounds) shape[n - 1] = 0;
    return YES;
}

static void makeJobs(void) {
    if (gJobs) return;
    gJobs = calloc((dpgen_cpu_vfp_count + dpgen_cpu_neon_count) * 8 + 64, sizeof *gJobs);
    for (uint32_t i = 0; i < dpgen_cpu_vfp_count; i++) {
        const DPGenEntry *e = &dpgen_cpu_vfp_table[i];
        char shape[8];
        BOOL rounds;
        if ((e->flags >> DPGenFrameShift) != DPGenFrameVFP || !shapeOf(e->name, shape, sizeof shape, &rounds)) continue;
        addJob(e, JobScalar, shape, &kFZ0DN0, NULL);
        addJob(e, JobScalar, shape, &kFZ1DN1, NULL);
        if (rounds)
            for (size_t m = 0; m < COUNT(kRoundings); m++) addJob(e, JobScalar, shape, &kRoundings[m], NULL);
        if (!strcmp(shape, "h32") || !strcmp(shape, "g32")) addJob(e, JobScalar, shape, &kAHP, NULL);
    }
    for (uint32_t i = 0; i < dpgen_cpu_neon_count; i++) {
        const DPGenEntry *e = &dpgen_cpu_neon_table[i];
        char shape[8];
        BOOL rounds;
        if (!shapeOf(e->name, shape, sizeof shape, &rounds)) continue;
        if (!strcmp(shape, "e")) {
            const BOOL word = strstr(e->name, "u32") != NULL;
            const BOOL rsqrt = strstr(e->name, "vrsqrte") != NULL;
            const DPCpuEstimateTable *tables = word ? kWordTables : rsqrt ? kRsqrteTables : kRecpeTables;
            const size_t n = word ? COUNT(kWordTables) : rsqrt ? COUNT(kRsqrteTables) : COUNT(kRecpeTables);
            for (size_t t = 0; t < n; t++) addJob(e, JobEstimate, shape, &kFZ0DN0, &tables[t]);
        } else if (shape[0] == 'z') {
            addJob(e, JobNeon, shape, NULL, NULL);
        } else {
            addJob(e, JobNeon, shape, &kFZ0DN0, NULL);
            addJob(e, JobNeon, shape, &kFZ1DN1, NULL);
            addJob(e, JobNeon, shape, &kRoundings[2], NULL);
        }
    }
}

static NSString *poolJSON(const uint32_t *p, size_t n) {
    char *buf = malloc(n * 9 + 1), *o = buf;
    for (size_t i = 0; i < n; i++) {
        if (i) *o++ = ' ';
        o = hex8(o, p[i]);
    }
    *o = 0;
    NSString *s = DPJCStr(buf);
    free(buf);
    return s;
}

static NSString *poolJSON64(const uint64_t *p, size_t n) {
    char *buf = malloc(n * 17 + 1), *o = buf;
    for (size_t i = 0; i < n; i++) {
        if (i) *o++ = ' ';
        o = hex16(o, p[i]);
    }
    *o = 0;
    NSString *s = DPJCStr(buf);
    free(buf);
    return s;
}

static NSString *runJSON(const DPCpuRun *r, const char *mode) {
    const size_t length = (size_t)(r->o - r->out);
    char *json = malloc(length + 160);
    char *o = text(json, "{\"mode\":\"");
    o = text(o, mode);
    o = text(o, "\",\"fpscr\":\"0x");
    o = hex8(o, r->firstFpscr);
    o = text(o, "\",\"tuples\":");
    o = decimal(o, r->count);
    o = text(o, ",\"fnv\":\"0x");
    o = hex16(o, dp_fnv1a64(r->out, length));
    o = text(o, "\",\"out\":\"");
    memcpy(o, r->out, length);
    o += length;
    o = text(o, "\"}");
    NSString *s = [[NSString alloc] initWithBytes:json length:(NSUInteger)(o - json) encoding:NSASCIIStringEncoding];
    free(json);
    return s;
}

DP_CASE(cpu_vfp, abi) {
    makeJobs();
    {
        uint32_t h[COUNT(kH)];
        for (size_t i = 0; i < COUNT(kH); i++) h[i] = kH[i];
        DPReportLarge(c, "cpu.vfp.pools", YES, nil,
                      DPJObject(@"S", poolJSON(kS, COUNT(kS)), @"T", poolJSON(kT, COUNT(kT)),
                                @"A", poolJSON(kA, COUNT(kA)), @"U", poolJSON(kU, COUNT(kU)),
                                @"I", poolJSON(kI, COUNT(kI)), @"H", poolJSON(h, COUNT(h)),
                                @"D", poolJSON64(kD, COUNT(kD)), @"TD", poolJSON64(kTD, COUNT(kTD)),
                                @"AD", poolJSON64(kAD, COUNT(kAD)), @"UD", poolJSON64(kUD, COUNT(kUD)), nil));
    }
    // A function is a step, its modes (or tables) and all: an instruction a
    // system cannot run costs one launch, not one for each mode.
    static BOOL runs;
    DPChunks(c, gJobCount, 4, ^(NSUInteger i) {
        const DPCpuJob *j = &gJobs[i];
        char name[160];
        const char *group = j->kind == JobScalar ? "vfp" : "neon";
        if (j->first) {
            snprintf(name, sizeof name, "cpu.%s.%s", group, j->e->name);
            runs = DPStep(c, name);
        }
        if (!runs) return;
        if (j->kind == JobEstimate)
            snprintf(name, sizeof name, "cpu.%s.%s.%s", group, j->e->name, j->table->name);
        else if (j->mode)
            snprintf(name, sizeof name, "cpu.%s.%s.%s", group, j->e->name, j->mode->name);
        else
            snprintf(name, sizeof name, "cpu.%s.%s", group, j->e->name);
        DPCpuRun r;
        memset(&r, 0, sizeof r);
        r.out = r.o = malloc(64 * 1024);
        BOOL known = YES;
        if (j->kind == JobScalar) known = runScalar(&r, j->e, j->shape, j->mode);
        else if (j->kind == JobNeon) known = runNeon(&r, j->e, j->shape, j->mode ? j->mode : &kFZ0DN0);
        else runEstimate(&r, j->e, j->table);
        if (!known) {
            DPSkip(c, name, "a shape this case does not know");
        } else {
            const DPCpuMode *m = j->mode ? j->mode : &kFZ0DN0;
            DPReportLarge(c, name, (r.firstFpscr & MODE_BITS) == m->set, nil,
                          runJSON(&r, j->mode ? j->mode->name : "FZ0DN0"));
        }
        free(r.out);
    });
}

// ------------------------------------------------------------------ FPSCR's bits

// Which bits a write of FPSCR keeps: each value written and read back with
// nothing between, FPSCR put back at once (no arithmetic runs with LEN or a
// trap enabled). The fields: LEN, STRIDE, the trap enables (IDE, IXE, UFE,
// OFE, DZE, IOE), AHP, QC, the reserved bits 5-6, 13-14 and 19, NZCV, the
// cumulative flags, and the mode (DN, FZ, RMode). The read back is compared
// with what was written; the mode bits FPSCR had before are put back by the
// function.
DP_CASE(cpu_vfp_fpscr, abi) {
    static const uint32_t values[] = {0xffffffff, 0x00000000, 0x00070000, 0x00030000, 0x00300000, 0x00009f00,
                                      0x04000000, 0x08000000, 0x00000060, 0x00006000, 0x00080000, 0xf0000000,
                                      0x0000009f, 0x03c00000};
    const DPGenEntry *e = DPGenFind(dpgen_cpu_vfp_table, dpgen_cpu_vfp_count, "fpscr_write_read");
    if (!e) {
        DPSkip(c, "cpu.vfp.fpscr", "not in the table");
        return;
    }
    if (!DPStep(c, "cpu.vfp.fpscr")) return;
    for (size_t i = 0; i < COUNT(values); i++) {
        uint32_t word = values[i];
        ((void (*)(void *))DPGenFunction(e))(&word);
        char name[64];
        snprintf(name, sizeof name, "cpu.vfp.fpscr.write:0x%08x", values[i]);
        DPReport(c, name, YES, DPHex(&word, 4),
                 DPJObject(@"wrote", DPJHex32(values[i]), @"read", DPJHex32(word),
                           @"kept", DPJHex32(word & values[i]), nil));
    }
}

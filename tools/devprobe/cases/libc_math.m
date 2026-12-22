// libm to the last bit (O8): each function of a representative set, double
// and float, on one table of inputs -- the edges (zeros, denormals, the
// largest, infinities, a NaN, pi/2, 1e22, where exp overflows) and values a
// fixed generator makes -- each result as its bits. The rounding functions
// are asked under each of FPSCR's four rounding modes as well.
//
// Every function runs under FPSCR as the process has it ("launch") and with
// FZ and DN clear ("FZ0DN0"), the mode written just before the call and put
// back after it. A line is libc.math.<function>.<mode>, said with
// DPReportLarge: {"results": [bits, ...]} in the order of the inputs, which
// libc.math.inputs.<double|float|pairs> gives once. A function is a turn of
// the main queue (DPChunks).

#import <Foundation/Foundation.h>
#include <math.h>
#include <string.h>

#import "devprobe.h"

#define DP_FZ (1u << 24)
#define DP_DN (1u << 25)
#define DP_RMODE_SHIFT 22

enum { kEdgeDoubles = 28, kMadeDoubles = 64, kDoubles = kEdgeDoubles + kMadeDoubles };
enum { kEdgePairs = 24, kMadePairs = 40, kPairs = kEdgePairs + kMadePairs };

static const uint64_t kEdges[kEdgeDoubles] = {
    0x0000000000000000ULL, 0x8000000000000000ULL, 0x0000000000000001ULL, 0x000fffffffffffffULL,
    0x0010000000000000ULL, 0x3ff0000000000000ULL, 0xbff0000000000000ULL, 0x3fe0000000000000ULL,
    0x4000000000000000ULL, 0x3ff921fb54442d18ULL, 0x400921fb54442d18ULL, 0x444b1ae4d6e2ef50ULL,
    0x40862e42fefa39efULL, 0x40862e42fefa39f0ULL, 0xc0874910d52d3051ULL, 0x7fefffffffffffffULL,
    0x7ff0000000000000ULL, 0xfff0000000000000ULL, 0x7ff8000000000000ULL, 0x3fb999999999999aULL,
    0x4024000000000000ULL, 0x4059000000000000ULL, 0x3e45798ee2308c3aULL, 0xbfe0000000000000ULL,
    0x7e37e43c8800759cULL, 0x3fefffffffffffffULL, 0x3ff0000000000001ULL, 0x41dfffffffc00000ULL,
};

// A fixed generator: a 64-bit LCG, its high bits the mantissa and a few of
// them a sign and an exponent between -8 and 8.
static uint64_t nextState(uint64_t *s) {
    *s = *s * 6364136223846793005ULL + 1442695040888963407ULL;
    return *s;
}

static uint64_t madeDouble(uint64_t *s) {
    const uint64_t r = nextState(s);
    const uint64_t sign = (r >> 63) & 1;
    const int exponent = (int)((r >> 52) % 17) - 8;
    const uint64_t mantissa = nextState(s) >> 12;
    return (sign << 63) | ((uint64_t)(1023 + exponent) << 52) | mantissa;
}

typedef struct {
    uint64_t doubles[kDoubles];
    uint32_t floats[kDoubles];
    uint64_t pairs[kPairs][2];
    uint32_t floatPairs[kPairs][2];
    double third;  // fma's third operand, made once
} DPMathInputs;

static uint32_t toFloatBits(uint64_t d) {
    // The single nearest the double, rounded by the processor's mode of the
    // moment; the table is made once, before any mode is changed.
    double v;
    memcpy(&v, &d, sizeof v);
    const float f = (float)v;
    uint32_t b;
    memcpy(&b, &f, sizeof b);
    return b;
}

static void makeInputs(DPMathInputs *in) {
    uint64_t s = 0x0123456789abcdefULL;
    for (int i = 0; i < kEdgeDoubles; i++) in->doubles[i] = kEdges[i];
    for (int i = 0; i < kMadeDoubles; i++) in->doubles[kEdgeDoubles + i] = madeDouble(&s);
    for (int i = 0; i < kDoubles; i++) in->floats[i] = toFloatBits(in->doubles[i]);
    // The floats' own edges where the doubles' are out of their range.
    in->floats[2] = 0x00000001;
    in->floats[3] = 0x007fffff;
    in->floats[4] = 0x00800000;
    in->floats[12] = 0x42b17218;
    in->floats[13] = 0x42b17219;
    in->floats[14] = 0xc2cff1b5;
    in->floats[15] = 0x7f7fffff;
    static const uint64_t edgePairs[kEdgePairs][2] = {
        {0x3ff0000000000000ULL, 0x0000000000000000ULL}, {0x0000000000000000ULL, 0x0000000000000000ULL},
        {0x8000000000000000ULL, 0x0000000000000000ULL}, {0x0000000000000000ULL, 0x8000000000000000ULL},
        {0x8000000000000000ULL, 0x8000000000000000ULL}, {0x3ff0000000000000ULL, 0xbff0000000000000ULL},
        {0xbff0000000000000ULL, 0xbff0000000000000ULL}, {0x7ff0000000000000ULL, 0x7ff0000000000000ULL},
        {0xfff0000000000000ULL, 0x7ff0000000000000ULL}, {0x7ff8000000000000ULL, 0x3ff0000000000000ULL},
        {0x3ff0000000000000ULL, 0x7ff8000000000000ULL}, {0xbff0000000000000ULL, 0x7ff0000000000000ULL},
        {0x4000000000000000ULL, 0x408f400000000000ULL}, {0x4000000000000000ULL, 0xc08f400000000000ULL},
        {0xc000000000000000ULL, 0x3fe0000000000000ULL}, {0xc000000000000000ULL, 0x4008000000000000ULL},
        {0x0000000000000001ULL, 0x3fe0000000000000ULL}, {0x7fefffffffffffffULL, 0x4000000000000000ULL},
        {0x444b1ae4d6e2ef50ULL, 0x400921fb54442d18ULL}, {0x4024000000000000ULL, 0x4008000000000000ULL},
        {0xc024000000000000ULL, 0x4008000000000000ULL}, {0x3ff8000000000000ULL, 0x3fe0000000000000ULL},
        {0x0010000000000000ULL, 0x0010000000000000ULL}, {0x3fefffffffffffffULL, 0x43e0000000000000ULL},
    };
    for (int i = 0; i < kEdgePairs; i++) {
        in->pairs[i][0] = edgePairs[i][0];
        in->pairs[i][1] = edgePairs[i][1];
    }
    for (int i = 0; i < kMadePairs; i++) {
        in->pairs[kEdgePairs + i][0] = madeDouble(&s);
        in->pairs[kEdgePairs + i][1] = madeDouble(&s);
    }
    for (int i = 0; i < kPairs; i++) {
        in->floatPairs[i][0] = toFloatBits(in->pairs[i][0]);
        in->floatPairs[i][1] = toFloatBits(in->pairs[i][1]);
    }
    in->third = 0.1;
}

typedef enum { DPUnaryD, DPUnaryF, DPBinaryD, DPBinaryF, DPFmaD, DPFmaF, DPFrexpD, DPFrexpF, DPModfD, DPModfF,
               DPLdexpD, DPLdexpF, DPLongD, DPLongLongD } DPMathShape;

typedef struct {
    const char *name;
    DPMathShape shape;
    void *fn;
} DPMathFunction;

#define U(f) {#f, DPUnaryD, (void *)(double (*)(double))f}
#define UF(f) {#f, DPUnaryF, (void *)(float (*)(float))f}
#define B(f) {#f, DPBinaryD, (void *)(double (*)(double, double))f}
#define BF(f) {#f, DPBinaryF, (void *)(float (*)(float, float))f}

static const DPMathFunction kFunctions[] = {
    U(sin),   U(cos),     U(tan),    U(asin),   U(acos),    U(atan),     U(sinh),    U(cosh),     U(tanh),
    U(asinh), U(acosh),   U(atanh),  U(exp),    U(exp2),    U(expm1),    U(log),     U(log2),     U(log10),
    U(log1p), U(cbrt),    U(sqrt),   U(erf),    U(erfc),    U(tgamma),   U(lgamma),  U(floor),    U(ceil),
    U(trunc), U(round),   U(rint),   U(nearbyint), U(logb),
    UF(sinf), UF(cosf),   UF(tanf),  UF(asinf), UF(acosf),  UF(atanf),   UF(sinhf),  UF(coshf),   UF(tanhf),
    UF(expf), UF(exp2f),  UF(expm1f), UF(logf), UF(log2f),  UF(log10f),  UF(log1pf), UF(cbrtf),   UF(sqrtf),
    UF(floorf), UF(roundf), UF(rintf),
    B(atan2), B(pow),     B(hypot),  B(fmod),   B(remainder), B(fmin),   B(fmax),    B(copysign), B(nextafter),
    BF(atan2f), BF(powf), BF(hypotf), BF(fmodf), BF(remainderf),
    {"fma", DPFmaD, (void *)(double (*)(double, double, double))fma},
    {"fmaf", DPFmaF, (void *)(float (*)(float, float, float))fmaf},
    {"frexp", DPFrexpD, (void *)(double (*)(double, int *))frexp},
    {"frexpf", DPFrexpF, (void *)(float (*)(float, int *))frexpf},
    {"modf", DPModfD, (void *)(double (*)(double, double *))modf},
    {"modff", DPModfF, (void *)(float (*)(float, float *))modff},
    {"ldexp", DPLdexpD, (void *)(double (*)(double, int))ldexp},
    {"ldexpf", DPLdexpF, (void *)(float (*)(float, int))ldexpf},
    {"lround", DPLongD, (void *)(long (*)(double))lround},
    {"lrint", DPLongD, (void *)(long (*)(double))lrint},
    {"llround", DPLongLongD, (void *)(long long (*)(double))llround},
    {"llrint", DPLongLongD, (void *)(long long (*)(double))llrint},
};

static double dbits(uint64_t b) {
    double d;
    memcpy(&d, &b, sizeof d);
    return d;
}

static float fbits(uint32_t b) {
    float f;
    memcpy(&f, &b, sizeof f);
    return f;
}

static NSString *hexd(double d) {
    uint64_t b;
    memcpy(&b, &d, sizeof b);
    return [NSString stringWithFormat:@"\"%016llx\"", b];
}

static NSString *hexf(float f) {
    uint32_t b;
    memcpy(&b, &f, sizeof b);
    return [NSString stringWithFormat:@"\"%08x\"", b];
}

// The results of one function on its inputs under one FPSCR. The mode is
// written right before each call and FPSCR put back right after, so nothing
// of the case's own runs under it.
static NSArray *results(const DPMathFunction *f, const DPMathInputs *in, BOOL fixed, uint32_t modeBits) {
    NSMutableArray *out = [NSMutableArray array];
    const BOOL pairs = f->shape == DPBinaryD || f->shape == DPBinaryF || f->shape == DPFmaD || f->shape == DPFmaF;
    const int n = pairs ? kPairs : kDoubles;
    for (int i = 0; i < n; i++) {
        const double x = dbits(in->doubles[i % kDoubles]);
        const float xf = fbits(in->floats[i % kDoubles]);
        const double a = dbits(in->pairs[i % kPairs][0]), b = dbits(in->pairs[i % kPairs][1]);
        const float af = fbits(in->floatPairs[i % kPairs][0]), bf = fbits(in->floatPairs[i % kPairs][1]);
        const int exponents[] = {0, 1, -1, 1023, -1074, 2000, -2000, 52};
        const int k = exponents[i % 8];
        const uint32_t saved = dp_fp_control();
        if (fixed) dp_set_fp_control((saved & ~(DP_FZ | DP_DN | DP_FPSCR_FLAGS)) | modeBits);
        double rd = 0, rd2 = 0;
        float rf = 0, rf2 = 0;
        int ri = 0;
        long rl = 0;
        long long rll = 0;
        switch (f->shape) {
        case DPUnaryD: rd = ((double (*)(double))f->fn)(x); break;
        case DPUnaryF: rf = ((float (*)(float))f->fn)(xf); break;
        case DPBinaryD: rd = ((double (*)(double, double))f->fn)(a, b); break;
        case DPBinaryF: rf = ((float (*)(float, float))f->fn)(af, bf); break;
        case DPFmaD: rd = ((double (*)(double, double, double))f->fn)(a, b, in->third); break;
        case DPFmaF: rf = ((float (*)(float, float, float))f->fn)(af, bf, (float)in->third); break;
        case DPFrexpD: rd = ((double (*)(double, int *))f->fn)(x, &ri); break;
        case DPFrexpF: rf = ((float (*)(float, int *))f->fn)(xf, &ri); break;
        case DPModfD: rd = ((double (*)(double, double *))f->fn)(x, &rd2); break;
        case DPModfF: rf = ((float (*)(float, float *))f->fn)(xf, &rf2); break;
        case DPLdexpD: rd = ((double (*)(double, int))f->fn)(x, k); break;
        case DPLdexpF: rf = ((float (*)(float, int))f->fn)(xf, k); break;
        case DPLongD: rl = ((long (*)(double))f->fn)(x); break;
        case DPLongLongD: rll = ((long long (*)(double))f->fn)(x); break;
        }
        dp_set_fp_control(saved);
        switch (f->shape) {
        case DPUnaryD: case DPBinaryD: case DPFmaD: case DPLdexpD: [out addObject:hexd(rd)]; break;
        case DPUnaryF: case DPBinaryF: case DPFmaF: case DPLdexpF: [out addObject:hexf(rf)]; break;
        case DPFrexpD: [out addObject:DPJArray(@[ hexd(rd), DPJInt(ri) ])]; break;
        case DPFrexpF: [out addObject:DPJArray(@[ hexf(rf), DPJInt(ri) ])]; break;
        case DPModfD: [out addObject:DPJArray(@[ hexd(rd), hexd(rd2) ])]; break;
        case DPModfF: [out addObject:DPJArray(@[ hexf(rf), hexf(rf2) ])]; break;
        case DPLongD: [out addObject:DPJInt(rl)]; break;
        case DPLongLongD: [out addObject:DPJInt(rll)]; break;
        }
    }
    return out;
}

DP_CASE(libc_math, behaviour) {
    DPMathInputs *in = calloc(1, sizeof *in);
    makeInputs(in);
    NSMutableArray *ds = [NSMutableArray array], *fs = [NSMutableArray array], *ps = [NSMutableArray array];
    for (int i = 0; i < kDoubles; i++) {
        [ds addObject:hexd(dbits(in->doubles[i]))];
        [fs addObject:hexf(fbits(in->floats[i]))];
    }
    for (int i = 0; i < kPairs; i++)
        [ps addObject:DPJArray(@[ hexd(dbits(in->pairs[i][0])), hexd(dbits(in->pairs[i][1])) ])];
    DPReportLarge(c, "libc.math.inputs.double", YES, nil, DPJObject(@"inputs", DPJArray(ds), nil));
    DPReportLarge(c, "libc.math.inputs.float", YES, nil, DPJObject(@"inputs", DPJArray(fs), nil));
    DPReportLarge(c, "libc.math.inputs.pairs", YES, nil,
                  DPJObject(@"inputs", DPJArray(ps), @"fmaThird", hexd(in->third),
                            @"ldexpExponents", @"[0,1,-1,1023,-1074,2000,-2000,52]", nil));
    const NSUInteger count = sizeof kFunctions / sizeof kFunctions[0];
    DPChunks(c, count + 1, 1, ^(NSUInteger i) {
        if (i == count) {
            free(in);
            return;
        }
        const DPMathFunction *f = &kFunctions[i];
        char name[64];
        snprintf(name, sizeof name, "libc.math.%s.launch", f->name);
        DPReportLarge(c, name, YES, nil, DPJObject(@"results", DPJArray(results(f, in, NO, 0)), nil));
        snprintf(name, sizeof name, "libc.math.%s.FZ0DN0", f->name);
        DPReportLarge(c, name, YES, nil, DPJObject(@"results", DPJArray(results(f, in, YES, 0)), nil));
    });
}

// The rounding functions under each rounding mode, FZ and DN as the process
// has them.
DP_CASE(libc_math_rounding, behaviour) {
    static const uint64_t values[] = {
        0x3fe0000000000000ULL, 0x3ff8000000000000ULL, 0x4004000000000000ULL, 0xbfe0000000000000ULL,
        0xbff8000000000000ULL, 0x4003ffffffffffffULL, 0x430c6bf526340001ULL, 0x41dfffffffe00000ULL,
        0x41e0000000000000ULL, 0xc1e0000000100000ULL, 0x43e0000000000000ULL, 0x7ff8000000000000ULL,
        0x7ff0000000000000ULL, 0x8000000000000000ULL, 0x3fdfffffffffffffULL, 0x4330000000000001ULL,
    };
    static const char *const modes[] = {"RN", "RP", "RM", "RZ"};
    static const struct {
        const char *name;
        int kind;  // 0 double, 1 long, 2 long long
        void *fn;
    } fns[] = {
        {"rint", 0, (void *)(double (*)(double))rint},
        {"nearbyint", 0, (void *)(double (*)(double))nearbyint},
        {"lrint", 1, (void *)(long (*)(double))lrint},
        {"llrint", 2, (void *)(long long (*)(double))llrint},
        {"round", 0, (void *)(double (*)(double))round},
        {"lround", 1, (void *)(long (*)(double))lround},
    };
    for (size_t f = 0; f < sizeof fns / sizeof fns[0]; f++) {
        NSMutableArray *byMode = [NSMutableArray array];
        for (int m = 0; m < 4; m++) {
            NSMutableArray *out = [NSMutableArray array];
            for (size_t v = 0; v < sizeof values / sizeof values[0]; v++) {
                const double x = dbits(values[v]);
                const uint32_t saved = dp_fp_control();
                dp_set_fp_control((saved & ~((3u << DP_RMODE_SHIFT) | DP_FPSCR_FLAGS)) |
                                  ((uint32_t)m << DP_RMODE_SHIFT));
                double rd = 0;
                long rl = 0;
                long long rll = 0;
                if (fns[f].kind == 0) rd = ((double (*)(double))fns[f].fn)(x);
                else if (fns[f].kind == 1) rl = ((long (*)(double))fns[f].fn)(x);
                else rll = ((long long (*)(double))fns[f].fn)(x);
                const uint32_t after = dp_fp_control();
                dp_set_fp_control(saved);
                [out addObject:DPJArray(@[ fns[f].kind == 0 ? hexd(rd) : DPJInt(fns[f].kind == 1 ? rl : rll),
                                           DPJHex32(after & 0x9f) ])];
            }
            [byMode addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(modes[m]), DPJArray(out)]];
        }
        char name[64];
        snprintf(name, sizeof name, "libc.math.rounding.%s", fns[f].name);
        DPReport(c, name, YES, nil, [NSString stringWithFormat:@"{%@}", [byMode componentsJoinedByString:@","]]);
    }
}

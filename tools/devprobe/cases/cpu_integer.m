// The integer instructions as the processor computes them: every function
// of cases/tables/cpu_alu.py (one result) and cpu_long.py (two), ARM and
// Thumb, run on the same 320 inputs, and the instructions of
// cpu_special.py -- MRS and MSR, the reads of PC, the changes of
// instruction set -- each on its own.
//
// The inputs (one line, cpu.alu.inputs, says them all): r1 and r2 each of
// sixteen edges -- 0, 1, 2, 0x7f, 0x80, 0xff, 0x7fff, 0x8000, 0xffff,
// INT_MAX, INT_MIN, INT_MIN + 1, -2, -1, 31 and 32 -- against each other,
// 256 pairs, and 64 more of a fixed seed (half of them made of bytes that
// are edges of their own, for the parallel instructions' lanes); r3 a shift
// amount (0, 1, 31, 32, 33, 255, 256 and their like); r4, r5 and r0 more of
// the edges or the seed. APSR comes in with NZCV the input's number's low
// four bits, GE of its own and Q clear -- Purple Emulator keeps no Q, so a
// Q set coming in would make every line differ for that alone; the
// instructions that set Q are run a second time with Q set coming in
// (".Q1"), to see it kept.
//
// A line is cpu.alu.<function> (or cpu.long.<function>), a large one
// (DPReportLarge), each function a step: an instruction a system cannot run
// costs its own line and no other. Its value is {"tuples": 320, "fnv": FNV-1a
// of "out", "out": ...}, "out" an entry an input separated by spaces:
// r0 in hex, a dot, and three hex digits of APSR, NZCVQ in the first nine
// bits' top five and GE in the last four (((apsr >> 27) << 4) | GE) -- for a
// long multiply r5 (the high word), a colon and r0 first. The kind is abi:
// these are defined instructions, every ARMv7 processor's answer the same.

#import "devprobe.h"
#import "generated_cpu_alu.h"
#import "generated_cpu_long.h"
#import "generated_cpu_special.h"

#include <stdlib.h>
#include <string.h>

#include "runner_core.h"

// ------------------------------------------------------------------ the inputs

enum { kEdgeCount = 16, kSeeded = 64, kTupleCount = kEdgeCount * kEdgeCount + kSeeded };

static const uint32_t kEdges[kEdgeCount] = {
    0x00000000, 0x00000001, 0x00000002, 0x0000007f, 0x00000080, 0x000000ff, 0x00007fff, 0x00008000,
    0x0000ffff, 0x7fffffff, 0x80000000, 0x80000001, 0xfffffffe, 0xffffffff, 0x0000001f, 0x00000020,
};

// Shift amounts: a register shift reads the bottom byte, so 256 is 0 and
// 257 is 1.
static const uint32_t kShifts[] = {0, 1, 2, 7, 8, 15, 16, 31, 32, 33, 63, 64, 128, 255, 256, 257,
                                   0xffffff01, 0x80000020, 0xffffffff};

typedef struct {
    uint32_t r[6];  // r0-r5
    uint32_t apsr;
} DPCpuInput;

static DPCpuInput gInputs[kTupleCount];
static BOOL gInputsMade;

static uint32_t lcg(uint32_t *s) {
    *s = *s * 1664525u + 1013904223u;
    return *s;
}

static uint32_t seeded(uint32_t *s) {
    const uint32_t hi = lcg(s) >> 16;
    return hi << 16 | (lcg(s) >> 16);
}

// Four bytes, each an edge of a byte's or one of the seed's.
static uint32_t seededLanes(uint32_t *s) {
    static const uint8_t bytes[] = {0x00, 0x01, 0x7f, 0x80, 0x81, 0xfe, 0xff};
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        const uint32_t pick = lcg(s) >> 24;
        const uint32_t b = pick < 7 * 32 ? bytes[pick % 7] : (lcg(s) >> 24);
        v |= b << (8 * i);
    }
    return v;
}

static void makeInputs(void) {
    if (gInputsMade) return;
    uint32_t s = 0x12345678;
    for (uint32_t i = 0; i < kTupleCount; i++) {
        DPCpuInput *in = &gInputs[i];
        if (i < kEdgeCount * kEdgeCount) {
            in->r[1] = kEdges[i / kEdgeCount];
            in->r[2] = kEdges[i % kEdgeCount];
            in->r[0] = kEdges[(i * 11 + 5) % kEdgeCount];
            in->r[4] = kEdges[(i * 7 + 3) % kEdgeCount];
            in->r[5] = kEdges[(i * 5 + 1) % kEdgeCount];
        } else {
            const BOOL lanes = (i & 1) != 0;
            in->r[1] = lanes ? seededLanes(&s) : seeded(&s);
            in->r[2] = lanes ? seededLanes(&s) : seeded(&s);
            in->r[0] = seeded(&s);
            in->r[4] = lanes ? seededLanes(&s) : seeded(&s);
            in->r[5] = seeded(&s);
        }
        in->r[3] = kShifts[i % (sizeof kShifts / sizeof kShifts[0])];
        in->apsr = (i & 0xFu) << 28 | ((i * 7 + (i >> 4)) & 0xFu) << 16;
    }
    gInputsMade = YES;
}

size_t dpcpu_int_tuples(void) {
    makeInputs();
    return kTupleCount;
}

// The frame of input i: r0-r5 and APSR as it says, r6-r12 marks of their
// own (a function that wrote one would show in no line, but they are not
// left to chance), Q clear unless `apsrOr` sets it.
void dpcpu_int_frame(size_t i, uint32_t apsrOr, DPGenFrame *f) {
    makeInputs();
    memset(f, 0, sizeof *f);
    for (int k = 0; k < 6; k++) f->r[k] = gInputs[i].r[k];
    for (int k = 6; k < 13; k++) f->r[k] = 0x60606060u + (uint32_t)k * 0x01010101u;
    f->apsr = gInputs[i].apsr | apsrOr;
}

// ------------------------------------------------------------------ text

static char *hex8(char *o, uint32_t v) {
    for (int i = 7; i >= 0; i--) {
        o[i] = "0123456789abcdef"[v & 15];
        v >>= 4;
    }
    return o + 8;
}

static char *hex16(char *o, uint64_t v) {
    o = hex8(o, (uint32_t)(v >> 32));
    return hex8(o, (uint32_t)v);
}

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

// APSR's NZCVQ and GE in three hex digits.
static uint32_t apsrBits(uint32_t apsr) { return ((apsr >> 27) & 0x1F) << 4 | ((apsr >> 16) & 0xF); }

static char *hex3(char *o, uint32_t v) {
    for (int i = 2; i >= 0; i--) {
        o[i] = "0123456789abcdef"[v & 15];
        v >>= 4;
    }
    return o + 3;
}

enum { DPCpuOutR0 = 0, DPCpuOutLong = 1 };
// The most an input's entry takes, and the separator.
enum { kEntryMax = 8 + 1 + 8 + 1 + 3 + 1 };

// e run on every input, its entries written to `out` (kTupleCount *
// kEntryMax bytes at least); returns their length. Plain C: the build of
// traps runs it as a trap's body.
size_t dpcpu_int_sweep(const DPGenEntry *e, int shape, uint32_t apsrOr, char *out) {
    char *o = out;
    for (size_t i = 0; i < dpcpu_int_tuples(); i++) {
        DPGenFrame f;
        dpcpu_int_frame(i, apsrOr, &f);
        DPGenCall(e, &f);
        if (i) *o++ = ' ';
        if (shape == DPCpuOutLong) {
            o = hex8(o, f.outR[5]);
            *o++ = ':';
        }
        o = hex8(o, f.outR[0]);
        *o++ = '.';
        o = hex3(o, apsrBits(f.outApsr));
    }
    return (size_t)(o - out);
}

// {"tuples": n, "fnv": "0x...", "out": "..."} of a sweep's text, as a string.
NSString *dpcpu_sweep_json(const char *out, size_t length, size_t tuples) {
    char *json = malloc(length + 96);
    char *o = text(json, "{\"tuples\":");
    o = decimal(o, (uint32_t)tuples);
    o = text(o, ",\"fnv\":\"0x");
    o = hex16(o, dp_fnv1a64(out, length));
    o = text(o, "\",\"out\":\"");
    memcpy(o, out, length);
    o += length;
    o = text(o, "\"}");
    NSString *s = [[NSString alloc] initWithBytes:json length:(NSUInteger)(o - json) encoding:NSASCIIStringEncoding];
    free(json);
    return s;
}

// ------------------------------------------------------------------ the sweep

typedef struct {
    const DPGenEntry *e;
    const char *table;  // "alu" or "long"
    int shape;
    uint32_t apsrOr;    // Q set coming in, for the ".Q1" lines
} DPCpuSweep;

// The functions run again with Q set: those that set it, and two that do
// not (QADD16 saturates without a word of Q; MUL is no saturation at all),
// which are to keep it. Each in ARM and in Thumb, the names after "a_" and
// "t_".
static const char *const kQNames[] = {
    "qadd_r0_r1_r2", "qdsub_r0_r1_r2", "ssat_r0_8_r2", "usat_r0_8_r2", "ssat16_r0_8_r2", "usat16_r0_8_r2",
    "smlabb_r0_r1_r2_r4", "smlawt_r0_r1_r2_r4", "smlad_r0_r1_r2_r4", "smlsdx_r0_r1_r2_r4", "qadd16_r0_r1_r2",
    "mul_r0_r1_r2",
};

static DPCpuSweep *gSweeps;
static size_t gSweepCount;

static void makeSweeps(void) {
    if (gSweeps) return;
    const size_t qn = sizeof kQNames / sizeof kQNames[0];
    gSweeps = calloc(dpgen_cpu_alu_count + dpgen_cpu_long_count + 2 * qn, sizeof *gSweeps);
    size_t n = 0;
    for (uint32_t i = 0; i < dpgen_cpu_alu_count; i++)
        gSweeps[n++] = (DPCpuSweep){&dpgen_cpu_alu_table[i], "alu", DPCpuOutR0, 0};
    for (uint32_t i = 0; i < dpgen_cpu_long_count; i++)
        gSweeps[n++] = (DPCpuSweep){&dpgen_cpu_long_table[i], "long", DPCpuOutLong, 0};
    for (int state = 0; state < 2; state++)
        for (size_t q = 0; q < qn; q++) {
            char name[64];
            snprintf(name, sizeof name, "%s_%s", state ? "t" : "a", kQNames[q]);
            const DPGenEntry *e = DPGenFind(dpgen_cpu_alu_table, dpgen_cpu_alu_count, name);
            if (e) gSweeps[n++] = (DPCpuSweep){e, "alu", DPCpuOutR0, 1u << 27};
        }
    gSweepCount = n;
}

DP_CASE(cpu_integer, abi) {
    makeInputs();
    makeSweeps();
    {
        char *all = malloc(kTupleCount * 64 + 64), *o = all;
        for (size_t i = 0; i < kTupleCount; i++) {
            if (i) *o++ = ' ';
            for (int k = 0; k < 6; k++) {
                o = hex8(o, gInputs[i].r[k]);
                *o++ = '.';
            }
            o = hex8(o, gInputs[i].apsr);
        }
        NSString *said = [[NSString alloc] initWithBytes:all length:(NSUInteger)(o - all)
                                                encoding:NSASCIIStringEncoding];
        free(all);
        DPReportLarge(c, "cpu.alu.inputs", YES, nil,
                      DPJObject(@"tuples", DPJUInt(kTupleCount), @"format", DPJStr(@"r0.r1.r2.r3.r4.r5.apsr"),
                                @"in", DPJStr(said), nil));
    }
    DPChunks(c, gSweepCount, 8, ^(NSUInteger i) {
        const DPCpuSweep *s = &gSweeps[i];
        char name[160];
        snprintf(name, sizeof name, "cpu.%s.%s%s", s->table, s->e->name, s->apsrOr ? ".Q1" : "");
        if (!DPStep(c, name)) return;
        char *out = malloc(kTupleCount * kEntryMax + 16);
        const size_t n = dpcpu_int_sweep(s->e, s->shape, s->apsrOr, out);
        DPReportLarge(c, name, YES, nil, dpcpu_sweep_json(out, n, kTupleCount));
        free(out);
    });
}

// ------------------------------------------------------------------ MRS, MSR, PC and the changes of state

static BOOL startsWith(const char *s, const char *prefix) { return strncmp(s, prefix, strlen(prefix)) == 0; }

// MSR and MRS: r1 each of these, APSR coming in clear and with NZCV, Q and
// GE all set. "out" is, an input each, r0 (what MRS read) and APSR as the
// function left it, both in hex and both of APSR's own bits alone (NZCVQ
// and GE, 0xf80f0000): what MRS reads of the rest in user mode -- the mode,
// the masks, E -- is the system's, and no part of APSR.
static const uint32_t kMsrValues[] = {0xffffffff, 0x08000000, 0xf0000000, 0x000f0000, 0x00000000, 0xa80a01df};
static const uint32_t kMsrApsr[] = {0x00000000, 0xf80f0000};
static const uint32_t kApsrBits = 0xf80f0000;

static void runMsr(DPCase *c, const DPGenEntry *e, const char *name) {
    char out[256], *o = out;
    for (size_t a = 0; a < sizeof kMsrApsr / sizeof kMsrApsr[0]; a++)
        for (size_t v = 0; v < sizeof kMsrValues / sizeof kMsrValues[0]; v++) {
            DPGenFrame f;
            memset(&f, 0, sizeof f);
            f.r[1] = kMsrValues[v];
            f.apsr = kMsrApsr[a];
            DPGenCall(e, &f);
            if (o != out) *o++ = ' ';
            o = hex8(o, f.outR[0] & kApsrBits);
            *o++ = '.';
            o = hex8(o, f.outApsr & kApsrBits);
        }
    *o = 0;
    DPReport(c, name, YES, nil,
             DPJObject(@"r1", DPJStr(@"ffffffff 08000000 f0000000 000f0000 00000000 a80a01df"),
                       @"apsrIn", DPJStr(@"00000000 f80f0000"), @"out", DPJCStr(out), nil));
}

DP_CASE(cpu_integer_special, abi) {
    for (uint32_t i = 0; i < dpgen_cpu_special_count; i++) {
        const DPGenEntry *e = &dpgen_cpu_special_table[i];
        char name[128];
        snprintf(name, sizeof name, "cpu.special.%s", e->name);
        if (!DPStep(c, name)) continue;
        const char *fn = e->name;
        if (startsWith(fn, "a_msr") || startsWith(fn, "t_msr") || startsWith(fn, "a_mrs") || startsWith(fn, "t_mrs")) {
            runMsr(c, e, name);
            continue;
        }
        DPGenFrame f;
        memset(&f, 0, sizeof f);
        DPGenCall(e, &f);
        if (startsWith(fn, "to_") || startsWith(fn, "stay_")) {
            // 111: the code in the other state and what follows back in the
            // function's own both ran.
            DPReport(c, name, f.outR[1] == 111, nil, DPJObject(@"r1", DPJUInt(f.outR[1]), nil));
        } else {
            const long long at = (long long)f.outR[0] - (long long)(uintptr_t)DPGenCode(e);
            DPReport(c, name, YES, nil,
                     DPJObject(@"r0", DPJStr([NSString stringWithFormat:@"%s0x%llx", at < 0 ? "-" : "+",
                                                                         at < 0 ? -at : at]),
                               nil));
        }
    }
}

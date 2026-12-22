// Loads and stores where the architecture leaves the answer to the
// processor: ARM's writebacks that are UNPREDICTABLE (cases/tables/cpu_wb.py)
// and the exclusive monitor (cpu_excl.py). Both are the A6's own choices --
// the kind is core -- and none of them raises a signal on an ARMv7
// processor that runs them, so they are a run of cases; Thumb's
// writebacks, which a processor may make UNDEFINED, are the build of
// traps' (cases/cpu_traps.m), with these ARM ones again beside them.
//
// cpu.wb.<function>: every register r0-r11 an address of its own in a
// buffer (r_i = the buffer + 0x100 + 0x10 * i), r12 the offset 8, each word
// of the buffer 0xb0000000 plus its own offset. The value says each
// register and each word that changed: an address in the buffer as
// "@+0x..." from its start, one in the function's code as "pc+0x..." from
// where the function begins (what STR PC and STM of PC store), anything
// else in hex. So LDR r0, [r0, #4]! that keeps what it loaded says r0
// "b0000104", and one that keeps the writeback "@+0x104".
//
// cpu.excl.<function>: r4 the word A, r5 A + 4, r6 A + 128, each word of the
// buffer 0xe0000000 plus its offset; r2, r3, r10 and r11 values to store; r8
// getpid or strlen, r7 a string for strlen. The value says the registers
// that changed (for a sequence that calls, the two it keeps: r9 what LDREX
// read and r10 the status) and the words that changed.

#import "devprobe.h"
#import "generated_cpu_excl.h"
#import "generated_cpu_wb.h"

#include <string.h>
#include <unistd.h>

// ------------------------------------------------------------------ what changed

enum { kWbWords = 160 };

typedef struct {
    uint32_t w[kWbWords];
} __attribute__((aligned(128))) DPCpuBuffer;

static NSString *where(uint32_t v, const void *buf, const DPGenEntry *e) {
    const uintptr_t b = (uintptr_t)buf, code = (uintptr_t)DPGenCode(e);
    if (v >= b && v < b + sizeof(DPCpuBuffer)) return [NSString stringWithFormat:@"@+0x%lx", (unsigned long)(v - b)];
    if (v >= code && v < code + e->size + 64)
        return [NSString stringWithFormat:@"pc+0x%lx", (unsigned long)(v - code)];
    return [NSString stringWithFormat:@"%08x", v];
}

// The registers (those of `regs`, a bit each, that changed from `in`) and
// the words of the buffer that changed from `before`.
static NSString *changes(const DPGenEntry *e, const DPCpuBuffer *buf, const DPCpuBuffer *before,
                          const uint32_t *in, const DPGenFrame *f, uint32_t regs) {
    NSMutableArray *r = [NSMutableArray array];
    for (int i = 0; i < 13; i++)
        if ((regs >> i & 1) && f->outR[i] != in[i])
            [r addObject:[NSString stringWithFormat:@"\"r%d\":%@", i, DPJStr(where(f->outR[i], buf, e))]];
    NSMutableArray *m = [NSMutableArray array];
    for (int i = 0; i < kWbWords; i++)
        if (buf->w[i] != before->w[i])
            [m addObject:[NSString stringWithFormat:@"\"+0x%x\":%@", i * 4, DPJStr(where(buf->w[i], buf, e))]];
    return DPJObject(@"r", [NSString stringWithFormat:@"{%@}", [r componentsJoinedByString:@","]],
                     @"mem", [NSString stringWithFormat:@"{%@}", [m componentsJoinedByString:@","]], nil);
}

// ------------------------------------------------------------------ writeback

static DPCpuBuffer gWb, gWbBefore;

// The buffer and the frame a writeback function runs with; `in` keeps the
// registers as they came in.
void dpcpu_wb_setup(DPGenFrame *f, uint32_t *in) {
    for (int i = 0; i < kWbWords; i++) gWb.w[i] = 0xb0000000u | (uint32_t)(i * 4);
    gWbBefore = gWb;
    memset(f, 0, sizeof *f);
    for (int i = 0; i < 12; i++) f->r[i] = (uint32_t)(uintptr_t)&gWb + 0x100u + 0x10u * (uint32_t)i;
    f->r[12] = 8;
    memcpy(in, f->r, sizeof f->r);
}

NSString *dpcpu_wb_value(const DPGenEntry *e, const uint32_t *in, const DPGenFrame *f) {
    return changes(e, &gWb, &gWbBefore, in, f, 0x1FFF);
}

DP_CASE(cpu_writeback, core) {
    for (uint32_t i = 0; i < dpgen_cpu_wb_count; i++) {
        const DPGenEntry *e = &dpgen_cpu_wb_table[i];
        if (e->flags & DPGenThumb) continue;
        char name[96];
        snprintf(name, sizeof name, "cpu.wb.%s", e->name);
        if (!DPStep(c, name)) continue;
        DPGenFrame f;
        uint32_t in[13];
        dpcpu_wb_setup(&f, in);
        DPGenCall(e, &f);
        DPReport(c, name, YES, nil, dpcpu_wb_value(e, in, &f));
    }
}

// ------------------------------------------------------------------ the exclusive monitor

static DPCpuBuffer gEx, gExBefore;
static const char kString[] = "devprobe";

DP_CASE(cpu_exclusive, core) {
    for (uint32_t i = 0; i < dpgen_cpu_excl_count; i++) {
        const DPGenEntry *e = &dpgen_cpu_excl_table[i];
        char name[96];
        snprintf(name, sizeof name, "cpu.excl.%s", e->name);
        if (!DPStep(c, name)) continue;
        for (int k = 0; k < kWbWords; k++) gEx.w[k] = 0xe0000000u | (uint32_t)(k * 4);
        gExBefore = gEx;
        DPGenFrame f;
        memset(&f, 0, sizeof f);
        const uint32_t a = (uint32_t)(uintptr_t)&gEx.w[0];
        f.r[2] = 0x52525252;
        f.r[3] = 0x53535353;
        f.r[4] = a;
        f.r[5] = a + 4;
        f.r[6] = a + 128;
        f.r[7] = (uint32_t)(uintptr_t)kString;
        f.r[8] = strstr(e->name, "strlen") ? (uint32_t)(uintptr_t)&strlen : (uint32_t)(uintptr_t)&getpid;
        f.r[10] = 0x5a5a5a5a;
        f.r[11] = 0x5b5b5b5b;
        uint32_t in[13];
        memcpy(in, f.r, sizeof in);
        DPGenCall(e, &f);
        // A call changes r0-r3 and r12 as it likes (r0 is the process's id).
        const uint32_t regs = strstr(e->name, "call_") ? (1u << 9 | 1u << 10) : 0x1FFF;
        DPReport(c, name, YES, nil, changes(e, &gEx, &gExBefore, in, &f, regs));
    }
}

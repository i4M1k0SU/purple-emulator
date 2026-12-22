// The processor's questions that may end the process, a build of traps
// alone (build.py --traps): each instruction a step run with the signals
// caught (DPTrapCall), so that a death costs one answer and the run goes on
// after it. Under Purple Emulator an instruction the processor refuses is
// the signal the device raises, handed to the step's handler; one the
// interpreter does not run stops the session, and the run goes on after it.
//
// - cpu.div.<function> (core): SDIV and UDIV, ARM and Thumb
//   (cases/tables/cpu_divide.py), armv7s's: a step runs the whole sweep of
//   cpu_integer.m's inputs, said as cpu_integer.m says a sweep, or the
//   signal its first instruction raised.
// - cpu.traps.wb.<function> (core): every writeback of cpu_wb.py, ARM and
//   Thumb, said as cpu_memory.m says them, with "trap" -- Thumb's
//   UNPREDICTABLE forms may be UNDEFINED on the A6.
// - cpu.traps.<function> (behaviour): cpu_trap.py's undefined encodings,
//   BKPT, SWP and SWPB, CP15 from user mode, VMRS of the registers PL0 may
//   not read, VFP's short vectors: the signal, or what the instruction left
//   (r0, APSR's NZCVQ and GE, the word SWP swapped, the D registers a vector
//   wrote, FPSCR as it ran).
// - cpu.tp.<what> (core): the thread registers -- TPIDRURO's word as the
//   thread's own data (is its first word the thread's pthread_t?), and
//   TPIDRURW read, written, read back and put back, at once and across a
//   sleep and a yield.
// - cpu.tp.cpuNumber (device): TPIDRURO's two low bits over many reads, the
//   processor the thread was on, which xnu keeps there.
// - cpu.ua.<function>+<offset> and cpu.ua.<function>.cross (behaviour): a
//   load or store at an address one, two or three bytes past a word (four
//   past a doubleword for an access of eight), and a store across the end of
//   a page whose next page cannot be touched: the signal, or what was read
//   (r0, r1, d0, d1) and the bytes about the address afterwards -- whether
//   the kernel did the access for the process, and whether a store that
//   faulted wrote its first part.

#import "devprobe.h"
#import "generated_cpu_divide.h"
#import "generated_cpu_trap.h"
#import "generated_cpu_wb.h"

#include <pthread.h>
#include <sched.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

// cpu_integer.m's and cpu_memory.m's.
size_t dpcpu_int_tuples(void);
size_t dpcpu_int_sweep(const DPGenEntry *e, int shape, uint32_t apsrOr, char *out);
NSString *dpcpu_sweep_json(const char *out, size_t length, size_t tuples);
void dpcpu_wb_setup(DPGenFrame *f, uint32_t *in);
NSString *dpcpu_wb_value(const DPGenEntry *e, const uint32_t *in, const DPGenFrame *f);

#define MODE_BITS 0x07F70000u

// A generated function run as a trap's body: plain C, no object of its own.
typedef struct {
    const DPGenEntry *e;
    DPGenFrame f;
} DPCpuTrapRun;

static void runGenerated(void *arg) {
    DPCpuTrapRun *t = arg;
    DPGenCall(t->e, &t->f);
}

static NSString *hex32(uint32_t v) { return DPJHex32(v); }

// ------------------------------------------------------------------ the divides

typedef struct {
    const DPGenEntry *e;
    char *out;
    size_t length;
} DPCpuDivide;

static void runDivide(void *arg) {
    DPCpuDivide *d = arg;
    d->length = dpcpu_int_sweep(d->e, 0, 0, d->out);
}

DP_TRAP_CASE(cpu_traps_divide, core) {
    const size_t tuples = dpcpu_int_tuples();
    for (uint32_t i = 0; i < dpgen_cpu_divide_count; i++) {
        DPCpuDivide d = {&dpgen_cpu_divide_table[i], malloc(tuples * 24 + 16), 0};
        char name[64];
        snprintf(name, sizeof name, "cpu.div.%s", d.e->name);
        DPTrapState r;
        if (DPTrapCall(c, name, &r, runDivide, &d)) {
            if (r.returned)
                DPReportLarge(c, name, YES, nil, dpcpu_sweep_json(d.out, d.length, tuples));
            else
                DPReport(c, name, NO, nil, DPJObject(@"trap", DPJTrap(&r, DPGenCode(d.e), NULL), nil));
        }
        free(d.out);
    }
}

// ------------------------------------------------------------------ writeback, both states

DP_TRAP_CASE(cpu_traps_writeback, core) {
    for (uint32_t i = 0; i < dpgen_cpu_wb_count; i++) {
        DPCpuTrapRun t = {.e = &dpgen_cpu_wb_table[i]};
        char name[96];
        snprintf(name, sizeof name, "cpu.traps.wb.%s", t.e->name);
        uint32_t in[13];
        dpcpu_wb_setup(&t.f, in);
        DPTrapState r;
        if (!DPTrapCall(c, name, &r, runGenerated, &t)) continue;
        DPReport(c, name, r.returned != 0, nil,
                 DPJObject(@"trap", DPJTrap(&r, DPGenCode(t.e), NULL),
                           @"changes", r.returned ? dpcpu_wb_value(t.e, in, &t.f) : @"null", nil));
    }
}

// ------------------------------------------------------------------ undefined instructions and the coprocessors

static uint32_t gSwapWord __attribute__((aligned(8)));

static float singleOf(uint32_t bits) {
    float f;
    memcpy(&f, &bits, sizeof f);
    return f;
}

static BOOL startsWith(const char *s, const char *prefix) { return strncmp(s, prefix, strlen(prefix)) == 0; }

DP_TRAP_CASE(cpu_traps_instructions, behaviour) {
    static const char *const kinds[] = {"undef_", "bkpt_", "swp", "mrc_", "mcr_", "vmrs_", "vec_"};
    for (uint32_t i = 0; i < dpgen_cpu_trap_count; i++) {
        DPCpuTrapRun t = {.e = &dpgen_cpu_trap_table[i]};
        const char *fn = t.e->name;
        BOOL mine = NO;
        for (size_t k = 0; k < sizeof kinds / sizeof kinds[0]; k++) mine = mine || startsWith(fn, kinds[k]);
        // TPIDRURO's value is another every run, and TPIDRURW is written: the
        // thread registers' case says them.
        if (!mine || strstr(fn, "tpidr")) continue;
        char name[96];
        snprintf(name, sizeof name, "cpu.traps.%s", fn);
        memset(&t.f, 0, sizeof t.f);
        for (int k = 0; k < 13; k++) t.f.r[k] = 0xa5a5a5a5u;
        gSwapWord = 0x5157a5a5u;
        t.f.r[1] = 0x11111111u;
        t.f.r[4] = (uint32_t)(uintptr_t)&gSwapWord;
        const BOOL vfp = (t.e->flags >> DPGenFrameShift) == DPGenFrameVFP;
        if (vfp) {
            t.f.fpscrClear = DP_FPSCR_FLAGS | MODE_BITS;
            // LEN 3 (four elements), or LEN 1 and STRIDE 3 (two, a stride of
            // two) of doubles.
            t.f.fpscrSet = strstr(fn, "stride2") ? 0x00310000u : 0x00030000u;
            if (strstr(fn, "_d4")) {
                for (int k = 0; k < 16; k++) {
                    const double v = k < 8 ? k : (double)(k - 7) * 1000.0;
                    memcpy(&t.f.d[k], &v, sizeof v);
                }
            } else {
                // s0-s15 0xa5a5a5a5, s16-s23 1 to 8, s24-s31 10 to 80.
                uint32_t *s = (uint32_t *)t.f.d;
                for (int k = 0; k < 32; k++) {
                    const float v = k < 16 ? singleOf(0xa5a5a5a5u) : k < 24 ? (float)(k - 15) : (float)(k - 23) * 10.0f;
                    memcpy(&s[k], &v, sizeof v);
                }
            }
        }
        const DPGenFrame before = t.f;
        DPTrapState r;
        if (!DPTrapCall(c, name, &r, runGenerated, &t)) continue;
        NSMutableArray *ds = [NSMutableArray array];
        if (vfp && r.returned)
            for (int k = 0; k < 16; k++)
                if (t.f.outD[k] != before.d[k])
                    [ds addObject:[NSString stringWithFormat:@"\"d%d\":%@", k, DPJHex64(t.f.outD[k])]];
        DPReport(c, name, r.returned != 0, nil,
                 DPJObject(@"trap", DPJTrap(&r, DPGenCode(t.e), &gSwapWord),
                           @"r0", r.returned ? hex32(t.f.outR[0]) : @"null",
                           @"apsr", r.returned ? hex32(t.f.outApsr & 0xf80f0000u) : @"null",
                           @"swapWord", hex32(gSwapWord),
                           @"fpscr", vfp && r.returned ? hex32(t.f.fpscr) : @"null",
                           @"d", [NSString stringWithFormat:@"{%@}", [ds componentsJoinedByString:@","]], nil));
    }
}

// ------------------------------------------------------------------ the thread registers

typedef struct {
    const DPGenEntry *read;
    uint32_t value;
    uint32_t slot0;
    int slot0IsSelf;
} DPCpuTpidruro;

static void readTpidruro(void *arg) {
    DPCpuTpidruro *t = arg;
    DPGenFrame f;
    memset(&f, 0, sizeof f);
    DPGenCall(t->read, &f);
    t->value = f.outR[0];
    // The word it points at, which may be anything: read here, where a
    // fault is caught.
    t->slot0 = *(volatile uint32_t *)(uintptr_t)(t->value & ~3u);
    t->slot0IsSelf = t->slot0 == (uint32_t)(uintptr_t)pthread_self();
}

typedef struct {
    const DPGenEntry *set, *get;
    uint32_t old, after;
} DPCpuTpidrurw;

// TPIDRURW written with a value of the case's, a sleep and a yield, read,
// and its old value put back.
static void tpidrurwAcrossAYield(void *arg) {
    DPCpuTpidrurw *t = arg;
    DPGenFrame f;
    memset(&f, 0, sizeof f);
    f.r[2] = 0x5a5a4321u;
    DPGenCall(t->set, &f);
    t->old = f.outR[1];
    usleep(2000);
    sched_yield();
    memset(&f, 0, sizeof f);
    f.r[1] = t->old;
    DPGenCall(t->get, &f);
    t->after = f.outR[0];
}

// Zero is said as it is; anything else, an address of the system's most
// likely, as "nonzero".
static NSString *zeroOrNot(uint32_t v) { return v ? DPJStr(@"nonzero") : DPJHex32(0); }

DP_TRAP_CASE(cpu_traps_thread_registers, core) {
    static const char *const ro[] = {"mrc_tpidruro", "mrc_tpidruro_thumb"};
    for (size_t i = 0; i < sizeof ro / sizeof ro[0]; i++) {
        DPCpuTpidruro t = {.read = DPGenFind(dpgen_cpu_trap_table, dpgen_cpu_trap_count, ro[i])};
        char name[64];
        snprintf(name, sizeof name, "cpu.tp.%s", ro[i]);
        if (!t.read) {
            DPSkip(c, name, "not in the table");
            continue;
        }
        DPTrapState r;
        if (!DPTrapCall(c, name, &r, readTpidruro, &t)) continue;
        DPReport(c, name, r.returned != 0, nil,
                 DPJObject(@"trap", DPJTrap(&r, DPGenCode(t.read), NULL),
                           @"slot0IsPthreadSelf", r.returned ? DPJBool(t.slot0IsSelf) : @"null",
                           @"alignedTo4AfterMask", DPJBool(((t.value & ~3u) & 3u) == 0), nil));
    }

    {
        DPCpuTrapRun t = {.e = DPGenFind(dpgen_cpu_trap_table, dpgen_cpu_trap_count, "mrc_tpidrurw")};
        DPTrapState r;
        if (t.e && DPTrapCall(c, "cpu.tp.mrc_tpidrurw", &r, runGenerated, &t))
            DPReport(c, "cpu.tp.mrc_tpidrurw", r.returned != 0, nil,
                     DPJObject(@"trap", DPJTrap(&r, DPGenCode(t.e), NULL),
                               @"value", r.returned ? zeroOrNot(t.f.outR[0]) : @"null", nil));
    }
    {
        DPCpuTrapRun t = {.e = DPGenFind(dpgen_cpu_trap_table, dpgen_cpu_trap_count, "tpidrurw_write_read")};
        t.f.r[2] = 0x5a5a1234u;
        DPTrapState r;
        if (t.e && DPTrapCall(c, "cpu.tp.tpidrurw_write_read", &r, runGenerated, &t))
            DPReport(c, "cpu.tp.tpidrurw_write_read", r.returned != 0, nil,
                     DPJObject(@"trap", DPJTrap(&r, DPGenCode(t.e), NULL),
                               @"old", r.returned ? zeroOrNot(t.f.outR[1]) : @"null",
                               @"readBack", r.returned ? hex32(t.f.outR[3]) : @"null",
                               @"putBack", r.returned ? DPJBool(t.f.outR[0] == t.f.outR[1]) : @"null", nil));
    }
    {
        DPCpuTpidrurw t = {.set = DPGenFind(dpgen_cpu_trap_table, dpgen_cpu_trap_count, "tpidrurw_set"),
                           .get = DPGenFind(dpgen_cpu_trap_table, dpgen_cpu_trap_count, "tpidrurw_get_and_put_back")};
        DPTrapState r;
        if (t.set && t.get && DPTrapCall(c, "cpu.tp.tpidrurw_across_a_yield", &r, tpidrurwAcrossAYield, &t))
            DPReport(c, "cpu.tp.tpidrurw_across_a_yield", r.returned != 0, nil,
                     DPJObject(@"trap", DPJTrap(&r, DPGenCode(t.set), NULL),
                               @"after", r.returned ? hex32(t.after) : @"null", nil));
    }
}

typedef struct {
    const DPGenEntry *read;
    uint32_t seen;  // a bit for each value of the low two bits seen
} DPCpuNumber;

static void readCpuNumbers(void *arg) {
    DPCpuNumber *n = arg;
    for (int i = 0; i < 64; i++) {
        DPGenFrame f;
        memset(&f, 0, sizeof f);
        DPGenCall(n->read, &f);
        n->seen |= 1u << (f.outR[0] & 3u);
        if (i % 8 == 7) usleep(500);
        else sched_yield();
    }
}

DP_TRAP_CASE(cpu_traps_cpu_number, device) {
    DPCpuNumber n = {.read = DPGenFind(dpgen_cpu_trap_table, dpgen_cpu_trap_count, "mrc_tpidruro")};
    DPTrapState r;
    if (!n.read || !DPTrapCall(c, "cpu.tp.cpuNumber", &r, readCpuNumbers, &n)) return;
    NSMutableArray *seen = [NSMutableArray array];
    for (int k = 0; k < 4; k++)
        if (n.seen >> k & 1) [seen addObject:DPJInt(k)];
    DPReport(c, "cpu.tp.cpuNumber", r.returned != 0, nil,
             DPJObject(@"trap", DPJTrap(&r, DPGenCode(n.read), NULL), @"lowBitsSeen", DPJArray(seen), nil));
}

// ------------------------------------------------------------------ unaligned access

enum { kRegion = 64 * 1024, kGuard = 32 * 1024, kArea = 0x1000 };

typedef struct {
    const char *fn;
    int width;  // what it reads or writes: an offset of 4 is asked of 8-byte ones
} DPCpuUnaligned;

static const DPCpuUnaligned kUnaligned[] = {
    {"ua_ldr", 4}, {"ua_ldrh", 2}, {"ua_ldrsh", 2}, {"ua_str", 4}, {"ua_strh", 2}, {"ua_ldrd", 8}, {"ua_strd", 8},
    {"ua_ldm", 8}, {"ua_stm", 12}, {"ua_ldrex", 4}, {"ua_strex", 4}, {"ua_ldrexh", 2}, {"ua_ldrexd", 8},
    {"ua_strexd", 8}, {"ua_swp", 4}, {"ua_vldr_s", 4}, {"ua_vldr_d", 8}, {"ua_vstr_d", 8}, {"ua_vldm", 16},
    {"ua_vstm", 16}, {"ua_vld1_8", 8}, {"ua_vld1_32", 8}, {"ua_vld1_64_align64", 8}, {"ua_vld1_32_align128", 16},
    {"ua_vst1_8", 8}, {"ua_vst1_64_align64", 8}, {"ua_ldrd_thumb", 8}, {"ua_ldr_thumb", 4},
};

// The stores asked across the end of a page: the access begins this many
// bytes before the page that cannot be touched.
static const struct {
    const char *fn;
    int before;
} kCrossing[] = {
    {"ua_ldr", 2}, {"ua_str", 2}, {"ua_strh", 1}, {"ua_strd", 4}, {"ua_stm", 8}, {"ua_vstr_d", 4}, {"ua_vst1_8", 4},
};

static void fillArea(uint8_t *area, size_t n) {
    for (size_t i = 0; i < n; i++) area[i] = (uint8_t)(0x40 + (i & 0x3f));
}

static void runUnaligned(DPCase *c, const char *name, const DPGenEntry *e, uint8_t *at, uint8_t *windowFrom,
                         size_t window) {
    DPCpuTrapRun t = {.e = e};
    t.f.r[1] = 0x11223344u;
    t.f.r[2] = 0x55667788u;
    t.f.r[3] = 0x99aabbccu;
    t.f.r[4] = (uint32_t)(uintptr_t)at;
    t.f.d[1] = 0x0102030405060708ull;
    t.f.d[2] = 0x1112131415161718ull;
    t.f.fpscrClear = DP_FPSCR_FLAGS;
    __asm volatile("clrex" ::: "memory");
    DPTrapState r;
    if (!DPTrapCall(c, name, &r, runGenerated, &t)) return;
    const BOOL vfp = (e->flags >> DPGenFrameShift) == DPGenFrameVFP;
    DPReport(c, name, r.returned != 0, DPHex(windowFrom, window),
             DPJObject(@"trap", DPJTrap(&r, DPGenCode(e), at),
                       @"r0", r.returned ? hex32(t.f.outR[0]) : @"null",
                       @"r1", r.returned ? hex32(t.f.outR[1]) : @"null",
                       @"d0", vfp && r.returned ? DPJHex64(t.f.outD[0]) : @"null",
                       @"d1", vfp && r.returned ? DPJHex64(t.f.outD[1]) : @"null", nil));
}

DP_TRAP_CASE(cpu_traps_unaligned, behaviour) {
    // 64 KB, the upper 32 of it not to be touched: a boundary of a page of 4
    // KB and of 16 KB alike.
    uint8_t *region = mmap(NULL, kRegion, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (region == MAP_FAILED) {
        DPSkip(c, "cpu.ua", "mmap failed");
        return;
    }
    const BOOL guarded = mprotect(region + kGuard, kRegion - kGuard, PROT_NONE) == 0;
    uint8_t *area = region + kArea;
    for (size_t i = 0; i < sizeof kUnaligned / sizeof kUnaligned[0]; i++) {
        const DPCpuUnaligned *u = &kUnaligned[i];
        const DPGenEntry *e = DPGenFind(dpgen_cpu_trap_table, dpgen_cpu_trap_count, u->fn);
        const int offsets[3] = {1, 2, u->width >= 8 ? 4 : 3};
        for (int k = 0; k < 3; k++) {
            char name[96];
            snprintf(name, sizeof name, "cpu.ua.%s+%d", u->fn, offsets[k]);
            if (!e) {
                DPSkip(c, name, "not in the table");
                continue;
            }
            fillArea(area, 64);
            runUnaligned(c, name, e, area + 16 + offsets[k], area + 16, 32);
        }
    }
    for (size_t i = 0; i < sizeof kCrossing / sizeof kCrossing[0]; i++) {
        char name[96];
        snprintf(name, sizeof name, "cpu.ua.%s.cross", kCrossing[i].fn);
        const DPGenEntry *e = DPGenFind(dpgen_cpu_trap_table, dpgen_cpu_trap_count, kCrossing[i].fn);
        if (!e || !guarded) {
            DPSkip(c, name, e ? "the page past the boundary could not be made untouchable" : "not in the table");
            continue;
        }
        uint8_t *end = region + kGuard;
        fillArea(end - 16, 16);
        runUnaligned(c, name, e, end - kCrossing[i].before, end - 16, 16);
    }
    munmap(region, kRegion);
}

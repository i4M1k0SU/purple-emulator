// What malloc hands out (O1): how a request is rounded, what malloc_size and
// malloc_good_size say of it, how a block is aligned, and what calloc,
// realloc, posix_memalign, valloc and the default zone answer.
//
// The size sweep is every size from 0 to 1024, every sixteenth from 1024 to
// 64 KB, and a few past that up to 1 MB and 0x101010. Each size is asked
// four times, the four blocks held together, so that a block's alignment is
// that of all four (the lowest bit set in any of their addresses), said as
// the alignment an allocator promises that it reaches -- 16, 512 or 4096 --
// rather than where one block happened to fall. The answers are said
// as runs: consecutive sizes that got the same malloc_size, malloc_good_size
// and alignment are one row [first, last, malloc_size - first, good - first,
// alignment]: a run of sizes rounded up to one block is one row.
//
// No more than four blocks of a megabyte are held at once. A line is
// libc.malloc.<what>.

#import <Foundation/Foundation.h>
#include <errno.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#import "devprobe.h"

// The alignment of an address, as a power of two up to 4096.
static unsigned alignmentOf(uintptr_t bits) {
    unsigned a = 1;
    while (a < 4096 && !(bits & a)) a <<= 1;
    return a;
}

// The same as one of the alignments an allocator promises -- 16, the small
// blocks' 512, a page -- or less: four blocks 32 bytes apart from a 64-byte
// boundary say 32, which is where they fell and not what was promised.
static unsigned promisedAlignment(uintptr_t bits) {
    const unsigned a = alignmentOf(bits);
    return a >= 4096 ? 4096 : a >= 512 ? 512 : a >= 16 ? 16 : a;
}

typedef struct {
    size_t size;
    size_t got;
    size_t good;
    unsigned align;
    int null;
} DPMallocAnswer;

static DPMallocAnswer askMalloc(size_t n) {
    DPMallocAnswer r = {n, 0, malloc_good_size(n), 0, 0};
    void *p[4];
    uintptr_t bits = 0;
    for (int i = 0; i < 4; i++) {
        p[i] = malloc(n);
        bits |= (uintptr_t)p[i];
        if (!p[i]) r.null = 1;
    }
    r.got = p[0] ? malloc_size(p[0]) : 0;
    r.align = promisedAlignment(bits);
    for (int i = 0; i < 4; i++) free(p[i]);
    return r;
}

// The sizes of the sweep, in order.
static NSUInteger sweepCount(void) { return 1025 + (65536 - 1024) / 16 + 16; }

static size_t sweepSize(NSUInteger i) {
    static const size_t large[16] = {65552,  81920,  98304,  131072, 131073, 196608, 262144,  262145,
                                     393216, 524288, 524289, 786432, 1048575, 1048576, 1048577, 0x101010};
    if (i <= 1024) return i;
    i -= 1025;
    if (i < (65536 - 1024) / 16) return 1040 + 16 * i;
    return large[i - (65536 - 1024) / 16];
}

// The rows of runs, kept until the sweep is over.
@interface DPMallocRuns : NSObject {
@public
    NSMutableArray *rows;
    DPMallocAnswer first, last;
    BOOL open;
    NSUInteger nulls;
}
@end
@implementation DPMallocRuns
@end

static void closeRun(DPMallocRuns *runs) {
    if (!runs->open) return;
    const DPMallocAnswer *f = &runs->first;
    [runs->rows addObject:DPJArray(@[ DPJUInt(f->size), DPJUInt(runs->last.size),
                                      DPJInt((long long)f->got - (long long)f->size),
                                      DPJInt((long long)f->good - (long long)f->size), DPJUInt(f->align) ])];
    runs->open = NO;
}

// The same run: the block and the good size grow with the request by the
// same amount as the first's (a run of one block size is a run of the
// slack shrinking by one per byte, which is a change of first - size alone
// if the rounding is the same), and the alignment is the same.
static BOOL sameRun(const DPMallocAnswer *f, const DPMallocAnswer *a) {
    return a->got == f->got && a->good == f->good && a->align == f->align;
}

DP_CASE(libc_malloc_sizes, behaviour) {
    DPMallocRuns *runs = [DPMallocRuns new];
    runs->rows = [NSMutableArray array];
    const NSUInteger count = sweepCount();
    DPChunks(c, count, 256, ^(NSUInteger i) {
        DPMallocAnswer a = askMalloc(sweepSize(i));
        if (a.null) runs->nulls++;
        if (runs->open && sameRun(&runs->first, &a)) {
            runs->last = a;
        } else {
            closeRun(runs);
            runs->first = runs->last = a;
            runs->open = YES;
        }
        if (i + 1 == count) {
            closeRun(runs);
            DPReportLarge(c, "libc.malloc.sizes", runs->nulls == 0, nil,
                          DPJObject(@"rows", DPJArray(runs->rows), @"nulls", DPJUInt(runs->nulls),
                                    @"columns", @"[\"first\",\"last\",\"size-first\",\"good-first\",\"align\"]",
                                    nil));
        }
    });
}

// Sixteen blocks of one size asked one after the other: the distance from
// each to the next, the most common of them and how many were that.
DP_CASE(libc_malloc_neighbours, behaviour) {
    static const size_t sizes[] = {1, 16, 17, 32, 100, 496, 497, 512, 1000, 1024, 4096, 15360, 15361, 16384, 65536};
    for (size_t s = 0; s < sizeof sizes / sizeof sizes[0]; s++) {
        void *p[16];
        for (int i = 0; i < 16; i++) p[i] = malloc(sizes[s]);
        long diffs[15];
        for (int i = 0; i < 15; i++) diffs[i] = (long)((intptr_t)p[i + 1] - (intptr_t)p[i]);
        long mode = 0;
        int modeCount = 0;
        for (int i = 0; i < 15; i++) {
            int n = 0;
            for (int j = 0; j < 15; j++) n += diffs[j] == diffs[i];
            if (n > modeCount) {
                modeCount = n;
                mode = diffs[i];
            }
        }
        for (int i = 0; i < 16; i++) free(p[i]);
        char name[64];
        snprintf(name, sizeof name, "libc.malloc.neighbours:%zu", sizes[s]);
        DPReport(c, name, YES, nil, DPJObject(@"distance", DPJInt(mode), @"of15", DPJInt(modeCount), nil));
    }
}

// calloc after a free of the same size: whether the block comes back at the
// same address, and whether the slack past the size asked -- 0xA5 before
// the free -- is cleared.
DP_CASE(libc_malloc_calloc_slack, behaviour) {
    static const size_t sizes[] = {1, 20, 100, 500, 1000, 5000, 20000, 100000};
    for (size_t s = 0; s < sizeof sizes / sizeof sizes[0]; s++) {
        const size_t n = sizes[s];
        unsigned char *p = malloc(n);
        const size_t block = malloc_size(p);
        memset(p, 0xA5, block);
        free(p);
        unsigned char *q = calloc(1, n);
        const size_t qblock = malloc_size(q);
        size_t asked = 0, slack = 0;
        for (size_t i = 0; i < n; i++) asked += q[i] != 0;
        for (size_t i = n; i < qblock; i++) slack += q[i] != 0;
        char name[64];
        snprintf(name, sizeof name, "libc.malloc.calloc:%zu", n);
        DPReport(c, name, q != NULL,
                 nil, DPJObject(@"sameAddress", DPJBool(p == q), @"block", DPJUInt(qblock),
                                @"nonzeroAsked", DPJUInt(asked), @"nonzeroSlack", DPJUInt(slack), nil));
        free(q);
    }
}

// realloc to the block's own size, to one byte more, and down to half the
// size and to one byte: whether the address stays, and malloc_size after.
DP_CASE(libc_malloc_realloc, behaviour) {
    static const size_t sizes[] = {1, 17, 100, 500, 1000, 5000, 20000, 100000};
    for (size_t s = 0; s < sizeof sizes / sizeof sizes[0]; s++) {
        const size_t n = sizes[s];
        char *p = malloc(n);
        const size_t block = malloc_size(p);
        char *q = realloc(p, block);
        const BOOL sameAtBlock = q == p;
        const size_t half = n > 1 ? n / 2 : 1;
        char *r = realloc(q, half);
        const BOOL sameAtHalf = r == q;
        const size_t halfBlock = malloc_size(r);
        char *t = realloc(r, 1);
        const BOOL sameAtOne = t == r;
        const size_t oneBlock = malloc_size(t);
        free(t);
        char name[64];
        snprintf(name, sizeof name, "libc.malloc.realloc:%zu", n);
        DPReport(c, name, YES, nil,
                 DPJObject(@"block", DPJUInt(block), @"sameAtBlock", DPJBool(sameAtBlock), @"half", DPJUInt(half),
                           @"sameAtHalf", DPJBool(sameAtHalf), @"blockAtHalf", DPJUInt(halfBlock),
                           @"sameAtOne", DPJBool(sameAtOne), @"blockAtOne", DPJUInt(oneBlock), nil));
    }
}

// The edges: malloc(0), realloc(NULL, n), realloc(p, 0), free(NULL), and
// calloc of a count and size whose product wraps (refused before anything
// is asked of the system).
DP_CASE(libc_malloc_edges, behaviour) {
    void *z = malloc(0);
    DPReport(c, "libc.malloc.malloc:0", z != NULL, nil,
             DPJObject(@"null", DPJBool(z == NULL), @"size", DPJUInt(z ? malloc_size(z) : 0),
                       @"align", DPJUInt(z ? alignmentOf((uintptr_t)z) : 0), nil));
    free(z);

    void *r = realloc(NULL, 40);
    DPReport(c, "libc.malloc.realloc:NULL,40", r != NULL, nil,
             DPJObject(@"null", DPJBool(r == NULL), @"size", DPJUInt(r ? malloc_size(r) : 0), nil));

    errno = 0;
    void *r0 = realloc(r, 0);
    const int e0 = errno;
    DPReport(c, "libc.malloc.realloc:p,0", YES, nil,
             DPJObject(@"null", DPJBool(r0 == NULL), @"same", DPJBool(r0 == r),
                       @"size", DPJUInt(r0 ? malloc_size(r0) : 0), @"errno", DPJInt(e0), nil));
    if (r0 && r0 != r) free(r0);
    else if (r0 == r) free(r);

    free(NULL);
    DPReport(c, "libc.malloc.free:NULL", YES, nil, DPJObject(@"returned", DPJBool(YES), nil));

    errno = 0;
    void *w = calloc(0x10000, 0x10001);
    const int ew = errno;
    DPReport(c, "libc.malloc.calloc:0x10000,0x10001", w == NULL, nil,
             DPJObject(@"null", DPJBool(w == NULL), @"errno", DPJInt(ew), nil));
    free(w);

    // malloc_size of a pointer no malloc handed out, and of one inside a block.
    static char notHeap[16];
    char *in = malloc(100);
    DPReport(c, "libc.malloc.malloc_size:notABlock", YES, nil,
             DPJObject(@"static", DPJUInt(malloc_size(notHeap)), @"inside", DPJUInt(in ? malloc_size(in + 16) : 0),
                       nil));
    free(in);
}

// posix_memalign of each alignment, an alignment that is no power of two
// and one smaller than a pointer; valloc.
DP_CASE(libc_malloc_aligned, behaviour) {
    static const size_t aligns[] = {2, 3, 4, 8, 16, 32, 64, 128, 512, 4096, 16384, 65536};
    static const size_t sizes[] = {1, 100, 5000};
    for (size_t a = 0; a < sizeof aligns / sizeof aligns[0]; a++) {
        for (size_t s = 0; s < sizeof sizes / sizeof sizes[0]; s++) {
            void *p = (void *)0x1;
            const int ret = posix_memalign(&p, aligns[a], sizes[s]);
            char name[64];
            snprintf(name, sizeof name, "libc.malloc.posix_memalign:%zu,%zu", aligns[a], sizes[s]);
            const BOOL got = ret == 0 && p && p != (void *)0x1;
            DPReport(c, name, ret == 0, nil,
                     DPJObject(@"returned", DPJInt(ret), @"untouched", DPJBool(p == (void *)0x1),
                               // By a mask, not %: a modulo is a call to ___umodsi3.
                               @"aligned", DPJBool(got && (aligns[a] & (aligns[a] - 1)) == 0 &&
                                                   ((uintptr_t)p & (aligns[a] - 1)) == 0),
                               @"align", DPJUInt(got ? alignmentOf((uintptr_t)p) : 0),
                               @"size", DPJUInt(got ? malloc_size(p) : 0), nil));
            if (got) free(p);
        }
    }
    static const size_t vsizes[] = {1, 100, 4096, 5000};
    for (size_t s = 0; s < sizeof vsizes / sizeof vsizes[0]; s++) {
        void *p = valloc(vsizes[s]);
        char name[64];
        snprintf(name, sizeof name, "libc.malloc.valloc:%zu", vsizes[s]);
        DPReport(c, name, p != NULL, nil,
                 DPJObject(@"align", DPJUInt(p ? alignmentOf((uintptr_t)p) : 0),
                           @"size", DPJUInt(p ? malloc_size(p) : 0), nil));
        free(p);
    }
}

// The default zone: its name, its version, and its size function asked of
// a block malloc made, as a library that walks the zone asks.
DP_CASE(libc_malloc_zone, behaviour) {
    malloc_zone_t *zone = malloc_default_zone();
    const char *name = zone ? malloc_get_zone_name(zone) : NULL;
    void *p = malloc(100);
    size_t viaZone = 0;
    if (zone && zone->size) viaZone = zone->size(zone, p);
    malloc_zone_t *from = p ? malloc_zone_from_ptr(p) : NULL;
    DPReport(c, "libc.malloc.default_zone", zone != NULL, nil,
             DPJObject(@"name", DPJCStr(name), @"version", DPJUInt(zone ? zone->version : 0),
                       @"sizeOf100", DPJUInt(viaZone), @"fromPtrIsDefault", DPJBool(from == zone),
                       @"zoneMalloc", DPJBool(zone && zone->malloc != NULL),
                       @"zoneMemalign", DPJBool(zone && zone->version >= 5 && zone->memalign != NULL), nil));
    free(p);
}

// What comes back right after a free: whether the next request of the same
// block size is given the block just freed, in how many rounds of 32, and
// what the block holds then. `next` is malloc straight after, `calloc` calloc,
// `lessByOne` a request one byte shorter (of the same block size), `between` a
// malloc of another size in between, `lastFirst` and `firstFirst` two blocks
// freed and two asked for -- the one freed last handed out first, or the one
// freed first -- `otherFreed` a block of another size freed after it, `object`
// a string made and let go in between, `thread` a free on another thread.
// `freedHolds` and `againHolds` say which of the four first words and the last
// one are as they were left, in every round, of the freed block and of the
// block handed out again.
static void *(*volatile askedMalloc)(size_t) = malloc;
static void *(*volatile askedCalloc)(size_t, size_t) = calloc;
static void (*volatile askedFree)(void *) = free;

static void *freeOnAThread(void *p) {
    askedFree(p);
    return NULL;
}

static unsigned wordsKept(const volatile uint32_t *p, size_t n) {
    unsigned kept = 0;
    for (unsigned i = 0; i < 4 && 4 * i + 4 <= n; i++) kept |= (p[i] == 0xA5A50000u + i) << i;
    if (n >= 20) kept |= (p[n / 4 - 1] == 0xA5A5FFFFu) << 4;
    return kept;
}

static void fillWords(volatile uint32_t *p, size_t n) {
    for (unsigned i = 0; i < 4 && 4 * i + 4 <= n; i++) p[i] = 0xA5A50000u + i;
    if (n >= 20) p[n / 4 - 1] = 0xA5A5FFFFu;
}

DP_CASE(libc_malloc_again, behaviour) {
    static const size_t sizes[] = {12, 84, 200, 496, 600, 4000, 15000, 16384, 65536, 300000};
    for (unsigned s = 0; s < sizeof sizes / sizeof *sizes; s++) {
        const size_t n = sizes[s];
        const size_t other = n == 84 ? 40 : 84;
        int next = 0, zeroed = 0, less = 0, first = 0, lastFirst = 0, firstFirst = 0, otherFreed = 0,
            object = 0, thread = 0;
        unsigned freed = 31, again = 31;
        for (int round = 0; round < 32; round++) {
            void *p = askedMalloc(n);
            fillWords(p, n);
            askedFree(p);
            // Read while it is nobody's: of a block past the small sizes the
            // page may be gone, so that is not asked.
            if (n < 15000) freed &= wordsKept(p, n);
            void *q = askedMalloc(n);
            next += q == p;
            again &= wordsKept(q, n);
            askedFree(q);
            p = askedCalloc(1, n);
            zeroed += p == q;
            askedFree(p);
            q = askedMalloc(n - 1);
            less += q == p;
            askedFree(q);
            void *between = askedMalloc(other);
            p = askedMalloc(n);
            first += p == q;
            q = askedMalloc(n);
            askedFree(p);
            askedFree(q);
            void *x = askedMalloc(n), *y = askedMalloc(n);
            lastFirst += x == q && y == p;
            firstFirst += x == p && y == q;
            askedFree(x);
            askedFree(between);
            q = askedMalloc(n);
            otherFreed += q == x;
            askedFree(q);
            askedFree(y);
            @autoreleasepool {
                NSString *made = [NSString stringWithFormat:@"%d of %zu", round, n];
                if (made.length == 0) askedFree(NULL);
            }
            p = askedMalloc(n);
            object += p == y;
            pthread_t t;
            if (pthread_create(&t, NULL, freeOnAThread, p) == 0) pthread_join(t, NULL);
            q = askedMalloc(n);
            thread += q == p;
            askedFree(q);
        }
        char name[48];
        snprintf(name, sizeof name, "libc.malloc.again:%zu", n);
        DPReport(c, name, YES, nil,
                 DPJObject(@"next", DPJInt(next), @"calloc", DPJInt(zeroed), @"lessByOne", DPJInt(less),
                           @"between", DPJInt(first), @"lastFirst", DPJInt(lastFirst), @"firstFirst",
                           DPJInt(firstFirst), @"otherFreed", DPJInt(otherFreed), @"object", DPJInt(object),
                           @"thread", DPJInt(thread), @"freedHolds", DPJUInt(n < 15000 ? freed : 0),
                           @"againHolds", DPJUInt(again), nil));
    }
}

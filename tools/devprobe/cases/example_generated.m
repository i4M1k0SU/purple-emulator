// The example of a case run on functions made from a table
// (cases/tables/example.py, see tools/devprobe/asmgen.py): ADDS as ARM and as
// Thumb, each by mnemonic and by encoding, on a few pairs, and VFPv4's fused
// multiply-add as ARM and as Thumb. The four ADDS are to answer alike on
// every processor; the fused multiply-add, rounded once, is what tells it
// from a multiply and an add, each rounded.
//
// A line is example.<function>:<operands>; its value has the result and APSR
// (or FPSCR) as the function left them, and its bytes the result.

#import "devprobe.h"
#import "generated_example.h"

#include <string.h>

DP_CASE(example_generated, abi) {
    static const char *const adds[] = {"adds_arm", "adds_thumb", "adds_arm_inst", "adds_thumb_inst"};
    // 7 + -2, a carry out; INT_MAX + 1, an overflow; INT_MIN + INT_MIN, both
    // and zero.
    static const uint32_t pairs[][2] = {{7, 0xfffffffe}, {0x7fffffff, 1}, {0x80000000, 0x80000000}};
    for (size_t i = 0; i < sizeof adds / sizeof adds[0]; i++) {
        const DPGenEntry *e = DPGenFind(dpgen_example_table, dpgen_example_count, adds[i]);
        for (size_t j = 0; j < sizeof pairs / sizeof pairs[0]; j++) {
            char name[96];
            snprintf(name, sizeof name, "example.%s:0x%08x,0x%08x", adds[i], pairs[j][0], pairs[j][1]);
            if (!e) {
                DPSkip(c, name, "not in the table");
                continue;
            }
            DPGenFrame f;
            memset(&f, 0, sizeof f);
            f.r[1] = pairs[j][0];
            f.r[2] = pairs[j][1];
            DPGenCall(e, &f);
            DPReport(c, name, YES, DPHex(&f.outR[0], 4),
                     DPJObject(@"r0", DPJHex32(f.outR[0]), @"apsr", DPJHex32(f.outApsr),
                               @"thumb", DPJBool(e->flags & DPGenThumb), nil));
        }
    }

    // The Thumb one called by its name, as a case that knows the function
    // calls it: the linker makes the BL of ARM code a BLX into Thumb.
    {
        DPGenFrame f;
        memset(&f, 0, sizeof f);
        f.r[1] = pairs[0][0];
        f.r[2] = pairs[0][1];
        dpgen_example_adds_thumb(&f);
        DPReport(c, "example.adds_thumb.byName:0x00000007,0xfffffffe", YES, DPHex(&f.outR[0], 4),
                 DPJObject(@"r0", DPJHex32(f.outR[0]), @"apsr", DPJHex32(f.outApsr), nil));
    }

    // s0 = -1 + (1 + 2^-23) * (1 - 2^-24): 2^-24 - 2^-47 exactly, which a
    // single holds (0x337fffff); the product rounded first is 1, and the sum 0.
    static const char *const fmas[] = {"vfma_arm", "vfma_thumb"};
    for (size_t i = 0; i < sizeof fmas / sizeof fmas[0]; i++) {
        char name[96];
        snprintf(name, sizeof name, "example.%s:-1,1+2^-23,1-2^-24", fmas[i]);
        const DPGenEntry *e = DPGenFind(dpgen_example_table, dpgen_example_count, fmas[i]);
        if (!e) {
            DPSkip(c, name, "not in the table");
            continue;
        }
        DPGenFrame f;
        memset(&f, 0, sizeof f);
        f.fpscrClear = DP_FPSCR_FLAGS;
        const uint32_t s[3] = {0xbf800000, 0x3f800001, 0x3f7fffff};
        memcpy(f.d, s, sizeof s);
        DPGenCall(e, &f);
        uint32_t r;
        memcpy(&r, f.outD, sizeof r);
        DPReport(c, name, YES, DPHex(&r, 4),
                 DPJObject(@"s0", DPJHex32(r), @"fpscr", DPJHex32(f.fpscr), @"after", DPJHex32(f.outFpscr), nil));
    }
}

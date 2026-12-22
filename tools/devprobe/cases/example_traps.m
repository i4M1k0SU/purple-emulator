// The example of a trap case (DP_TRAP_CASE: a build of traps alone runs it,
// build.py --traps): a body that returns, the permanently undefined
// instruction of each state (cases/tables/example.py), and a read of the
// null page. Each is a step, so that a process that dies in one -- Purple
// Emulator stops a session at an undefined instruction rather than raising
// SIGILL -- goes on after it when it is launched again.
//
// A line is example.trap.<what>; its value is {"trap": ...} as DPJTrap says
// it, the pc measured from the function that ran and an address from the
// frame it was given.

#import "devprobe.h"
#import "generated_example.h"

#include <string.h>

static void returns(void *arg) { (void)arg; }

static void readsTheNullPage(void *arg) {
    (void)arg;
    volatile const uint32_t *p = (volatile const uint32_t *)(uintptr_t)0x10;
    (void)*p;
}

DP_TRAP_CASE(example_traps, behaviour) {
    DPTrap(c, "example.trap.returns", returns, NULL);
    static const char *const udfs[] = {"udf_arm", "udf_thumb"};
    for (size_t i = 0; i < sizeof udfs / sizeof udfs[0]; i++) {
        char name[64];
        snprintf(name, sizeof name, "example.trap.%s", udfs[i]);
        const DPGenEntry *e = DPGenFind(dpgen_example_table, dpgen_example_count, udfs[i]);
        if (!e) {
            DPSkip(c, name, "not in the table");
            continue;
        }
        DPGenFrame f;
        memset(&f, 0, sizeof f);
        DPTrapState r;
        if (!DPTrapCall(c, name, &r, (void (*)(void *))DPGenFunction(e), &f)) continue;
        DPReport(c, name, r.returned != 0, nil, DPJObject(@"trap", DPJTrap(&r, DPGenCode(e), &f), nil));
    }
    DPTrap(c, "example.trap.read:0x10", readsTheNullPage, NULL);
}

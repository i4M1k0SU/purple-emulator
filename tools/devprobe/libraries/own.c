// The app's own libraries that cases/libc_own_library.m opens as it runs: made
// twice of this, one and two (OWN_NUMBER), which define the same names, as the
// modules of one game do. No Objective-C in them.
#include <stdlib.h>

// The app's: a library that calls back into the program that opened it.
extern void devprobe_own_library_says(int number, const char *what);

static int g_calls;           // zero as it is loaded
int own_value = 40 + OWN_NUMBER;

__attribute__((constructor)) static void begins(void) { devprobe_own_library_says(OWN_NUMBER, "begins"); }
__attribute__((destructor)) static void ends(void) { devprobe_own_library_says(OWN_NUMBER, "ends"); }
static void atExit(void) { devprobe_own_library_says(OWN_NUMBER, "atexit"); }

int own_number(void) { return OWN_NUMBER; }
int own_calls(void) { return ++g_calls; }
void own_asks_for_its_end(void) { atexit(atExit); }
#if OWN_NUMBER == 1
int own_only_one(void) { return 100; }
#endif

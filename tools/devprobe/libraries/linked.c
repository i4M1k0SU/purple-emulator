// A library of the app's that links another, one: see own.c.
extern void devprobe_own_library_says(int number, const char *what);
extern int own_number(void);

__attribute__((constructor)) static void begins(void) { devprobe_own_library_says(3, "begins"); }
__attribute__((destructor)) static void ends(void) { devprobe_own_library_says(3, "ends"); }

int linked_asks(void) { return 10 * own_number(); }

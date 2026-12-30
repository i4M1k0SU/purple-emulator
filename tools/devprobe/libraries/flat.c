// A library whose names are looked for by name alone (-flat_namespace), as
// libtool made a loadable module: built three times, flat1 to flat3, with the
// same names. What it asks goes through pointers: a call to a function of its
// own today's linker settles itself, and leaves to dyld where one points.
#ifndef FLAT_NUMBER
#error "which of the three it is"
#endif

int flat_cell = FLAT_NUMBER;
int *flat_where = &flat_cell;
int flat_reads(void) { return *flat_where; }

// The app has one of this name as well.
int flat_and_the_apps(void) { return FLAT_NUMBER; }
int (*flat_whose)(void) = flat_and_the_apps;
int flat_asks_the_apps(void) { return flat_whose(); }

#if FLAT_NUMBER == 1
int flat_only_one(void) { return 100; }
#elif FLAT_NUMBER == 3
// Of the first library alone.
extern int flat_only_one(void) __attribute__((weak_import));
int flat_asks_the_first(void) { return flat_only_one ? flat_only_one() : -2; }
#endif

// The libraries an app ships and opens itself with dlopen, as it runs: what a
// handle finds, whose names are seen, when a library begins and ends, and what
// is left of one that was let go of. They are tools/devprobe/libraries/, in the
// bundle's Own directory.
//
// Each question is asked in a library's own order: `linked` links `one`, so it
// comes last of the three without classes.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>

#import "devprobe.h"

static NSMutableArray *g_said;

__attribute__((used, visibility("default"))) void devprobe_own_library_says(int number, const char *what) {
    [g_said addObject:[NSString stringWithFormat:@"%d %s", number, what]];
}

static NSString *said(void) {
    NSString *all = g_said.count ? [g_said componentsJoinedByString:@", "] : @"nothing";
    [g_said removeAllObjects];
    return all;
}

static void forget(void) {
    [g_said removeAllObjects];
}

static NSString *path(NSString *name) {
    return [[NSBundle mainBundle].bundlePath stringByAppendingFormat:@"/Own/%@.dylib", name];
}

static int asks(void *handle, const char *name) {
    int (*fn)(void) = handle || name ? (int (*)(void))dlsym(handle, name) : NULL;
    return fn ? fn() : -1;
}

// dlerror's words, without the path of this bundle.
static NSString *why(void) {
    const char *words = dlerror();
    if (!words) return @"none";
    NSString *s = [[NSString stringWithUTF8String:words] stringByReplacingOccurrencesOfString:@"/private/var" withString:@"/var"];
    return [s stringByReplacingOccurrencesOfString:[NSBundle mainBundle].bundlePath withString:@"APP"];
}

static NSString *isThere(NSString *name) {
    void *there = dlopen(path(name).fileSystemRepresentation, RTLD_NOLOAD | RTLD_NOW);
    if (!there) return @"gone";
    dlclose(there);
    return @"there";
}

DP_CASE(own_library, behaviour) {
    g_said = [NSMutableArray array];
    // Before anything is opened.
    DPReport(c, "own.before.name", dlsym(RTLD_DEFAULT, "own_number") == NULL, nil,
             DPJBool(dlsym(RTLD_DEFAULT, "own_number") != NULL));
    DPReport(c, "own.before.class", YES, nil, DPJBool(NSClassFromString(@"DPClassOfALibrary") != nil));
    (void)dlerror();
    void *early = dlopen(path(@"one").fileSystemRepresentation, RTLD_NOLOAD | RTLD_NOW);
    DPReport(c, "own.before.noload", early == NULL, nil, DPJObject(@"opened", DPJBool(early != NULL), @"why", DPJStr(why()), nil));

    // One, by RTLD_LOCAL; and once more.
    void *one = dlopen(path(@"one").fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    DPReport(c, "own.one.opens", one != NULL, nil, DPJObject(@"said", DPJStr(said()), @"why", DPJStr(why()), nil));
    if (!one) return;
    DPReport(c, "own.one.number", asks(one, "own_number") == 1, nil, DPJInt(asks(one, "own_number")));
    int *value = (int *)dlsym(one, "own_value");
    DPReport(c, "own.one.value", value && *value == 41, nil, DPJInt(value ? *value : -1));
    void *again = dlopen(path(@"one").fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    DPReport(c, "own.one.again", again == one, nil, DPJObject(@"same", DPJBool(again == one), @"said", DPJStr(said()), nil));
    DPReport(c, "own.one.local.seen", YES, nil, DPJBool(dlsym(RTLD_DEFAULT, "own_only_one") != NULL));
    DPReport(c, "own.one.finds.libc", dlsym(one, "malloc") != NULL, nil, DPJBool(dlsym(one, "malloc") != NULL));
    (void)dlerror();
    const BOOL none = dlsym(one, "own_no_such_name") == NULL;
    NSString *words = why();
    const NSRange comma = [words rangeOfString:@", own_no_such_name"];
    DPReport(c, "own.one.no.such.name", none, nil,
             DPJStr(comma.length && [words hasPrefix:@"dlsym(0x"] ? [@"dlsym(HANDLE" stringByAppendingString:[words substringFromIndex:comma.location]] : words));
    void *(*volatile lookUp)(void *, const char *) = dlsym;
    const BOOL noneAnywhere = lookUp(RTLD_DEFAULT, "own_no_such_name") == NULL;
    NSString *anywhere = why();
    const BOOL noneNext = lookUp(RTLD_NEXT, "own_no_such_name") == NULL;
    DPReport(c, "own.no.such.name", noneAnywhere && noneNext, nil,
             DPJObject(@"by RTLD_DEFAULT", DPJStr(anywhere), @"by RTLD_NEXT", DPJStr(why()), nil));
    Dl_info info = {0};
    void *fn = dlsym(one, "own_calls");
    const int found = dladdr(fn, &info);
    DPReport(c, "own.one.dladdr", found != 0, nil,
             DPJObject(@"file", DPJStr(info.dli_fname ? [NSString stringWithUTF8String:info.dli_fname].lastPathComponent : @"none"),
                       @"name", DPJStr(info.dli_sname ? [NSString stringWithUTF8String:info.dli_sname] : @"none"),
                       @"its own address", DPJBool(info.dli_saddr == fn), nil));

    // Two, which has the same names, by RTLD_GLOBAL.
    void *two = dlopen(path(@"two").fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL);
    DPReport(c, "own.two.opens", two != NULL && two != one, nil, DPJStr(said()));
    DPReport(c, "own.two.numbers", YES, nil,
             DPJObject(@"one", DPJInt(asks(one, "own_number")), @"two", DPJInt(asks(two, "own_number")),
                       @"any", DPJInt(asks(RTLD_DEFAULT, "own_number")), nil));

    // What a library keeps, how often it must be let go of, and how it begins again.
    asks(one, "own_calls");
    asks(one, "own_calls");
    if (value) *value = 7;
    asks(one, "own_asks_for_its_end");
    const int once = dlclose(one);
    DPReport(c, "own.close.once", YES, nil,
             DPJObject(@"answers", DPJInt(once), @"is", DPJStr(isThere(@"one")), @"calls", DPJInt(asks(one, "own_calls")),
                       @"said", DPJStr(said()), nil));
    const int twice = dlclose(one);
    NSString *atEnd = said();
    DPReport(c, "own.close.twice", YES, nil,
             DPJObject(@"answers", DPJInt(twice), @"is", DPJStr(isThere(@"one")), @"said", DPJStr(atEnd), nil));
    one = dlopen(path(@"one").fileSystemRepresentation, RTLD_NOW);
    value = one ? (int *)dlsym(one, "own_value") : NULL;
    DPReport(c, "own.reopened", one != NULL, nil,
             DPJObject(@"calls", DPJInt(one ? asks(one, "own_calls") : -1), @"value", DPJInt(value ? *value : -1),
                       @"said", DPJStr(said()), nil));
    dlclose(one);
    forget();

    // One that links another.
    void *linked = dlopen(path(@"linked").fileSystemRepresentation, RTLD_NOW);
    DPReport(c, "own.linked.opens", linked != NULL, nil,
             DPJObject(@"said", DPJStr(said()), @"why", DPJStr(why()), @"one is", DPJStr(isThere(@"one")), nil));
    if (linked) {
        DPReport(c, "own.linked.asks", asks(linked, "linked_asks") == 10, nil, DPJInt(asks(linked, "linked_asks")));
        DPReport(c, "own.linked.finds.the.others", YES, nil, DPJInt(asks(linked, "own_number")));
        dlclose(linked);
        atEnd = said();
        DPReport(c, "own.linked.closed", YES, nil,
                 DPJObject(@"said", DPJStr(atEnd), @"is", DPJStr(isThere(@"linked")), @"one is", DPJStr(isThere(@"one")), nil));
    }

    // By dyld's words for the places, and by less than a path.
    NSMutableDictionary *ways = [NSMutableDictionary dictionary];
    for (NSString *way in @[@"@executable_path/Own/one.dylib", @"@loader_path/Own/one.dylib", @"one.dylib", @"Own/one.dylib"]) {
        void *by = dlopen(way.UTF8String, RTLD_NOW);
        ways[way] = by ? DPJInt(asks(by, "own_number")) : DPJStr(@"refused");
        if (by) dlclose(by);
    }
    forget();
    DPReport(c, "own.ways", YES, nil,
             DPJObject(@"executable_path", ways[@"@executable_path/Own/one.dylib"], @"loader_path", ways[@"@loader_path/Own/one.dylib"],
                       @"leaf", ways[@"one.dylib"], @"relative", ways[@"Own/one.dylib"], nil));
    (void)dlerror();
    void *missing = dlopen([path(@"no-such") fileSystemRepresentation], RTLD_NOW);
    DPReport(c, "own.missing", missing == NULL, nil, DPJStr(why()));
    const int nothing = dlclose(NULL);
    NSString *closed = why();
    DPReport(c, "own.close.nothing", YES, nil, DPJObject(@"zero", DPJBool(nothing == 0), @"why", DPJStr(closed), nil));

    // One with a class in it.
    void *classes = dlopen(path(@"classes").fileSystemRepresentation, RTLD_NOW);
    DPReport(c, "own.classes.opens", classes != NULL, nil, DPJObject(@"said", DPJStr(said()), @"why", DPJStr(why()), nil));
    if (!classes) return;
    Class made = NSClassFromString(@"DPClassOfALibrary");
    DPReport(c, "own.classes.class", made != Nil, nil, DPJStr([[[made alloc] init] description] ?: @"none"));
    asks(classes, "classes_calls");
    dlclose(classes);
    atEnd = said();
    NSString *left = isThere(@"classes");
    DPReport(c, "own.classes.closed", YES, nil,
             DPJObject(@"said", DPJStr(atEnd), @"is", DPJStr(left),
                       @"class", DPJBool(NSClassFromString(@"DPClassOfALibrary") != Nil), nil));
    classes = dlopen(path(@"classes").fileSystemRepresentation, RTLD_NOW);
    DPReport(c, "own.classes.reopened", classes != NULL, nil,
             DPJObject(@"said", DPJStr(said()), @"calls", DPJInt(classes ? asks(classes, "classes_calls") : -1), nil));
}

// Three whose names are looked for by name alone, all with the same ones: which
// library's variable each finds as its own, whose function where the app has one
// of the name, and what the third finds of the first's.
__attribute__((used, visibility("default"))) int flat_and_the_apps(void) { return 50; }

static NSString *finds(void *handle) {
    if (!handle) return why();
    return [NSString stringWithFormat:@"%d, %d, %d", asks(handle, "flat_reads"), asks(handle, "flat_asks_the_apps"),
                                      asks(handle, "flat_asks_the_first")];
}

DP_CASE(own_flat, behaviour) {
    void *(^opens)(int, int) = ^(int number, int mode) {
        NSString *name = [NSString stringWithFormat:@"flat%d", number];
        return dlopen(path(name).fileSystemRepresentation, RTLD_NOW | mode);
    };
    void *one = opens(1, RTLD_GLOBAL), *two = opens(2, RTLD_GLOBAL);
    DPReport(c, "own.flat.global", one && two, nil,
             DPJObject(@"the first", DPJStr(finds(one)), @"the second", DPJStr(finds(two)), nil));
    if (one) dlclose(one);
    void *three = opens(3, RTLD_GLOBAL);
    DPReport(c, "own.flat.first.gone", three != NULL, nil,
             DPJObject(@"the second", DPJStr(finds(two)), @"the third", DPJStr(finds(three)), nil));
    if (two) dlclose(two);
    if (three) dlclose(three);
    one = opens(1, RTLD_LOCAL);
    two = opens(2, RTLD_LOCAL);
    three = opens(3, RTLD_GLOBAL);
    DPReport(c, "own.flat.local", one && two && three, nil,
             DPJObject(@"the first", DPJStr(finds(one)), @"the second", DPJStr(finds(two)), @"a global third",
                       DPJStr(finds(three)), nil));
    if (one) dlclose(one);
    if (two) dlclose(two);
    if (three) dlclose(three);
}

// A tweak's whole shape, in C: hook a method, call through to what was there.
//
// Theos compiles %hook/%orig into exactly this -- one MSHookMessageEx per
// hooked method in a constructor, a replacement function, and a saved IMP the
// replacement tail-calls. Built and injected the same way inject_alert.c is;
// see build.sh.
//
// -[UIWindow makeKeyAndVisible] because it is a *host* class's method: the
// guest never implements it, so `old` is not a guest address and cannot be
// one, and the class already has an implementation of its own, so installing
// over it is a replacement rather than an addition. Those are the two things
// a hook on a framework class needs that a hook on the app's own does not.

typedef struct objc_object* id;
typedef struct objc_selector* SEL;
typedef void (*IMP)(void);

extern id objc_getClass(const char* name);
extern SEL sel_registerName(const char* name);
extern id objc_msgSend(id self, SEL op, ...);
extern void objc_msgSend_stret(void);
extern void NSLog(id format, ...);
extern void MSHookMessageEx(id cls, SEL sel, IMP hook, IMP* old);

static id str(const char* utf8) {
    return ((id (*)(id, SEL, const char*))objc_msgSend)(
        objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), utf8);
}

static IMP orig_make_key;

static void hooked_make_key(id self, SEL _cmd) {
    NSLog(str("inject_hook: -[UIWindow makeKeyAndVisible] hook entered"));
    if (orig_make_key) {
        ((void (*)(id, SEL))orig_make_key)(self, _cmd);
        NSLog(str("inject_hook: came back from the original"));
    } else {
        NSLog(str("inject_hook: nothing to call through"));
    }
}

static IMP orig_set_title;

// A second one that returns through a value and takes an argument, because a
// hook that only ever runs void/no-argument methods proves less than it looks.
static void hooked_set_title(id self, SEL _cmd, id title) {
    NSLog(str("inject_hook: -[UIViewController setTitle:] hook entered"));
    if (orig_set_title) ((void (*)(id, SEL, id))orig_set_title)(self, _cmd, title);
    NSLog(str("inject_hook: setTitle: came back from the original"));
}

// And one whose return does not fit in a register. On armv7 a struct wider
// than a word comes back through a hidden first argument, so %orig for this
// one is an objc_msgSend_stret-shaped call and the trap has to know it --
// getting that wrong puts the selector where the return buffer goes. CGRect
// is four CGFloats, and CGFloat is `float` at 32 bits.
typedef struct { float x, y, w, h; } Rect;

static IMP orig_status_bar;

static Rect hooked_status_bar(id self, SEL _cmd) {
    Rect r = {0, 0, 0, 0};
    if (orig_status_bar) r = ((Rect (*)(id, SEL))orig_status_bar)(self, _cmd);
    NSLog(str("inject_hook: statusBarFrame came back %d x %d"), (int)r.w,
          (int)r.h);
    return r;
}

// And the other way a tweak hooks, which is the one a Theos build without
// CydiaSubstrate uses: walk the class's own method list, take the entry whose
// name equals the selector *by pointer*, keep its IMP and put your own in its
// place. No MobileSubstrate anywhere. Both halves of that are things this
// bridge has to get right and did not -- the selector had to be the same
// address by both routes, and the IMP kept has to be something %orig can
// actually call rather than a send that would find the replacement again.
extern void* class_copyMethodList(id cls, unsigned int* out);
extern SEL method_getName(void* m);
extern IMP method_getImplementation(void* m);
extern void method_setImplementation(void* m, IMP imp);
extern void free(void* p);

static IMP orig_set_hidden;

static void hooked_set_hidden(id self, SEL _cmd, signed char hidden) {
    NSLog(str("inject_hook: -[UIWindow setHidden:] hook entered (substrate-free)"));
    if (orig_set_hidden) ((void (*)(id, SEL, signed char))orig_set_hidden)(self, _cmd, hidden);
    NSLog(str("inject_hook: setHidden: came back from the original"));
}

// The whole of Logos' internal generator, in the order it does it.
static int swizzle(const char* cls_name, const char* sel_name, IMP with, IMP* orig) {
    id cls = objc_getClass(cls_name);
    SEL want = sel_registerName(sel_name);
    if (!cls || !want) return 0;
    unsigned int n = 0;
    void** list = (void**)class_copyMethodList(cls, &n);
    void* found = 0;
    for (unsigned int i = 0; list && i < n; ++i) {
        if (method_getName(list[i]) == want) found = list[i];
    }
    if (list) free(list);
    if (!found) return 0;
    *orig = method_getImplementation(found);
    method_setImplementation(found, with);
    return 1;
}

__attribute__((constructor)) static void install(void) {
    NSLog(str("inject_hook: the constructor ran"));
    MSHookMessageEx(objc_getClass("UIWindow"),
                    sel_registerName("makeKeyAndVisible"),
                    (IMP)hooked_make_key, &orig_make_key);
    MSHookMessageEx(objc_getClass("UIViewController"),
                    sel_registerName("setTitle:"),
                    (IMP)hooked_set_title, &orig_set_title);
    MSHookMessageEx(objc_getClass("UIApplication"),
                    sel_registerName("statusBarFrame"),
                    (IMP)hooked_status_bar, &orig_status_bar);
    {
        const int ok = swizzle("UIWindow", "setHidden:",
                               (IMP)hooked_set_hidden, &orig_set_hidden);
        NSLog(str("inject_hook: substrate-free swizzle of -[UIWindow setHidden:] = %d"),
              ok);
    }
    NSLog(str("inject_hook: hooks installed"));
    // Sent from here rather than waited for, so that the struct-return path is
    // exercised whether or not the app this is injected into asks.
    id app = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("UIApplication"),
                                             sel_registerName("sharedApplication"));
    Rect r = ((Rect (*)(id, SEL))objc_msgSend_stret)(
        app, sel_registerName("statusBarFrame"));
    NSLog(str("inject_hook: the send saw %d x %d"), (int)r.w, (int)r.h);
}

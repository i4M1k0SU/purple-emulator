// A dylib that says it is here, injected into an app that never asked for it.
//
// Built for armv7 against a hand-written libSystem stub, because the modern
// SDK ships no armv7 libraries and ld refuses to make a dylib without one.
// Nothing here is resolved by a real dyld: Purple Emulator's loader turns
// every undefined symbol into a trap its bridge answers, which is why a
// freestanding object with the right undefined names is a working guest
// library.
//
// Everything goes through objc_msgSend by hand. On armv7 that is an ordinary
// AAPCS call, so a cast to the right prototype is all a call site needs.

typedef struct objc_object* id;
typedef struct objc_selector* SEL;

extern id objc_getClass(const char* name);
extern SEL sel_registerName(const char* name);
extern id objc_msgSend(id self, SEL op, ...);
extern void NSLog(id format, ...);

static id send0(id r, const char* s) {
    return ((id (*)(id, SEL))objc_msgSend)(r, sel_registerName(s));
}

static id str(const char* utf8) {
    return ((id (*)(id, SEL, const char*))objc_msgSend)(
        objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), utf8);
}

// UIAlertView rather than UIAlertController, because this era's apps raise one
// and Purple Emulator substitutes it with a real host alert -- so the
// injection is visible on the launcher's own window, at the launcher's own
// resolution, which is exactly the thing being tested.
__attribute__((constructor)) static void announce(void) {
    NSLog(str("injected: the constructor ran"));
    id alert = send0(objc_getClass("UIAlertView"), "alloc");
    alert = ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
        alert, sel_registerName(
                   "initWithTitle:message:delegate:cancelButtonTitle:otherButtonTitles:"),
        str("injected"),
        str("This dylib was loaded from mods/<id>/dylib before the app's own code."),
        (id)0, str("OK"), (id)0);
    send0(alert, "show");
}

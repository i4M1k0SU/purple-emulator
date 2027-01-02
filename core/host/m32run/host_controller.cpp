// Part of core/host/m32run.cpp: what --host-controller makes before an image is bound.
//
// This host has no UIKit. A UIViewController of the host's that does the three things a check asks of one: takes the
// initialiser the bridge gives a controller the guest only allocated, is sent a title, and asks the guest below it for
// an orientation, from the host's side, as UIKit does.
static void makeHostController() {
    Class made = objc_allocateClassPair(objc_getClass("NSObject"), "UIViewController", 0);
    if (!made) return;
    class_addIvar(made, "initialised", sizeof(long), 3, "q");
    class_addMethod(made, sel_registerName("initWithNibName:bundle:"),
                    reinterpret_cast<IMP>(+[](id self, SEL, id, id) -> id {
                        Ivar at = class_getInstanceVariable(objc_getClass("UIViewController"), "initialised");
                        ++*reinterpret_cast<long*>(reinterpret_cast<char*>(self) + ivar_getOffset(at));
                        return self;
                    }),
                    "@32@0:8@16@24");
    class_addMethod(made, sel_registerName("init"),
                    reinterpret_cast<IMP>(+[](id self, SEL) -> id {
                        return reinterpret_cast<id (*)(id, SEL, id, id)>(objc_msgSend)(
                            self, sel_registerName("initWithNibName:bundle:"), nullptr, nullptr);
                    }),
                    "@16@0:8");
    class_addMethod(made, sel_registerName("setTitle:"), reinterpret_cast<IMP>(+[](id, SEL, id) {}), "v24@0:8@16");
    class_addMethod(made, sel_registerName("uikitAsksFor:"),
                    reinterpret_cast<IMP>(+[](id self, SEL, int way) -> int {
                        return reinterpret_cast<signed char (*)(id, SEL, int)>(objc_msgSend)(
                            self, sel_registerName("shouldAutorotateToInterfaceOrientation:"), way);
                    }),
                    "i20@0:8i16");
    objc_registerClassPair(made);
}

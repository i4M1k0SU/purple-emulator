// Part of core/host/m32run.cpp: main's probe --takendown.
        if (do_takendown) {
            hdr("a view taken out of its superview");
            // A class whose -removeFromSuperview does what UIKit's does -- it
            // retains and autoreleases the view -- and one whose superview
            // held the view's only count, for an app of each SDK: when each is
            // gone, by the guest's own messages. A mark goes with the view.
            static bool s_gone;
            struct Callee {
                static id message(id o, const char* sel) {
                    return reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(o, sel_registerName(sel));
                }
                static void out(id self, SEL) { message(message(self, "retain"), "autorelease"); }
                static void outOfItsOwner(id self, SEL sel) { out(self, sel), message(self, "release"); }
                static void raises(id self, SEL sel) {
                    out(self, sel);
                    reinterpret_cast<void (*)(id, SEL, CFStringRef, CFStringRef)>(objc_msgSend)(
                        reinterpret_cast<id>(objc_getClass("NSException")), sel_registerName("raise:format:"),
                        CFSTR("Ios32TakenDown"), CFSTR("refused"));
                }
                static void dealloc(id self, SEL sel) {
                    s_gone = true;
                    IMP above = class_getMethodImplementation(objc_getClass("NSObject"), sel);
                    reinterpret_cast<void (*)(id, SEL)>(above)(self, sel);
                }
            };
            auto make = [](const char* name, IMP out) {
                Class c = objc_allocateClassPair(objc_getClass("NSObject"), name, 0);
                class_addMethod(c, sel_registerName("removeFromSuperview"), out, "v@:");
                objc_registerClassPair(c);
                return c;
            };
            Class mark = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32TakenDownMark", 0);
            class_addMethod(mark, sel_registerName("dealloc"), (IMP)Callee::dealloc, "v@:");
            objc_registerClassPair(mark);
            const uint32_t scratch = 0xC0B00000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x8000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            Interpreter probe(img, memory, loader);
            auto call = [&](const char* symbol, uint32_t a, uint32_t b, uint32_t c) {
                probe.cpu().r[0] = a, probe.cpu().r[1] = b, probe.cpu().r[2] = c;
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                bridge.dispatch(probe, loader.importIndexForTrap(loader.trapForSymbol(symbol)));
                return probe.cpu().r[0];
            };
            // The guest's class below each, since a framework's object has a
            // count of the bridge's own.
            auto below = [&](const char* name, IMP out) {
                Class c = make(name, out);
                snprintf(reinterpret_cast<char*>(memory.host(scratch)), 64, "%sGuest", name);
                const uint32_t theirs = call("_objc_allocateClassPair", bridge.handleFor((void*)c), scratch, 0);
                call("_objc_registerClassPair", theirs, 0, 0);
                return theirs;
            };
            const uint32_t own = below("Ios32TakenDown", (IMP)Callee::out);
            const uint32_t lent = below("Ios32TakenDownLent", (IMP)Callee::outOfItsOwner);
            const uint32_t bad = below("Ios32TakenDownBad", (IMP)Callee::raises);
            auto send = [&](uint32_t to, const char* sel) {
                return call("_objc_msgSend", to, bridge.guestSelector(sel), 0);
            };
            for (double sdk : {0.0, 4.2, 4.3, 5.0, 9.0}) {
                setGuestLinkedSdk(sdk);
                printf("  built against %.1f:", sdk);
                for (uint32_t cls : {own, lent, bad}) {
                    id pool = Callee::message(Callee::message(reinterpret_cast<id>(objc_getClass("NSAutoreleasePool")), "alloc"), "init");
                    const uint32_t view = send(send(cls, "alloc"), "init");
                    id with = Callee::message(reinterpret_cast<id>(mark), "new");
                    objc_setAssociatedObject(static_cast<id>(bridge.objectFor(view)), &s_gone, with, OBJC_ASSOCIATION_RETAIN);
                    Callee::message(with, "release");
                    s_gone = false;
                    send(view, "removeFromSuperview");
                    const bool in_it = s_gone;
                    if (cls != lent) send(view, "release");
                    const bool released = s_gone;
                    Callee::message(pool, "drain");
                    printf(" %s;", in_it ? "gone in the send" : released ? "gone at the release"
                                                             : s_gone ? "gone at the pool" : "still there");
                }
                printf("\n");
            }
            setGuestLinkedSdk(0);
            return 0;
        }

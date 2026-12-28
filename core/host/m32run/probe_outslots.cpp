// Part of core/host/m32run.cpp: main's probe --outslots.
        if (do_outslots) {
            hdr("a slot the callee may answer through");
            // An error or a second answer, sent as a guest sends one: the
            // address of a word of its own, with something in it already. The
            // callees are methods of a class made here, once with a signature
            // libffi is handed and once with one that has a CGFloat and so goes
            // through NSInvocation; a method of the guest's own, called by an
            // override of it in a class below the guest's, as key-value
            // observing makes one; and two C functions, one of the generated
            // bridges and one written by hand.
            struct Callee {
                static void* object() { return (void*)CFSTR("an object"); }
                static signed char leaves(void*, SEL, long, void**) { return 1; }
                static signed char nils(void*, SEL, long, void** out) { return *out = nullptr, 1; }
                static signed char answers(void*, SEL, long, void** out) { return *out = object(), 1; }
                static signed char leavesD(void*, SEL, double, void**) { return 1; }
                static signed char nilsD(void*, SEL, double, void** out) { return *out = nullptr, 1; }
                static signed char answersD(void*, SEL, double, void** out) { return *out = object(), 1; }
                static signed char passesOn(id self, SEL sel, int n, void** out) {
                    IMP guests = class_getMethodImplementation(class_getSuperclass(object_getClass(self)), sel);
                    return reinterpret_cast<signed char (*)(id, SEL, int, void**)>(guests)(self, sel, n, out);
                }
                static signed char passesOnD(id self, SEL sel, double n, void** out) {
                    IMP guests = class_getMethodImplementation(class_getSuperclass(object_getClass(self)), sel);
                    return reinterpret_cast<signed char (*)(id, SEL, double, void**)>(guests)(self, sel, n, out);
                }
                static signed char counts(void*, SEL, long, unsigned long* out) { return *out = 7, 1; }
                static signed char countsNot(void*, SEL, long, unsigned long*) { return 1; }
            };
            Class callee = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32OutSlots", 0);
            objc_registerClassPair(callee);
            Class meta = object_getClass(reinterpret_cast<id>(callee));
            class_addMethod(meta, sel_registerName("leaves:out:"), (IMP)Callee::leaves, "c@:q^@");
            class_addMethod(meta, sel_registerName("nils:out:"), (IMP)Callee::nils, "c@:q^@");
            class_addMethod(meta, sel_registerName("answers:out:"), (IMP)Callee::answers, "c@:q^@");
            class_addMethod(meta, sel_registerName("leavesD:out:"), (IMP)Callee::leavesD, "c@:d^@");
            class_addMethod(meta, sel_registerName("nilsD:out:"), (IMP)Callee::nilsD, "c@:d^@");
            class_addMethod(meta, sel_registerName("answersD:out:"), (IMP)Callee::answersD, "c@:d^@");
            class_addMethod(meta, sel_registerName("counts:out:"), (IMP)Callee::counts, "c@:q^Q");
            class_addMethod(meta, sel_registerName("countsNot:out:"), (IMP)Callee::countsNot, "c@:q^Q");

            const uint32_t scratch = 0xC0B00000u, sealed = 0xC0B10000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x8000, kProtRead | kProtWrite, &perr) ||
                !memory.mapRange(sealed, 0x4000, kProtRead, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            Interpreter probe(img, memory, loader);
            const uint32_t slot = scratch + 0x100, sp = scratch + 0x7000;
            const uint32_t held = bridge.handleFor((void*)CFSTR("held before"));
            auto call = [&](const char* symbol, const std::vector<uint32_t>& words) {
                for (size_t i = 0; i < words.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = words[i];
                    else memory.write<uint32_t>(sp + 4 * static_cast<uint32_t>(i - 4), words[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
                BridgeResult br =
                    bridge.dispatch(probe, loader.importIndexForTrap(loader.trapForSymbol(symbol)));
                if (!br.handled) printf("  %s: %s\n", symbol, br.error.c_str());
                return br.handled;
            };
            // What the guest's word is after a call that found `before` there.
            auto after = [&](uint32_t before) -> std::string {
                const uint32_t now = memory.read<uint32_t>(slot);
                if (now == before) return "left";
                if (now == before + 1) return "one more";
                if (!now) return "nil";
                char hex[16];
                snprintf(hex, sizeof hex, "%#x", now);
                CFTypeRef o = now < 0x10000 ? nullptr : (CFTypeRef)bridge.objectFor(now);
                if (!o) return hex;
                if (CFGetTypeID(o) == CFErrorGetTypeID()) return "an error";
                return CFEqual(o, Callee::object()) ? "the object" : "another object";
            };
            // The slot's word before: nil, one that names nothing, an object.
            auto each = [&](const char* what, const std::function<bool()>& made) {
                printf("  %s:", what);
                for (uint32_t before : {0u, 1u, held}) {
                    memory.write<uint32_t>(slot, before);
                    printf(" %s;", made() ? after(before).c_str() : "refused");
                }
                printf("\n");
            };
            uint32_t receiver = bridge.handleFor((void*)callee);
            auto send = [&](const char* sel, uint32_t out) {
                return call("_objc_msgSend", {receiver, bridge.guestSelector(sel), 0, out}) &&
                       (probe.cpu().r[0] & 0xff) == 1;
            };
            for (const char* sel : {"leaves:out:", "nils:out:", "answers:out:", "leavesD:out:", "nilsD:out:",
                                    "answersD:out:", "counts:out:", "countsNot:out:"})
                each(sel, [&] { return send(sel, slot); });
            // One the guest cannot write, and one that is nowhere.
            printf("  a slot that cannot be written: %s %s %s %s\n",
                   send("leaves:out:", sealed) ? "answered" : "refused",
                   send("leaves:out:", 0xFFFF0100u) ? "answered" : "refused",
                   send("leavesD:out:", sealed) ? "answered" : "refused",
                   send("leavesD:out:", 0xFFFF0100u) ? "answered" : "refused");
            // A guest's methods, which add one to the word they find: _more of
            // the image this is run with.
            uint32_t text_at = scratch + 0x200;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            auto ask = [&](const char* symbol, const std::vector<uint32_t>& words) {
                return call(symbol, words) ? probe.cpu().r[0] : 0;
            };
            const uint32_t theirs = ask("_objc_allocateClassPair", {bridge.handleFor((void*)objc_getClass("NSObject")),
                                                                    text("Ios32OutSlotsGuest"), 0});
            for (uint32_t i = 0; i < img.exportCount(); ++i) {
                if (std::string_view(img.str(img.exports()[i].sym_off)) != "_more") continue;
                ask("_class_addMethod",
                    {theirs, bridge.guestSelector("more:out:"), img.exports()[i].addr, text("c@:i^@")});
                ask("_class_addMethod",
                    {theirs, bridge.guestSelector("moreD:out:"), img.exports()[i].addr, text("c@:f^@")});
            }
            ask("_objc_registerClassPair", {theirs});
            receiver = ask("_objc_msgSend", {theirs, bridge.guestSelector("alloc")});
            receiver = ask("_objc_msgSend", {receiver, bridge.guestSelector("init")});
            Class below = objc_allocateClassPair(static_cast<Class>(bridge.objectFor(theirs)),
                                                 "NSKVONotifying_Ios32OutSlotsGuest", 0);
            class_addMethod(below, sel_registerName("more:out:"), (IMP)Callee::passesOn, "c@:i^@");
            class_addMethod(below, sel_registerName("moreD:out:"), (IMP)Callee::passesOnD, "c@:d^@");
            objc_registerClassPair(below);
            object_setClass(static_cast<id>(bridge.objectFor(receiver)), below);
            for (const char* sel : {"more:out:", "moreD:out:"}) each(sel, [&] { return send(sel, slot); });
            // And an invocation the guest is handed to forward, which says
            // where the answer goes.
            const uint32_t cell = bridge.wideArgSlot(3);
            bridge.lendWideArgSlot(cell, slot);
            using Signature = id (*)(Class, SEL, const char*);
            using Make = id (*)(Class, SEL, id);
            using Set = void (*)(id, SEL, void*, long);
            id invocation = reinterpret_cast<Make>(objc_msgSend)(
                objc_getClass("NSInvocation"), sel_registerName("invocationWithMethodSignature:"),
                reinterpret_cast<Signature>(objc_msgSend)(objc_getClass("NSMethodSignature"),
                                                          sel_registerName("signatureWithObjCTypes:"), "c@:q^@"));
            void* at = memory.host(cell);
            reinterpret_cast<Set>(objc_msgSend)(invocation, sel_registerName("setArgument:atIndex:"), &at, 3);
            auto asked = [&] {
                ask("_objc_msgSend", {bridge.handleFor((void*)invocation), bridge.guestSelector("getArgument:atIndex:"),
                                      scratch + 0x80, 3});
                return memory.read<uint32_t>(scratch + 0x80);
            };
            const bool lent = asked() == slot;
            bridge.lendWideArgSlot(cell, 0);
            printf("  an invocation's argument: %s, and after the call %s\n",
                   lent ? "the guest's own slot" : "another word", asked() == cell ? "the address it is" : "another word");
            auto url = [&](CFStringRef path) {
                return bridge.handleFor((void*)CFURLCreateWithFileSystemPath(nullptr, path, kCFURLPOSIXPathStyle, false));
            };
            const uint32_t there = url(CFSTR("/")), nowhere = url(CFSTR("/ios32-nowhere/at-all"));
            each("CFURLResourceIsReachable, there", [&] { return call("_CFURLResourceIsReachable", {there, slot}); });
            each("CFURLResourceIsReachable, not there",
                 [&] { return call("_CFURLResourceIsReachable", {nowhere, slot}); });
            auto data = [&](const char* text) {
                return bridge.handleFor(
                    (void*)CFDataCreate(nullptr, reinterpret_cast<const UInt8*>(text), static_cast<CFIndex>(strlen(text))));
            };
            const uint32_t good = data("<plist version=\"1.0\"><string>s</string></plist>"), bad = data("<plist");
            each("CFPropertyListCreateWithData, whole",
                 [&] { return call("_CFPropertyListCreateWithData", {0, good, 0, 0, slot}); });
            each("CFPropertyListCreateWithData, cut short",
                 [&] { return call("_CFPropertyListCreateWithData", {0, bad, 0, 0, slot}); });
            // Two of Foundation's own. The loading system's words for a file
            // that is not there, with no response written as nil; and the one
            // call of these that writes nil where it succeeds.
            const uint32_t response = scratch + 0x180;
            const uint32_t request = ask("_objc_msgSend", {bridge.handleFor((void*)objc_getClass("NSURLRequest")),
                                                           bridge.guestSelector("requestWithURL:"), nowhere});
            memory.write<uint32_t>(slot, 1);
            memory.write<uint32_t>(response, 1);
            ask("_objc_msgSend", {bridge.handleFor((void*)objc_getClass("NSURLConnection")),
                                  bridge.guestSelector("sendSynchronousRequest:returningResponse:error:"), request,
                                  response, slot});
            auto why = (CFErrorRef)bridge.objectFor(memory.read<uint32_t>(slot));
            char domain[64] = "";
            if (why) CFStringGetCString(CFErrorGetDomain(why), domain, sizeof domain, kCFStringEncodingUTF8);
            printf("  a file that is not there: %s %ld, the response %s\n", domain,
                   why ? static_cast<long>(CFErrorGetCode(why)) : 0,
                   memory.read<uint32_t>(response) ? "left" : "nil");
            receiver = bridge.handleFor((void*)objc_getClass("NSDataDetector"));
            memory.write<uint32_t>(slot, 1);
            const bool made = ask("_objc_msgSend", {receiver, bridge.guestSelector("dataDetectorWithTypes:error:"),
                                                    32, 0, slot});
            printf("  a data detector: %s, %s\n", made ? "made" : "not made", after(1).c_str());
            return 0;
        }

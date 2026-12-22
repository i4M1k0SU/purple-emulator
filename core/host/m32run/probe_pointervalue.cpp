// Part of core/host/m32run.cpp: main's probe --pointervalue.
        if (do_pointervalue) {
            hdr("a pointer of the guest's that comes back to it");
            // A word of the guest's that goes out as a pointer -- a `^v`
            // argument -- goes as an address in the window, base + word, so
            // that the callee can read through it. Where it comes back --
            // -pointerValue of what +valueWithPointer: made of it, its
            // -getValue:, a struct's pointer field, an invocation's argument,
            // a `void **` filled, a pointer answered through NSInvocation --
            // the guest is to be handed the word again, which is the
            // address's distance from the base. Its low 32 bits are that only
            // where the base's are zero, which a Mac's mmap happens to give;
            // run with IOS32_GUEST_MEMORY_SKEW and they are not. A host
            // pointer outside the window still comes back as its low half,
            // as it always did. Each send is made as the guest makes it, to
            // objc_msgSend's trap.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0600000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            const uint32_t plain =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            if (plain == UINT32_MAX) {
                printf("  this image imports no objc_msgSend\n");
                return 1;
            }
            const uint32_t back = scratch + 0x7f00;
            // r0 after the send, or 0xDEADBEEF where it was not answered.
            auto send = [&](uint32_t self, const char* sel, uint32_t r2, uint32_t r3) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEFu;
                probe.cpu().r[0] = self;
                probe.cpu().r[1] = bridge.guestSelector(sel);
                probe.cpu().r[2] = r2;
                probe.cpu().r[3] = r3;
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                const BridgeResult br = bridge.dispatch(probe, plain);
                return br.handled && probe.cpu().pc() == back ? probe.cpu().r[0] : 0xDEADBEEFu;
            };
            auto num = [&](const char* what, bool v) { printf("  %-56s %d\n", what, v ? 1 : 0); };
            // A place for an answer of four bytes, with 0xAA behind it.
            const uint32_t out = scratch + 0x700;
            auto fresh = [&] {
                for (uint32_t k = 0; k < 16; ++k) memory.write<uint8_t>(out + k, 0xAA);
            };

            const uint64_t base = reinterpret_cast<uintptr_t>(memory.base());
            printf("  %-56s %#llx\n", "the window's base, its low half",
                   static_cast<unsigned long long>(base & 0xFFFFFFFFu));
            printf("  %-56s %#llx\n", "...the skew it was given",
                   static_cast<unsigned long long>(memory.skew()));

            // A word of the guest's, mapped and holding something, as a
            // structure on its heap would be.
            const uint32_t word = scratch + 0x1230;
            memory.write<uint32_t>(word, 0x600DF00Du);
            const uint32_t value_class = bridge.handleFor((void*)objc_getClass("NSValue"));

            // ---- +valueWithPointer: and what comes back of it
            const uint32_t made = send(value_class, "valueWithPointer:", word, 0);
            num("+valueWithPointer: answers a value (1)", made && made != 0xDEADBEEFu);
            using PtrOf = const void* (*)(void*, SEL);
            void* const made_obj = bridge.objectFor(made);
            num("...which this side holds as base + the word (1)",
                made_obj && reinterpret_cast<PtrOf>(objc_msgSend)(
                                made_obj, sel_registerName("pointerValue")) == memory.host(word));
            num("-pointerValue: the guest's word (1)", send(made, "pointerValue", 0, 0) == word);
            fresh();
            send(made, "getValue:", out, 0);
            num("-getValue: writes the word (1)", memory.read<uint32_t>(out) == word);
            num("...and nothing past its four bytes (1)", memory.read<uint8_t>(out + 4) == 0xAA);
            const uint32_t again = send(value_class, "valueWithPointer:", word, 0);
            const uint32_t other = send(value_class, "valueWithPointer:", word + 8, 0);
            num("two values of one pointer are equal (1)",
                (send(made, "isEqual:", again, 0) & 0xFF) == 1);
            num("...and one of another pointer is not (1)",
                (send(made, "isEqual:", other, 0) & 0xFF) == 0);

            // ---- a host pointer outside the window: its low half, as before
            static const uint32_t not_the_guests = 0;
            using MakePtr = void* (*)(void*, SEL, const void*);
            void* const outside = reinterpret_cast<MakePtr>(objc_msgSend)(
                (void*)objc_getClass("NSValue"), sel_registerName("valueWithPointer:"),
                &not_the_guests);
            const uint32_t low = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(&not_the_guests));
            num("a host pointer's -pointerValue: its low half, as before (1)",
                send(bridge.handleFor(outside), "pointerValue", 0, 0) == low);
            fresh();
            send(bridge.handleFor(outside), "getValue:", out, 0);
            num("...and its -getValue: (1)", memory.read<uint32_t>(out) == low);

            // ---- a struct with a pointer in it, made by this side
            {
                struct {
                    const void* p;
                    int32_t n;
                } s = {memory.host(word), 7};
                using MakeBytes = void* (*)(void*, SEL, const void*, const char*);
                void* sv = reinterpret_cast<MakeBytes>(objc_msgSend)(
                    (void*)objc_getClass("NSValue"), sel_registerName("valueWithBytes:objCType:"),
                    &s, "{?=^vi}");
                fresh();
                send(bridge.handleFor(sv), "getValue:", out, 0);
                num("a struct's pointer field: the word (1)", memory.read<uint32_t>(out) == word);
                num("...the int after it (1)", memory.read<uint32_t>(out + 4) == 7);
                num("...and nothing past its eight bytes (1)", memory.read<uint8_t>(out + 8) == 0xAA);
            }

            // ---- an invocation's pointer argument, set and read by the guest
            {
                using Sig = void* (*)(void*, SEL, const char*);
                using Inv = void* (*)(void*, SEL, void*);
                using GetArg = void (*)(void*, SEL, void*, long);
                void* sig = reinterpret_cast<Sig>(objc_msgSend)(
                    (void*)objc_getClass("NSMethodSignature"),
                    sel_registerName("signatureWithObjCTypes:"), "v@:^v");
                void* inv = sig ? reinterpret_cast<Inv>(objc_msgSend)(
                                      (void*)objc_getClass("NSInvocation"),
                                      sel_registerName("invocationWithMethodSignature:"), sig)
                                : nullptr;
                const uint32_t h = bridge.handleFor(inv);
                const uint32_t in = scratch + 0x780;
                memory.write<uint32_t>(in, word);
                send(h, "setArgument:atIndex:", in, 2);
                const void* held = nullptr;
                if (inv) {
                    reinterpret_cast<GetArg>(objc_msgSend)(inv, sel_registerName("getArgument:atIndex:"),
                                                           &held, 2);
                }
                num("an invocation's pointer argument is base + the word here (1)",
                    held == memory.host(word));
                fresh();
                send(h, "getArgument:atIndex:", out, 2);
                num("...and the word when the guest reads it (1)", memory.read<uint32_t>(out) == word);
            }

            // ---- a `void **` filled, and a pointer answered, by methods of
            // this side's: the libffi path and NSInvocation's (a float in the
            // arguments sends it there)
            {
                static const void* fill = nullptr;
                using Imp = void (*)(void);
                Class cls = objc_allocateClassPair(objc_getClass("NSObject"),
                                                   "Ios32ProbePointerValue", 0);
                auto add = [&](const char* name, Imp imp, const char* enc) {
                    class_addMethod(cls, sel_registerName(name), reinterpret_cast<IMP>(imp), enc);
                };
                add("ios32Fill:", reinterpret_cast<Imp>(+[](void*, SEL, const void** to) {
                        if (to) *to = fill;
                    }),
                    "v24@0:8^^v16");
                add("ios32Fill:scaled:", reinterpret_cast<Imp>(+[](void*, SEL, const void** to, float) {
                        if (to) *to = fill;
                    }),
                    "v28@0:8^^v16f24");
                add("ios32PointerScaled:",
                    reinterpret_cast<Imp>(+[](void*, SEL, float) -> const void* { return fill; }),
                    "^v20@0:8f16");
                objc_registerClassPair(cls);
                using Make = void* (*)(void*, SEL);
                const uint32_t obj = bridge.handleFor(reinterpret_cast<Make>(objc_msgSend)(
                    reinterpret_cast<Make>(objc_msgSend)((void*)cls, sel_registerName("alloc")),
                    sel_registerName("init")));
                const float half = 0.5f;
                uint32_t half_bits;
                memcpy(&half_bits, &half, 4);

                fill = memory.host(word);
                fresh();
                memory.write<uint32_t>(out, 0);
                send(obj, "ios32Fill:", out, 0);
                num("a `void **` filled in the window: the word (1)", memory.read<uint32_t>(out) == word);
                num("...and nothing past the slot's four bytes (1)", memory.read<uint8_t>(out + 4) == 0xAA);
                fresh();
                memory.write<uint32_t>(out, 0);
                send(obj, "ios32Fill:scaled:", out, half_bits);
                num("...and through NSInvocation (1)", memory.read<uint32_t>(out) == word);
                num("a pointer answered through NSInvocation: the word (1)",
                    send(obj, "ios32PointerScaled:", half_bits, 0) == word);

                fill = &not_the_guests;
                fresh();
                memory.write<uint32_t>(out, 0);
                send(obj, "ios32Fill:", out, 0);
                num("a `void **` filled outside it: the low half, as before (1)",
                    memory.read<uint32_t>(out) == low);
                num("...and answered through NSInvocation (1)",
                    send(obj, "ios32PointerScaled:", half_bits, 0) == low);
            }
            return 0;
        }

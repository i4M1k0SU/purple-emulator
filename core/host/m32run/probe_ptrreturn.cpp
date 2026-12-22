// Part of core/host/m32run.cpp: main's probe --ptrreturn.
        if (do_ptrreturn) {
            hdr("a pointer a guest's method answers a framework with");
            // A framework calls a method of the guest's that returns a
            // pointer: -bytes of a class under NSData, a C string, a context,
            // a selector. What the guest returns is a word of its own -- an
            // offset into its window, a token, the address of a selector's
            // name -- and the caller on this side reads through what it is
            // given. So it is given the window's base plus the word, the
            // object a token stands for, the selector the name registers,
            // and null for null: the rule a guest's arguments travel by. See
            // the pointer return in trampolineCall.
            //
            // The methods are guest code, each `ldr r0, [pc]; bx lr` over the
            // word it answers, put on host classes under NSData with
            // class_replaceMethod as a guest's own are. Each is called once
            // from here first, through a pointer: code outside an image is
            // lowered in the instruction set the arrival names, and a method
            // entered from a trampoline names none. Every
            // pointer is compared before anything is read through it, and
            // what would read through a wrong one is not asked: a build in
            // which the word arrives bare says so and ends in order.
            const uint32_t scratch = 0xC0F00000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            Interpreter probe(img, memory, loader);
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0xDEADBEEFu;
                return probe.cpu().r[0];
            };
            uint32_t text_at = scratch + 0x2000;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            auto num = [&](const char* what, bool v) {
                printf("  %-36s %d\n", what, v ? 1 : 0);
            };

            // What the methods answer with.
            static const char kBytes[] = "0123456789abcdef";
            const uint32_t buf = scratch + 0x1000;
            memcpy(memory.host(buf), kBytes, 16);
            const uint32_t name = text("a name of the guest's");
            CFStringRef held = CFStringCreateWithCString(nullptr, "held by a token",
                                                         kCFStringEncodingUTF8);
            const uint32_t token = bridge.handleFor((void*)held);
            const uint32_t action = bridge.guestSelector("probeTarget:");

            // The methods: `ldr r0, [pc]; bx lr; .word answer`, sixteen
            // bytes apart, and -length as `mov r0, #n; bx lr`.
            uint32_t code_at = scratch;
            auto answers = [&](uint32_t word) {
                const uint32_t at = code_at;
                memory.write<uint32_t>(at, 0xe59f0000u);
                memory.write<uint32_t>(at + 4, 0xe12fff1eu);
                memory.write<uint32_t>(at + 8, word);
                code_at += 16;
                return at;
            };
            auto counts = [&](uint8_t n) {
                const uint32_t at = code_at;
                memory.write<uint32_t>(at, 0xe3a00000u | n);
                memory.write<uint32_t>(at + 4, 0xe12fff1eu);
                code_at += 16;
                return at;
            };
            const uint32_t length_fn = counts(16), empty_fn = counts(0);
            const uint32_t bytes_fn = answers(buf), name_fn = answers(name);
            const uint32_t token_fn = answers(token), action_fn = answers(action);
            const uint32_t null_fn = answers(0);
            // The one way code outside an image is run at all; see
            // noteCodeCopiedOutOfAnImage.
            noteCodeCopiedOutOfAnImage(scratch, code_at - scratch);
            for (uint32_t fn = scratch; fn < code_at; fn += 16) {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = scratch + 0x7000;
                const StopReason r = probe.callPointer(fn, {0}, 1000);
                if (r != StopReason::Returned) {
                    printf("  the guest's code at %#x did not run: %s\n", fn, stopReasonName(r));
                    return 1;
                }
            }

            Class data_class = objc_getClass("NSData");
            Class full = objc_allocateClassPair(data_class, "Ios32PtrReturnData", 0);
            Class empty = objc_allocateClassPair(data_class, "Ios32PtrReturnEmpty", 0);
            if (!full || !empty) {
                printf("  the host classes could not be made\n");
                return 1;
            }
            objc_registerClassPair(full);
            objc_registerClassPair(empty);
            auto replace = [&](Class cls, const char* sel, uint32_t fn, const char* types) {
                call("_class_replaceMethod", {bridge.handleFor((void*)cls),
                                              bridge.guestSelector(sel), fn, text(types)});
            };
            replace(full, "length", length_fn, "I8@0:4");
            replace(full, "bytes", bytes_fn, "r^v8@0:4");
            replace(full, "probeName", name_fn, "r*8@0:4");
            replace(full, "probeContext", token_fn, "^v8@0:4");
            replace(full, "probeAction", action_fn, ":8@0:4");
            replace(full, "probeNothing", null_fn, "^v8@0:4");
            replace(empty, "length", empty_fn, "I8@0:4");
            replace(empty, "bytes", bytes_fn, "r^v8@0:4");

            using Make = void* (*)(void*, SEL);
            using Ask = const void* (*)(void*, SEL);
            auto make = [&](Class cls) {
                void* o = reinterpret_cast<Make>(objc_msgSend)((void*)cls, sel_registerName("alloc"));
                return reinterpret_cast<Make>(objc_msgSend)(o, sel_registerName("init"));
            };
            void* object = make(full);
            void* nothing = make(empty);
            auto ask = [&](void* o, const char* sel) {
                return reinterpret_cast<Ask>(objc_msgSend)(o, sel_registerName(sel));
            };
            const uint8_t* const host_buf = memory.host(buf);

            // ---- a framework's sends
            const void* got = ask(object, "bytes");
            const bool whole = got == host_buf;
            num("-bytes: the buffer, here (1)", whole);
            num("...not the guest's bare word (1)",
                got != reinterpret_cast<const void*>(static_cast<uintptr_t>(buf)));
            // Foundation reading through it. Asked only of a pointer that
            // can be read.
            {
                char copy[17] = {};
                bool equal = false;
                if (whole) {
                    reinterpret_cast<void (*)(void*, SEL, void*, unsigned long)>(objc_msgSend)(
                        object, sel_registerName("getBytes:length:"), copy, 16ul);
                    CFDataRef same = CFDataCreate(nullptr, (const UInt8*)kBytes, 16);
                    equal = reinterpret_cast<bool (*)(void*, SEL, const void*)>(objc_msgSend)(
                        object, sel_registerName("isEqualToData:"), same);
                    CFRelease(same);
                }
                num("-getBytes:length: copies them (1)", whole && !memcmp(copy, kBytes, 16));
                num("-isEqualToData: compares them (1)", equal);
            }
            {
                const void* s = ask(object, "probeName");
                const bool here = s == memory.host(name);
                num("a C string: read (1)",
                    here && !strcmp(static_cast<const char*>(s), "a name of the guest's"));
            }
            num("a token: its object (1)", ask(object, "probeContext") == held);
            num("a selector: the one registered (1)",
                ask(object, "probeAction") == (const void*)sel_registerName("probeTarget:"));
            num("null: null (1)", ask(object, "probeNothing") == nullptr);

            // ---- the guest's own sends of the same methods
            // A send that finds a method of the guest's leaves the processor
            // at its first instruction, as objc_msgSend's jump does; the
            // method is then run from there.
            auto send = [&](void* o, const char* sel) {
                probe.cpu().pc() = 0;
                uint32_t r0 = call("_objc_msgSend", {bridge.handleFor(o), bridge.guestSelector(sel)});
                const uint32_t at = probe.cpu().pc() & ~1u;
                if (at >= scratch && at < code_at) {
                    const uint32_t self = probe.cpu().r[0], cmd = probe.cpu().r[1];
                    if (probe.callPointer(at, {self, cmd}, 1000) != StopReason::Returned)
                        return 0xDEADBEEFu;
                    r0 = probe.cpu().r[0];
                }
                return r0;
            };
            // The guest's method is the one asked, so an empty data answers
            // what its method says and not null.
            num("the guest's send, empty: its word (1)", send(nothing, "bytes") == buf);
            num("the guest's send of the token (1)", send(object, "probeContext") == token);
            num("the guest's send of null (1)", send(object, "probeNothing") == 0);
            // These reach a build without the conversion through a copy made
            // from the bare word.
            num("the guest's send: its word (1)", whole && send(object, "bytes") == buf);
            num("CFDataGetBytePtr: its word (1)",
                whole && call("_CFDataGetBytePtr", {bridge.handleFor(object)}) == buf);

            CFRelease((CFTypeRef)object);
            CFRelease((CFTypeRef)nothing);
            CFRelease(held);
            return 0;
        }

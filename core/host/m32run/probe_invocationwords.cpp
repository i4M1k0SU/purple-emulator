// Part of core/host/m32run.cpp: main's probe --invocation-words.
        if (do_invocationwords) {
            hdr("an invocation given a word that is no object");
            // Filled in and sent as a guest does it, for a method that takes
            // two objects and answers the second as a number: _second of the
            // image this is run with, a guest's own, and one of a class made
            // here, which stands for a framework's.
            static void* s_given;
            struct Callee {
                static unsigned second(void*, SEL, void*, void* b) { return s_given = b, 1; }
            };
            const char* const types = "I@:@@";
            Class theirs = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32InvocationWords", 0);
            class_addMethod(theirs, sel_registerName("first:second:"), (IMP)Callee::second, types);
            objc_registerClassPair(theirs);

            const uint32_t scratch = 0xC0B00000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x8000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            Interpreter probe(img, memory, loader);
            auto ask = [&](const char* symbol, const std::vector<uint32_t>& words) {
                for (size_t i = 0; i < words.size(); ++i) probe.cpu().r[i] = words[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, loader.importIndexForTrap(loader.trapForSymbol(symbol)));
                if (!br.handled) printf("  %s: %s\n", symbol, br.error.c_str());
                return br.handled ? probe.cpu().r[0] : 0;
            };
            auto send = [&](uint32_t to, const char* sel, uint32_t a = 0, uint32_t b = 0) {
                return ask("_objc_msgSend", {to, bridge.guestSelector(sel), a, b});
            };
            auto named = [&](const char* cls) { return bridge.handleFor((void*)objc_getClass(cls)); };
            auto text = [&](uint32_t at, const char* s) { return memcpy(memory.host(at), s, strlen(s) + 1), at; };
            const uint32_t ours =
                ask("_objc_allocateClassPair", {named("NSObject"), text(scratch, "Ios32InvocationWordsGuest"), 0});
            for (uint32_t i = 0; i < img.exportCount(); ++i) {
                if (std::string_view(img.str(img.exports()[i].sym_off)) == "_second")
                    ask("_class_addMethod", {ours, bridge.guestSelector("first:second:"), img.exports()[i].addr,
                                             text(scratch + 0x40, types)});
            }
            ask("_objc_registerClassPair", {ours});
            const uint32_t guest = send(send(ours, "alloc"), "init");
            const uint32_t framework = send(send(named("Ios32InvocationWords"), "alloc"), "init");
            const uint32_t signature = send(named("NSMethodSignature"), "signatureWithObjCTypes:", scratch + 0x40);
            const uint32_t cell = scratch + 0x80, out = scratch + 0x90;
            memory.write<uint32_t>(scratch + 0x100, 0x3ff00000u);  // a number, where an isa would be
            const uint32_t object = send(send(named("NSObject"), "alloc"), "init");

            auto put = [&](uint32_t invocation, uint32_t word, uint32_t at) {
                memory.write<uint32_t>(cell, word);
                send(invocation, "setArgument:atIndex:", cell, at);
            };
            auto made = [&](uint32_t target) {
                const uint32_t v = send(named("NSInvocation"), "invocationWithMethodSignature:", signature);
                send(v, "setTarget:", target);
                memory.write<uint32_t>(cell, bridge.guestSelector("first:second:"));
                send(v, "setSelector:", memory.read<uint32_t>(cell));
                put(v, object, 2);
                return v;
            };
            auto read = [&](uint32_t invocation) {
                memory.write<uint32_t>(out, 0xDEADBEEF);
                send(invocation, "getArgument:atIndex:", out, 3);
                return memory.read<uint32_t>(out);
            };
            auto answer = [&](uint32_t invocation) {
                memory.write<uint32_t>(out, 0xDEADBEEF);
                send(invocation, "getReturnValue:", out);
                return memory.read<uint32_t>(out);
            };
            auto say = [&](uint32_t got, uint32_t word) {
                printf(" %s", got == word ? "the word" : !got ? "nil" : got == object ? "the object" : "another word");
            };
            const std::pair<const char*, uint32_t> words[] = {
                {"an address in the guest's memory", scratch + 0x100}, {"a small number", 5},
                {"a number", 0x40006}, {"an address nothing is at", 0x7f123456}};
            for (auto& [what, word] : words) {
                printf("  %s:", what);
                uint32_t v = made(guest);
                put(v, word, 3);
                say(read(v), word);
                send(v, "invoke");
                say(answer(v), word);
                put(v, object, 3);
                send(v, "invoke");
                say(answer(v), word);
                put(v, word, 3);
                send(v, "invokeWithTarget:", guest);
                say(answer(v), word);
                send(v, "retainArguments");
                say(read(v), word);
                put(v, word, 3);
                say(read(v), word);
                v = made(framework);
                put(v, word, 3);
                send(v, "invoke");
                printf(", a framework's method %s\n", s_given ? "something" : "nil");
            }
            // A timer sends -retainArguments itself.
            const uint32_t v = made(guest);
            put(v, scratch + 0x100, 3);
            using Timer = id (*)(Class, SEL, double, id, signed char);
            id timer = reinterpret_cast<Timer>(objc_msgSend)(
                objc_getClass("NSTimer"), sel_registerName("timerWithTimeInterval:invocation:repeats:"), 1000.0,
                static_cast<id>(bridge.objectFor(v)), 0);
            printf("  handed to a timer:");
            say(read(v), scratch + 0x100);
            send(v, "invoke");
            say(answer(v), scratch + 0x100);
            printf("\n  its class: %s\n", object_getClassName(static_cast<id>(bridge.objectFor(send(v, "class")))) &&
                                                   bridge.objectFor(send(v, "class")) == (void*)objc_getClass("NSInvocation")
                                               ? "NSInvocation"
                                               : "another");
            reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(timer, sel_registerName("invalidate"));
            return 0;
        }

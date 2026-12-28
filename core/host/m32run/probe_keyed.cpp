// Part of core/host/m32run.cpp: main's probe --keyed.
        if (do_keyed) {
            hdr("accessors that share a framework's names");
            // The image this is run with has the class: an NSOperation whose
            // -threadPriority is an object, where the framework's is a double,
            // and whose -queuePriority is a number as the framework's is.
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
            // One that reaches the guest's own code, which has to be run.
            auto own = [&](uint32_t to, const char* sel, uint32_t a = 0) {
                uint64_t answer = 0;
                std::string why;
                if (!bridge.callGuestPointer(loader.trapForSymbol("_objc_msgSend"), {to, bridge.guestSelector(sel), a}, {},
                                             &answer, &why))
                    printf("  %s: %s\n", sel, why.c_str());
                return static_cast<uint32_t>(answer);
            };
            auto yes = [](bool b) { return b ? "yes" : "no"; };
            memcpy(memory.host(scratch), "Ios32ProbeOutlets", 18);
            const uint32_t made = send(send(ask("_objc_getClass", {scratch}), "alloc"), "init");
            id theirs = static_cast<id>(bridge.objectFor(made));
            if (!theirs) return printf("  the image has no such class\n"), 1;
            const uint32_t outlet = send(send(bridge.handleFor((void*)objc_getClass("NSObject")), "alloc"), "init");
            id held = static_cast<id>(bridge.objectFor(outlet));
            auto string = [](const char* s) {
                return ((id (*)(Class, SEL, const char*))objc_msgSend)(objc_getClass("NSString"),
                                                                       sel_registerName("stringWithUTF8String:"), s);
            };
            auto keyed = [&](id value, const char* key) {
                ((void (*)(id, SEL, id, id))objc_msgSend)(theirs, sel_registerName("setValue:forKey:"), value, string(key));
            };
            auto valued = [&](const char* key) {
                return ((id (*)(id, SEL, id))objc_msgSend)(theirs, sel_registerName("valueForKey:"), string(key));
            };
            auto priority = [&] {
                return ((double (*)(id, SEL))objc_msgSend)(theirs, sel_registerName("threadPriority"));
            };
            keyed(held, "threadPriority");
            printf("  a value set by its key is the guest's to read: %s\n", yes(own(made, "threadPriority") == outlet));
            printf("  ...and is read by its key: %s\n", yes(valued("threadPriority") == held));
            printf("  the framework is answered by its own: %.1f", priority());
            ((void (*)(id, SEL, double))objc_msgSend)(theirs, sel_registerName("setThreadPriority:"), 0.25);
            printf(", and %.2f once it has set it\n", priority());
            printf("  ...and the guest's is as it was: %s\n", yes(own(made, "threadPriority") == outlet));
            own(made, "setThreadPriority:");
            printf("  the guest's own send reaches its own: %s\n", yes(!valued("threadPriority")));
            printf("  an accessor of the framework's kind is an override: %ld\n",
                   ((long (*)(id, SEL))objc_msgSend)(theirs, sel_registerName("queuePriority")));
            keyed(string("a name"), "name");
            printf("  another key is the framework's: %s\n",
                   yes(((signed char (*)(id, SEL, id))objc_msgSend)(valued("name"), sel_registerName("isEqual:"),
                                                                   string("a name"))));
            return 0;
        }

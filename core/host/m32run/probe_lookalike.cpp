// Part of core/host/m32run.cpp: main's probe --lookalike.
        if (do_lookalike) {
            hdr("an instance whose first word is a mapped address");
            // An instance begins with the host's class, eight bytes of which a
            // guest's object has four. Its low half is wherever the host's
            // allocator put the class, and here the guest's memory has what
            // reads as a class of Swift's at that address: a superclass, and
            // data with a name in it.
            const uint32_t scratch = 0xC0B00000u, name = scratch + 0x100, data = scratch + 0x200;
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
            memcpy(memory.host(name), "Ios32ProbeSeat", 15);
            const uint32_t made = ask("_objc_msgSend", {ask("_objc_getClass", {name}), bridge.guestSelector("alloc")});
            const uint32_t word = made ? memory.read<uint32_t>(made) : 0;
            // Mapped as part of the guest's heap, or not yet. One that falls
            // among the handles or on the first pages is no address to the
            // bridge either, and nothing can be put there.
            const bool placed = word >= 0x10000 && !bridge.isHandle(word);
            for (uint32_t at : {word, word + 20}) {
                if (!placed || memory.isMapped(at)) continue;
                if (!memory.mapRange(at & ~0xFFFu, 0x1000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
            }
            memcpy(memory.host(name), "Lookalike", 10);
            memory.write<uint32_t>(data + 4, 4);
            memory.write<uint32_t>(data + 8, 4);
            memory.write<uint32_t>(data + 16, name);
            const uint32_t record[5] = {0, bridge.handleFor((void*)objc_getClass("NSObject")), 0, 0, data | 1};
            if (placed) memcpy(memory.host(word), record, sizeof record);
            id theirs = static_cast<id>(bridge.objectFor(made));
            printf("  it is an instance of its own class: %s\n",
                   theirs && strstr(object_getClassName(theirs), "Ios32ProbeSeat") ? "yes" : "no");
            uint64_t seven = 0;
            std::string why;
            const bool ran = bridge.callGuestPointer(loader.trapForSymbol("_objc_msgSend"),
                                                     {made, bridge.guestSelector("seven")}, {}, &seven, &why);
            printf("  it answers its own method: %s\n", ran ? std::to_string(static_cast<uint32_t>(seven)).c_str() : why.c_str());
            return 0;
        }

// Part of core/host/m32run.cpp: main's probe --callbackwords.
        if (do_callbackwords) {
            hdr("the words a guest's callback is handed");
            // The first four are in r0-r3 and the rest on the stack, whichever
            // of callGuest's two lists they came in. A callback of a framework
            // with five -- a notification center's, whose fifth is the
            // userInfo -- had the fifth dropped where it was listed with the
            // others, and read what lay on its stack.
            //
            //   keep(p, ...):  the nine words after p, stored at p
            //   heard(center, observer, name, object, userInfo):
            //       observer[0] = userInfo; observer[1] = object;
            static const uint32_t kCode[] = {
                0xe8a0000e, 0xe89d000e, 0xe8a0000e,              // keep
                0xe28dc00c, 0xe89c000e, 0xe880000e, 0xe12fff1e,
                0xe59dc000, 0xe581c000, 0xe5813004, 0xe12fff1e,  // heard
            };
            const uint32_t scratch = 0xB6000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            memcpy(memory.host(scratch), kCode, sizeof kCode);
            noteCodeCopiedOutOfAnImage(scratch, sizeof kCode);
            const uint32_t keep = scratch, heard = scratch + 0x1c, at = scratch + 0x1000;
            // CFNotificationCenterAddObserver and the post, through their
            // traps, as a guest makes them.
            Interpreter probe(img, memory, loader);
            const uint32_t stack_top = scratch + 0x10000 - 256;
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs,
                            std::initializer_list<uint32_t> stack = {}) -> uint32_t {
                probe.cpu().sp() = stack_top;
                uint32_t i = 0;
                for (uint32_t v : regs) probe.cpu().r[i++] = v;
                i = 0;
                for (uint32_t v : stack) memory.write<uint32_t>(stack_top + 4 * i++, v);
                probe.cpu().lr() = 0;
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (!trap || idx == UINT32_MAX) return ~0u;
                probe.cpu().pc() = trap;
                return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : ~0u;
            };
            CFStringRef name = CFSTR("com.example.callbackwords");
            const void* one = CFSTR("one");
            CFDictionaryRef info = CFDictionaryCreate(nullptr, &one, &one, 1, &kCFTypeDictionaryKeyCallBacks,
                                                      &kCFTypeDictionaryValueCallBacks);
            const uint32_t name_at = bridge.handleFor((void*)name), info_at = bridge.handleFor((void*)info);
            const uint32_t object_at = bridge.handleFor((void*)one);
            const uint32_t center = call("_CFNotificationCenterGetLocalCenter", {});
            auto kept = [&](const char* label, const std::vector<uint32_t>& core, const std::vector<uint32_t>& stack) {
                memset(memory.host(at), 0, 0x40);
                std::string why;
                const bool ran = bridge.callGuestPointer(keep, core, stack, nullptr, &why);
                printf("  %s:", label);
                for (uint32_t i = 0; ran && i < 9; ++i) printf(" %u", memory.read<uint32_t>(at + 4 * i));
                printf("%s\n", ran ? "" : why.c_str());
            };
            kept("four and six for the stack", {at, 1, 2, 3}, {4, 5, 6, 7, 8, 9});
            kept("ten together", {at, 1, 2, 3, 4, 5, 6, 7, 8, 9}, {});
            kept("seven and three", {at, 1, 2, 3, 4, 5, 6}, {7, 8, 9});

            memset(memory.host(at), 0, 0x40);
            call("_CFNotificationCenterAddObserver", {center, at, heard, name_at}, {0, 4});
            call("_CFNotificationCenterPostNotification", {center, name_at, object_at, info_at}, {1});
            printf("  a notification's observer is handed its object and its userInfo: %s %s\n",
                   memory.read<uint32_t>(at + 4) == object_at ? "yes" : "NO",
                   memory.read<uint32_t>(at) == info_at ? "yes" : "NO");
            call("_CFNotificationCenterRemoveObserver", {center, at, 0, 0});
            CFRelease(info);
            return 0;
        }

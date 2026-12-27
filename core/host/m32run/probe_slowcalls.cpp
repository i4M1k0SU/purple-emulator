// Part of core/host/m32run.cpp: main's probe --slowcalls.
        if (do_slowcalls) {
            hdr("a holder whose every call is the host's work");
            // A guest call offers its turn at the end of a slice of steps and
            // at every 4096th trap, and both are clocks only for a guest whose
            // calls are short. A thread that has an engine's shaders built
            // makes few steps and few traps, each trap being the host's
            // compiler: for eight seconds one offered the turn once, and the
            // main thread, which waits two for a callback, was refused.
            //
            // The holder is a thread with a context of its own, in a guest
            // loop that sends one message of the host's until a word is set.
            // The message takes fifteen milliseconds, so the 4096th trap is a
            // minute away and the slice's end further. The main role then
            // wants the turn for a second, as a callback does.
            //
            // IOS32_NOTRAPOFFER=1 makes no offer at a trap at all, and is the
            // arm that has to see the main role refused.
            const uint32_t scratch = 0xC1000000u, span = 0x4000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            // A session is live from its first call that is not answered on a
            // fast path, and a guest call asks for a live one; see
            // session_live_.
            Interpreter mainp(img, memory, loader);
            mainp.cpu().sp() = scratch + span - 64;
            mainp.cpu().r[0] = bridge.handleFor(reinterpret_cast<id>(objc_getClass("NSObject")));
            mainp.cpu().r[1] = bridge.guestSelector("class");
            if (!bridge.dispatch(mainp, loader.importIndexForTrap(
                                            loader.trapForSymbol("_objc_msgSend"))).handled) {
                printf("  the main context would not start\n");
                return 1;
            }
            auto say = [](const char* what, const std::string& value) {
                printf("  %-26s  %s\n", what, value.c_str());
            };
            auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };
            Class slow = objc_allocateClassPair(
                reinterpret_cast<Class>(objc_getClass("NSObject")), "Ios32ProbeSlowHost", 0);
            static std::atomic<int> sends{0};
            void (*const dawdle)(id, SEL) = +[](id, SEL) {
                ++sends;
                usleep(15000);
            };
            class_addMethod(object_getClass(reinterpret_cast<id>(slow)),
                            sel_registerName("dawdle"), reinterpret_cast<IMP>(dawdle), "v@:");
            objc_registerClassPair(slow);
            const uint32_t send = loader.trapForSymbol("_objc_msgSend");
            const uint32_t flag = scratch + 0x1000;
            auto wide = [](uint32_t op, uint32_t rd, uint32_t v) {
                return op | (v & 0xF000u) << 4 | rd << 12 | (v & 0xFFFu);
            };
            // while (!*flag) [Ios32ProbeSlowHost dawdle];
            const uint32_t loop[] = {
                0xE92D4070u,                                        // push {r4, r5, r6, lr}
                0xE1A04000u, 0xE1A05001u, 0xE1A06002u,              // r4, r5, r6 = r0, r1, r2
                0xE1A00004u, 0xE1A01005u,                           // again: r0, r1 = r4, r5
                wide(0xE3000000u, 12, send & 0xFFFFu),              // r12 = the trap
                wide(0xE3400000u, 12, send >> 16),
                0xE12FFF3Cu,                                        // blx r12
                0xE5960000u, 0xE3500000u, 0x0AFFFFF7u,              // if (!*r6) goto again
                0xE8BD8070u,                                        // pop {r4, r5, r6, pc}
            };
            memcpy(memory.host(scratch), loop, sizeof loop);
            noteCodeCopiedOutOfAnImage(scratch, sizeof loop);
            bool ran = false;
            std::string why;
            std::thread holder([&] {
                armFaultStack();
                bridge.adoptCallbackContext();
                {
                    GuestTurn turn(bridge, -1.0);
                    uint64_t res = 0;
                    // The last argument is what says the code is ARM: see
                    // Interpreter::modeWitness.
                    ran = bridge.callGuest(scratch,
                                           {bridge.handleFor(slow), bridge.guestSelector("dawdle"),
                                            flag, scratch},
                                           {}, &res, &why);
                }
                bridge.releaseGuestContext();
            });
            for (int i = 0; i < 2000 && sends.load() < 3; ++i) usleep(1000);
            const int before = sends.load();
            const auto asked = std::chrono::steady_clock::now();
            bool got = false;
            {
                GuestTurn t(bridge, 1.0);
                got = t.held();
            }
            const double took =
                std::chrono::duration<double>(std::chrono::steady_clock::now() - asked).count();
            const int after = sends.load();
            memory.write<uint32_t>(flag, 1);
            holder.join();
            say("the holder was sending", yes(before >= 3));
            say("the main thread got in", yes(got));
            say("...within five sends", yes(got && after - before <= 5));
            say("the holder's call ended", ran ? "well" : why);
            printf("  (the turn after %.0f ms and %d sends)\n", took * 1000, after - before);
            return 0;
        }

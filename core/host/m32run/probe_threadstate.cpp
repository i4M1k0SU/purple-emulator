// Part of core/host/m32run.cpp: main's probe --threadstate.
        if (do_threadstate) {
            hdr("a stopped thread's registers, in the form they were asked for in");
            // thread_get_state as a collector that stops its threads by port
            // asks it: about a thread that is parked, with flavour 1 and the
            // number of words it has room for. Seventeen is the registers
            // from the front of the buffer. Seventy is the whole of
            // arm_unified_thread_state_t, and the kernels of iOS 8 and later
            // answer that in the unified form: a header of two words that
            // says ARM_THREAD_STATE32 and seventeen, the registers after it,
            // the rest zero, and seventy for the count. A collector written
            // for that form reads the header before anything else and aborts
            // on one that does not say 9. Flavour 9 is the registers from the
            // front whatever the count.
            //
            // The thread is a guest thread whose body is the usleep trap, as
            // in --tstacks, and every question goes through dispatch, as a
            // guest's import arrives. Where sp sits is checked against the
            // thread's own registers: word 13 of the plain form and word 15 of
            // the unified one. IOS32_THREAD_STATE_UNIFIED=0 is the arm that
            // answers the plain form to all of them.
            printf("  Mach thread ports are %s\n",
                   ios32::machThreadsHonest() ? "the contexts' own" : "one constant (IOS32_MACHTHREADS)");
            {
                const char* v = getenv("IOS32_THREAD_STATE_UNIFIED");
                printf("  a count of 70 with flavour 1 is answered %s\n",
                       !(v && v[0] == '0') ? "in the unified form" : "as seventeen words");
            }
            const uint32_t sleep_trap = loader.trapForSymbol("_usleep");
            const uint32_t get_trap = loader.trapForSymbol("_thread_get_state");
            const uint32_t set_trap = loader.trapForSymbol("_thread_set_state");
            if (!sleep_trap || !get_trap || !set_trap) {
                printf("  no trap for the thread state questions\n");
                return 0;
            }
            constexpr uint32_t kBufWords = 150, kFill = 0xA5A5A5A5u;
            const uint32_t buf = bridge.libc().heap().alloc(kBufWords * 4);
            const uint32_t count_at = bridge.libc().heap().alloc(4);
            if (!buf || !count_at) {
                printf("  no memory for the state\n");
                return 0;
            }
            Interpreter probe(img, memory, loader);
            auto call = [&](uint32_t trap, uint32_t a0, uint32_t a1, uint32_t a2,
                            uint32_t a3) -> uint32_t {
                probe.cpu().r[0] = a0;
                probe.cpu().r[1] = a1;
                probe.cpu().r[2] = a2;
                probe.cpu().r[3] = a3;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(trap);
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0xDEADBEEFu;
                return probe.cpu().r[0];
            };
            constexpr uint32_t kSleepUs = 1500000;
            const uint32_t id = bridge.createThread(sleep_trap, kSleepUs);
            // Parked in its sleep: its registers are readable from then on.
            const CpuState* regs = nullptr;
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
            for (int i = 0; i < 400 && id && !(regs = bridge.machThreadRegisters(id)); ++i)
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            if (!regs) {
                printf("  the sleeper never parked\n");
                return 0;
            }
            const uint32_t sp = regs->r[13];
            printf("  the sleeper is parked with sp %#x\n", sp);
            auto ask = [&](const char* what, uint32_t flavour, uint32_t room) {
                for (uint32_t i = 0; i < kBufWords; ++i) memory.write<uint32_t>(buf + i * 4, kFill);
                memory.write<uint32_t>(count_at, room);
                const uint32_t kr = call(get_trap, id, flavour, buf, count_at);
                const uint32_t count = memory.read<uint32_t>(count_at);
                auto word = [&](uint32_t i) { return memory.read<uint32_t>(buf + i * 4); };
                // Where the stack pointer is: the first word that holds it,
                // of the two it could be.
                const char* sp_at = word(13) == sp ? "13" : word(15) == sp ? "15" : "neither";
                // What is behind the registers, up to the count answered and
                // then past it.
                const uint32_t state_end = word(13) == sp ? 17 : 19;
                bool rest_zero = count > state_end;
                for (uint32_t i = state_end; i < count && i < kBufWords; ++i)
                    if (word(i) != 0) rest_zero = false;
                bool beyond_kept = true;
                for (uint32_t i = count < state_end ? state_end : count; i < kBufWords; ++i)
                    if (word(i) != kFill) beyond_kept = false;
                printf("  %s: returned %u, count %u, first words %#x %#x, sp at word %s, "
                       "cpsr %#x, the rest %s, past the count %s\n",
                       what, kr, count, word(0), word(1), sp_at,
                       word(word(13) == sp ? 16 : 18),
                       count <= state_end ? "none" : rest_zero ? "zero" : "not zero",
                       beyond_kept ? "untouched" : "written");
            };
            ask("flavour 1, room for 17", 1, 17);
            ask("flavour 1, room for 70", 1, 70);
            ask("flavour 9, room for 70", 9, 70);
            ask("flavour 1, room for 144", 1, 144);
            ask("flavour 1, room for 16", 1, 16);
            // And back, in the form it came in: a word changed in the unified
            // state is the word the thread has. Only where that form was the
            // answer, since the same seventy words read from the front would
            // give the thread the header for its r0 and r11 for its sp.
            memory.write<uint32_t>(count_at, 70);
            const uint32_t kr = call(get_trap, id, 1, buf, count_at);
            if (kr == 0 && memory.read<uint32_t>(count_at) == 70 && memory.read<uint32_t>(buf) == 9 &&
                memory.read<uint32_t>(buf + 15 * 4) == sp) {
                constexpr uint32_t kMark = 0x7E57AB1Eu;
                const uint32_t r4 = regs->r[4];
                memory.write<uint32_t>(buf + (2 + 4) * 4, kMark);
                const uint32_t set = call(set_trap, id, 1, buf, 70);
                printf("  set in the unified form: returned %u, r4 is %s, sp is %s\n", set,
                       regs->r[4] == kMark ? "the word written" : "not the word written",
                       regs->r[13] == sp ? "kept" : "moved");
                // One that says it is the 64-bit state, which no thread has.
                memory.write<uint32_t>(buf + 0, 6);
                memory.write<uint32_t>(buf + 4, 68);
                printf("  set with a header that says the 64-bit state: returned %u\n",
                       call(set_trap, id, 1, buf, 70));
                // Put back as it was, in the plain form.
                memory.write<uint32_t>(count_at, 17);
                if (call(get_trap, id, 1, buf, count_at) == 0) {
                    memory.write<uint32_t>(buf + 4 * 4, r4);
                    call(set_trap, id, 1, buf, 17);
                }
                printf("  ...and put back in the plain form: r4 is %s\n",
                       regs->r[4] == r4 ? "its own again" : "not its own");
            } else {
                printf("  set in the unified form: not tried, the answer was not in it\n");
            }
            const auto t0 = std::chrono::steady_clock::now();
            while (!bridge.threadFinished(id) &&
                   std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count() <
                       4.0) {
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            }
            printf("  the sleeper finished: %s\n", bridge.threadFinished(id) ? "yes" : "no");
            return 0;
        }

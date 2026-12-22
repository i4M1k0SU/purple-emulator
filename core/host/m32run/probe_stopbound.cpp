// Part of core/host/m32run.cpp: main's probe --stopbound.
        if (do_stopbound) {
            hdr("a stop outlasts its bound while the thread that asked is at work");
            // thread_suspend has no bound on a device. The one a stopped
            // context has here is for a guest that goes on after the thread
            // that asked for the stop has died, and it used to run from the
            // stop: five seconds, and the context let itself go whoever was
            // still relying on it -- a collector part way through its marking
            // among them.
            //
            // Two askers, each a guest thread running a routine assembled
            // below, each stopping a thread that is asleep. The first stops
            // its thread and goes on running guest code for several bounds
            // before it lifts the stop: the stopped thread has to be stopped
            // still. The second stops its thread and ends without lifting
            // anything: that one has to be let go when the bound is up.
            // IOS32_LONGEST_STOP shortens the bound from its five seconds so
            // that this takes a few; IOS32_STOP_WHILE_ASKED=0 is the arm in
            // which the bound runs from the stop.
            const double bound = ObjCBridge::longestStop();
            printf("  Mach thread ports are %s\n",
                   ios32::machThreadsHonest() ? "the contexts' own" : "one constant (IOS32_MACHTHREADS)");
            {
                const char* v = getenv("IOS32_STOP_WHILE_ASKED");
                printf("  the bound runs %s\n",
                       !(v && v[0] == '0') ? "while the asker is not at work" : "from the stop");
            }
            const uint32_t sleep_trap = loader.trapForSymbol("_usleep");
            const uint32_t suspend_trap = loader.trapForSymbol("_thread_suspend");
            const uint32_t resume_trap = loader.trapForSymbol("_thread_resume");
            if (!sleep_trap || !suspend_trap || !resume_trap) {
                printf("  no trap for the stop\n");
                return 0;
            }
            // The asker, in ARM, with r0 its record:
            //   {port, thread_suspend, ends at once, go, thread_resume}
            //
            //   00  push  {r4, lr}
            //   04  mov   r4, r0
            //   08  ldr   r0, [r4]          the thread to stop
            //   0c  ldr   r12, [r4, #4]
            //   10  blx   r12               thread_suspend
            //   14  ldr   r0, [r4, #8]
            //   18  cmp   r0, #0
            //   1c  bne   3c                ...and ends, the stop standing
            //   20  ldr   r0, [r4, #12]     or runs until it is told to go on
            //   24  cmp   r0, #0
            //   28  beq   20
            //   2c  ldr   r0, [r4]
            //   30  ldr   r12, [r4, #16]
            //   34  blx   r12               thread_resume
            //   38  nop
            //   3c  pop   {r4, pc}
            static const uint32_t kCode[] = {
                0xe92d4010, 0xe1a04000, 0xe5940000, 0xe594c004,
                0xe12fff3c, 0xe5940008, 0xe3500000, 0x1a000006,
                0xe594000c, 0xe3500000, 0x0afffffc, 0xe5940000,
                0xe594c010, 0xe12fff3c, 0xe1a00000, 0xe8bd8010,
            };
            const uint32_t scratch = 0xC0D40000u, span = 0x4000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
                memcpy(memory.host(scratch), kCode, sizeof kCode);
                // The one way code outside an image is run at all; see
                // noteCodeCopiedOutOfAnImage.
                noteCodeCopiedOutOfAnImage(scratch, sizeof kCode);
            }
            auto record = [&](int n, uint32_t port, bool ends_at_once) {
                const uint32_t at = scratch + 0x800 + static_cast<uint32_t>(n) * 0x40;
                memory.write<uint32_t>(at + 0, port);
                memory.write<uint32_t>(at + 4, suspend_trap);
                memory.write<uint32_t>(at + 8, ends_at_once ? 1 : 0);
                memory.write<uint32_t>(at + 12, 0);
                memory.write<uint32_t>(at + 16, resume_trap);
                return at;
            };
            auto wait_until = [&](auto done, double seconds) {
                const auto t0 = std::chrono::steady_clock::now();
                while (!done()) {
                    if (std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                            .count() >= seconds)
                        return false;
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
                return true;
            };
            auto stops_on = [&](uint32_t id) { return bridge.describeMachThreadPort(id).suspends; };
            // A sleep that is over well inside the first bound, so the thread
            // comes out of it into the park the bound is kept in.
            const uint32_t sleep_us = static_cast<uint32_t>(bound * 0.2 * 1e6);

            // The asker that stays at work.
            const uint32_t stopped = bridge.createThread(sleep_trap, sleep_us);
            const uint32_t working_rec = record(0, stopped, false);
            const uint32_t working = bridge.createThread(scratch, working_rec);
            const bool asked = wait_until([&] { return stops_on(stopped) > 0; }, 5.0);
            printf("  a thread stops another and goes on running: the stop was %s\n",
                   asked ? "taken" : "never taken");
            std::this_thread::sleep_for(std::chrono::duration<double>(bound * 3.2));
            printf("  three bounds on, the asker still running: the thread is %s\n",
                   bridge.threadFinished(stopped) ? "running again, and has finished"
                   : stops_on(stopped) > 0        ? "still stopped"
                                                  : "let go");
            memory.write<uint32_t>(working_rec + 12, 1);
            const bool both = wait_until(
                [&] { return bridge.threadFinished(stopped) && bridge.threadFinished(working); },
                5.0 + bound);
            printf("  the asker lifts the stop and returns: both finished %s\n", both ? "yes" : "no");

            // The asker that ends with its stop standing.
            const uint32_t orphan = bridge.createThread(sleep_trap, sleep_us);
            const uint32_t gone = bridge.createThread(scratch, record(1, orphan, true));
            const bool gone_done = wait_until([&] { return bridge.threadFinished(gone); }, 5.0);
            const auto t0 = std::chrono::steady_clock::now();
            const bool freed = wait_until([&] { return bridge.threadFinished(orphan); },
                                          5.0 + bound * 3);
            const double took =
                std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
            printf("  a thread stops another and ends: the asker finished %s\n",
                   gone_done ? "yes" : "no");
            printf("  ...and the thread it stopped: %s\n",
                   !freed ? "never let go" : took >= bound * 0.5 ? "let go when the bound was up"
                                                               : "let go before the bound");
            return 0;
        }

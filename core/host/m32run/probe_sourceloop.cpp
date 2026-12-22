// Part of core/host/m32run.cpp: main's probe --sourceloop.
        if (do_sourceloop) {
            hdr("the loop a run loop source's callbacks are given");
            // A guest's run loop source has three callbacks that are its own
            // code. schedule and cancel are told which loop the source went
            // onto and came off, and in which mode; a guest that keeps the
            // loop schedule gave it wakes that loop after it signals the
            // source, and wakes nothing where it was given none. A signal
            // alone does not wake a loop, so on a thread inside CFRunLoopRun
            // the source is then never performed.
            //
            // All four routines are guest code, assembled below and lowered
            // where the interpreter arrives in them, and every CoreFoundation
            // call goes through its trap. The thread is a guest thread on a
            // host thread of its own, inside the one untimed run CFRunLoopRun
            // is.
            //
            //   schedule: info->sched_rl = rl; info->sched_mode = mode; ++info->sched_n;
            //   cancel:   info->can_rl = rl; info->can_mode = mode; ++info->can_n;
            //   perform:  ++info->performed;
            //   body:     c->loop = CFRunLoopGetCurrent();
            //             CFRunLoopAddSource(c->loop, c->source, c->mode);
            //             c->running = 1;
            //             CFRunLoopRun();
            //             CFRunLoopSourceInvalidate(c->source);
            //             c->back = 1;
            //             return 0;
            static const uint32_t kCode[] = {
                0xe5801000, 0xe5802004, 0xe5903008, 0xe2833001,
                0xe5803008, 0xe12fff1e, 0xe320f000, 0xe320f000,
                0xe580100c, 0xe5802010, 0xe5903014, 0xe2833001,
                0xe5803014, 0xe12fff1e, 0xe320f000, 0xe320f000,
                0xe5903018, 0xe2833001, 0xe5803018, 0xe12fff1e,
                0xe320f000, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe92d4010, 0xe1a04000, 0xe594c030, 0xe12fff3c,
                0xe584001c, 0xe5941020, 0xe5942024, 0xe594c034,
                0xe12fff3c, 0xe3a00001, 0xe5840028, 0xe594c038,
                0xe12fff3c, 0xe5940020, 0xe594c03c, 0xe12fff3c,
                0xe3a00001, 0xe584002c, 0xe3a00000, 0xe8bd8010,
            };
            const uint32_t scratch = 0xB6000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            memcpy(memory.host(scratch), kCode, sizeof kCode);
            // The one way code outside an image is run at all; see
            // noteCodeCopiedOutOfAnImage.
            noteCodeCopiedOutOfAnImage(scratch, sizeof kCode);
            const uint32_t schedule_fn = scratch + 0x00, cancel_fn = scratch + 0x20;
            const uint32_t perform_fn = scratch + 0x40, body_fn = scratch + 0x60;
            // What the routines read and leave; the offsets are the ones
            // assembled into them.
            enum : uint32_t {
                kSchedRl = 0, kSchedMode = 4, kSchedN = 8, kCanRl = 12, kCanMode = 16,
                kCanN = 20, kPerformed = 24, kLoop = 28, kSource = 32, kMode = 36,
                kRunning = 40, kBack = 44, kGetTrap = 48, kAddTrap = 52, kRunTrap = 56,
                kInvalidateTrap = 60,
            };
            const uint32_t stack_top = scratch + 0x10000 - 256;

            Interpreter probe(img, memory, loader);
            // A C function, by the bridge that answers it: one written by
            // hand, or failing that whatever the guest's import would reach.
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs) -> uint32_t {
                auto args_in = [&] {
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().sp() = stack_top;
                    uint32_t at = 0;
                    for (uint32_t v : regs) probe.cpu().r[at++] = v;
                    probe.cpu().lr() = 0;
                };
                args_in();
                std::string serr;
                if (bridge.cg().call(sym, probe, memory, bridge, &serr)) return probe.cpu().r[0];
                args_in();
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (!trap || idx == UINT32_MAX) {
                    printf("  no trap for %s\n", sym);
                    return ~0u;
                }
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %s: \033[33m%s\033[0m\n", sym, br.error.c_str());
                    return ~0u;
                }
                return probe.cpu().r[0];
            };
            auto wait_for = [&](auto done, double seconds) {
                const auto t0 = std::chrono::steady_clock::now();
                while (!done()) {
                    if (std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                            .count() >= seconds)
                        return false;
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
                return true;
            };
            auto yes = [](bool b) { return b ? "yes" : "no"; };
            // A source whose info is the record its callbacks write in. The
            // context is CFRunLoopSourceContext as the guest lays it out:
            // version, info, five callbacks left null, then schedule, cancel
            // and perform.
            auto source = [&](uint32_t at, uint32_t info, bool told) {
                memset(memory.host(at), 0, 40);
                memory.write<uint32_t>(at + 4, info);
                memory.write<uint32_t>(at + 28, told ? schedule_fn : 0);
                memory.write<uint32_t>(at + 32, told ? cancel_fn : 0);
                memory.write<uint32_t>(at + 36, perform_fn);
                return call("_CFRunLoopSourceCreate", {0, 0, at});
            };
            // The words the guest has for the two modes: what is in the
            // cells of the constants it imported.
            const uint32_t default_mode = bridge.handleFor((void*)kCFRunLoopDefaultMode);
            const uint32_t common_modes = bridge.handleFor((void*)kCFRunLoopCommonModes);

            // ---- on the thread that asks
            //
            // The loop is the one CFRunLoopGetCurrent answers here, and the
            // word the callbacks are given is the word that call answers.
            {
                const uint32_t c = scratch + 0x800;
                const uint32_t rl = call("_CFRunLoopGetCurrent", {});
                const uint32_t src = source(scratch + 0x900, c, true);
                call("_CFRunLoopAddSource", {rl, src, default_mode});
                const uint32_t given = memory.read<uint32_t>(c + kSchedRl);
                printf("  schedule is called %u time(s) by the add\n",
                       memory.read<uint32_t>(c + kSchedN));
                printf("  ...with a loop: %s\n", yes(given != 0));
                printf("  ...the word CFRunLoopGetCurrent answers: %s\n",
                       yes(given != 0 && given == rl));
                printf("  ...and the default mode's word: %s\n",
                       yes(memory.read<uint32_t>(c + kSchedMode) == default_mode));
                // What the guest does with it: keeps it, wakes it, lets go.
                CFRunLoopRef mine = CFRunLoopGetCurrent();
                printf("  the word names this thread's loop: %s\n",
                       yes(given && bridge.objectFor(given) == (void*)mine));
                call("_CFRunLoopSourceSignal", {src});
                if (given) call("_CFRunLoopWakeUp", {given});
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
                printf("  signalled, the source is performed %u time(s) by a turn\n",
                       memory.read<uint32_t>(c + kPerformed));
                call("_CFRunLoopRemoveSource", {rl, src, default_mode});
                printf("  cancel is called %u time(s) by the remove\n",
                       memory.read<uint32_t>(c + kCanN));
                printf("  ...with the loop schedule had: %s\n",
                       yes(given != 0 && memory.read<uint32_t>(c + kCanRl) == given));
                printf("  ...and the mode schedule had: %s\n",
                       yes(memory.read<uint32_t>(c + kCanMode) != 0 &&
                           memory.read<uint32_t>(c + kCanMode) == memory.read<uint32_t>(c + kSchedMode)));
                call("_CFRunLoopSourceInvalidate", {src});

                // A source with neither callback: nothing is called, and it
                // is performed as it always was.
                const uint32_t c2 = scratch + 0xA00;
                const uint32_t quiet = source(scratch + 0xB00, c2, false);
                call("_CFRunLoopAddSource", {rl, quiet, default_mode});
                call("_CFRunLoopSourceSignal", {quiet});
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
                call("_CFRunLoopRemoveSource", {rl, quiet, default_mode});
                call("_CFRunLoopSourceInvalidate", {quiet});
                printf("  with neither callback %u call(s) are made and the source is "
                       "performed %u time(s)\n",
                       memory.read<uint32_t>(c2 + kSchedN) + memory.read<uint32_t>(c2 + kCanN),
                       memory.read<uint32_t>(c2 + kPerformed));
            }

            // ---- on a guest thread inside CFRunLoopRun
            //
            // The thread adds the source to its own loop in the common modes
            // and runs the loop. From here the source is signalled, and the
            // loop woken through the word schedule was given -- only where
            // it was given one, which is the guest's own test. Nothing else
            // is on the loop, so nothing else wakes it.
            {
                const uint32_t c = scratch + 0xC00;
                const uint32_t src = source(scratch + 0xD00, c, true);
                memory.write<uint32_t>(c + kSource, src);
                memory.write<uint32_t>(c + kMode, common_modes);
                memory.write<uint32_t>(c + kGetTrap, loader.trapForSymbol("_CFRunLoopGetCurrent"));
                memory.write<uint32_t>(c + kAddTrap, loader.trapForSymbol("_CFRunLoopAddSource"));
                memory.write<uint32_t>(c + kRunTrap, loader.trapForSymbol("_CFRunLoopRun"));
                memory.write<uint32_t>(c + kInvalidateTrap,
                                    loader.trapForSymbol("_CFRunLoopSourceInvalidate"));
                const uint32_t thread = bridge.createThread(body_fn, c);
                const bool running =
                    thread && wait_for([&] { return memory.read<uint32_t>(c + kRunning) != 0; }, 5.0);
                printf("  the thread %s\n", running ? "is running its loop" : "DID NOT START");
                // Into the wait, where a signal alone is not heard.
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
                const uint32_t given = memory.read<uint32_t>(c + kSchedRl);
                const uint32_t theirs = memory.read<uint32_t>(c + kLoop);
                printf("  on its own thread schedule is given that thread's loop: %s\n",
                       yes(given != 0 && given == theirs));
                printf("  ...which is not the loop of the thread that asks: %s\n",
                       yes(given != call("_CFRunLoopGetCurrent", {})));
                printf("  ...in the default mode, for the common modes: %s\n",
                       yes(memory.read<uint32_t>(c + kSchedMode) == default_mode));
                // What a guest does with the word in schedule and undoes in
                // cancel: a reference of its own. Counted on this loop and
                // not the main thread's, whose count does not move. The
                // guest's CFRetain is answered in the half of the bridge this
                // harness does not have, so what that arm does is done here:
                // the reference, and the ledger's note of it. The CFRelease
                // is the guest's own call.
                if (auto loop = given ? (CFRunLoopRef)bridge.objectFor(given) : nullptr) {
                    const CFIndex before = CFGetRetainCount(loop);
                    CFRetain(loop);
                    if (bridge.ledgered(given)) bridge.guestTookReference(loop);
                    else bridge.guestInstanceRetained(loop);
                    const CFIndex kept = CFGetRetainCount(loop);
                    call("_CFRelease", {given});
                    printf("  a reference the guest takes on it is %ld, and its CFRelease "
                           "of the word leaves the count %s\n",
                           static_cast<long>(kept - before),
                           CFGetRetainCount(loop) == before ? "where it was" : "CHANGED");
                }
                call("_CFRunLoopSourceSignal", {src});
                if (given) call("_CFRunLoopWakeUp", {given});
                const bool soon =
                    wait_for([&] { return memory.read<uint32_t>(c + kPerformed) != 0; }, 0.1);
                // Not in a second either, where the run is one untimed call;
                // in passes of a second it is, at the next pass.
                const bool late = soon ||
                    wait_for([&] { return memory.read<uint32_t>(c + kPerformed) != 0; }, 1.5);
                printf("  signalled and woken through that word, the source is performed "
                       "within 100 ms: %s\n", yes(soon));
                printf("  ...or within the next second and a half: %s\n", yes(late));
                // The stop, until it is heard: one that arrives before the
                // run does is dropped, there as on the device.
                const bool back = wait_for(
                    [&] {
                        if (memory.read<uint32_t>(c + kBack)) return true;
                        call("_CFRunLoopStop", {theirs});
                        return false;
                    },
                    5.0);
                const bool over = back && wait_for([&] { return bridge.threadFinished(thread); }, 5.0);
                printf("  stopped, the run returns and the thread %s\n",
                       over ? "ends" : "DOES NOT END");
                printf("  cancel is called %u time(s) on the way out, with the loop "
                       "schedule had: %s\n",
                       memory.read<uint32_t>(c + kCanN),
                       yes(given != 0 && memory.read<uint32_t>(c + kCanRl) == given));
            }
            return 0;
        }

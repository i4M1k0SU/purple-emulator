// Part of core/host/m32run.cpp: main's probe --startsbehind.
        if (do_startsbehind) {
            hdr("a thread started by a main thread at work");
            // As in --ownmain the body of each thread is one import trap,
            // pthread_mutex_lock with the thread itself for the mutex, and the table of
            // mutexes says when it ran. What is timed is the main context, which spins
            // without a wait of the guest's until the body has run.
            const uint32_t lock_trap = loader.trapForSymbol("_pthread_mutex_lock");
            const uint32_t scratch = 0xC0700000u, span = 0x8000u;
            {
                std::string perr;
                if (!lock_trap || !memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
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
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0;
                return probe.cpu().r[0];
            };
            auto send = [&](uint32_t receiver, const char* sel, uint32_t a = 0, uint32_t b = 0) {
                return call("_objc_msgSend", {receiver, bridge.guestSelector(sel), a, b});
            };
            auto text = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            const uint32_t cls = call("_objc_allocateClassPair",
                                      {bridge.handleFor((void*)objc_getClass("NSThread")),
                                       text(scratch + 0x100, "Ios32BehindThread"), 0});
            call("_class_addMethod", {cls, bridge.guestSelector("main"), lock_trap, text(scratch + 0x180, "v@:")});
            call("_objc_registerClassPair", {cls});
            // Starts one and says when its body ran; `meanwhile` is done after 40 ms.
            auto after = [&](const std::function<void()>& meanwhile, double priority = 0) {
                const uint32_t thread = send(send(cls, "alloc"), "init");
                if (priority) {
                    uint32_t halves[2];
                    memcpy(halves, &priority, sizeof halves);
                    send(thread, "setThreadPriority:", halves[0], halves[1]);
                }
                const auto began = std::chrono::steady_clock::now();
                const auto ms = [&] {
                    return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - began).count();
                };
                send(thread, "start");
                bool done = !meanwhile;
                while (!bridge.guestMutexOwnerForProbe(thread) && ms() < 5000) {
                    if (!done && ms() >= 40) {
                        meanwhile();
                        done = true;
                    }
                }
                return ms();
            };
            auto say = [](const char* what, double ms) {
                printf("  %-28s  %s\n", what,
                       ms < 35 ? "at once" : ms < 200 ? "as the main thread stopped" : ms < 1500 ? "a quarter of a second on" : "never");
            };
            setGuestSingleCoreEra(true);
            bridge.mainRests().rests();
            say("beside work", after(nullptr));
            say("another beside the same work", after(nullptr));
            bridge.mainRests().rests();
            say("another right after a rest", after(nullptr));
            std::this_thread::sleep_for(MainRests::kTired);
            say("a sleep of the guest's", after([&] { call("_usleep", {1000}); }));
            say("the run loop sleeps", after([&] {
                    bridge.mainRests().sleeps(true);
                    bridge.mainRests().sleeps(false);
                }));
            bridge.mainRests().sleeps(true);
            say("the run loop asleep", after(nullptr));
            bridge.mainRests().sleeps(false);
            say("a higher priority", after(nullptr, 1.0));
            // And threads of pthread_create's, each with a mutex of its own to lock.
            uint32_t made = 0;
            auto plain = [&](const std::function<void(uint32_t)>& meanwhile, bool queued = false) {
                const uint32_t mutex = scratch + 0x400 + 0x40 * made++;
                const auto began = std::chrono::steady_clock::now();
                const auto ms = [&] {
                    return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - began).count();
                };
                if (queued) call("_dispatch_async_f", {call("_dispatch_get_global_queue", {0, 0}), mutex, lock_trap});
                else call("_pthread_create", {scratch + 0x200, 0, lock_trap, mutex});
                const uint32_t thread = memory.read<uint32_t>(scratch + 0x200);
                bool done = !meanwhile;
                while (!bridge.guestMutexOwnerForProbe(mutex) && ms() < 5000) {
                    if (!done && ms() >= 40) {
                        meanwhile(thread);
                        done = true;
                    }
                }
                return ms();
            };
            auto rested = [&] {
                std::this_thread::sleep_for(MainRests::kTired);
                bridge.mainRests().rests();
            };
            rested();
            say("pthread_create", plain(nullptr));
            rested();
            say("pthread_create, a sleep", plain([&](uint32_t) { call("_usleep", {1000}); }));
            rested();
            say("pthread_create, raised", plain([&](uint32_t thread) {
                    memory.write<uint32_t>(scratch + 0x210, 47);
                    call("_pthread_setschedparam", {thread, 1, scratch + 0x210});
                }));
            rested();
            say("a function for a queue", plain(nullptr, true));
            setGuestSingleCoreEra(false);
            say("linked for two cores", after(nullptr));
            say("pthread_create for two cores", plain(nullptr));
            // A body is seen from inside its call, so the last thread is still in the
            // bridge: nothing it uses may be taken down under it.
            fflush(stdout);
            _exit(0);
        }

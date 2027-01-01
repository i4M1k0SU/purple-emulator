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
            // And ones another thread of the guest's starts while the main thread works: the
            // image's own _maker, which makes the call it is handed once it is told to.
            uint32_t maker = 0;
            for (uint32_t i = 0; i < img.exportCount(); ++i)
                if (std::string_view(img.str(img.exports()[i].sym_off)) == "_maker") maker = img.exports()[i].addr;
            uint32_t orders = scratch + 0x1000;
            auto by_a_thread = [&](const char* sym, const std::vector<uint32_t>& words, uint32_t mutex) {
                for (size_t i = 0; i < words.size(); ++i) memory.write<uint32_t>(orders + 4 * uint32_t(i), words[i]);
                memory.write<uint32_t>(orders + 20, loader.trapForSymbol(sym));
                auto flag = [&](uint32_t at) { return reinterpret_cast<uint32_t*>(memory.host(orders + at)); };
                call("_pthread_create", {scratch + 0x200, 0, maker, orders});
                bridge.mainRests().rests();
                while (!__atomic_load_n(flag(28), __ATOMIC_ACQUIRE)) usleep(200);
                std::this_thread::sleep_for(MainRests::kTired);
                bridge.mainRests().rests();
                const auto began = std::chrono::steady_clock::now();
                const auto ms = [&] {
                    return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - began).count();
                };
                __atomic_store_n(flag(24), 1u, __ATOMIC_RELEASE);
                while (mutex ? !bridge.guestMutexOwnerForProbe(mutex) && ms() < 5000 : ms() < 200) {}
                orders += 0x40;
                // A Mac that is at work can take longer than 35 ms to begin a thread; what is
                // asked is whether it waited the quarter of a second.
                return ms() < 200 ? 0 : ms();
            };
            const uint32_t own = scratch + 0x400 + 0x40 * made++;
            const uint32_t messages = bridge.guestSelector("main");
            auto object = [&](uint32_t of) { return send(send(of, "alloc"), "init"); };
            say("a thread's pthread_create", by_a_thread("_pthread_create", {scratch + 0x208, 0, lock_trap, own}, own));
            const uint32_t started = object(cls);
            say("a thread's -start", by_a_thread("_objc_msgSend", {started, bridge.guestSelector("start")}, started));
            const uint32_t plain_class = call("_objc_allocateClassPair",
                                              {bridge.handleFor((void*)objc_getClass("NSObject")),
                                               text(scratch + 0x140, "Ios32BehindWork"), 0});
            call("_class_addMethod", {plain_class, bridge.guestSelector("work:"), lock_trap, text(scratch + 0x190, "v@:@")});
            call("_objc_registerClassPair", {plain_class});
            const uint32_t threads = bridge.handleFor((void*)objc_getClass("NSThread"));
            const uint32_t works = bridge.guestSelector("work:");
            const uint32_t detached = object(plain_class), behind = object(plain_class), performed = object(plain_class);
            say("a thread's detach",
                by_a_thread("_objc_msgSend",
                            {threads, bridge.guestSelector("detachNewThreadSelector:toTarget:withObject:"), works, detached, 0},
                            detached));
            say("a thread's background perform",
                by_a_thread("_objc_msgSend",
                            {performed, bridge.guestSelector("performSelectorInBackground:withObject:"), works, 0}, performed));
            // One started by a thread says nothing of the next for the same object.
            call("_class_addMethod", {plain_class, bridge.guestSelector("idle:"), loader.trapForSymbol("_pthread_self"),
                                      scratch + 0x190});
            by_a_thread("_objc_msgSend",
                        {behind, bridge.guestSelector("performSelectorInBackground:withObject:"), bridge.guestSelector("idle:"), 0}, 0);
            rested();
            {
                // The same of the main thread's.
                const auto began = std::chrono::steady_clock::now();
                const auto ms = [&] {
                    return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - began).count();
                };
                send(behind, "performSelectorInBackground:withObject:", works, 0);
                while (!bridge.guestMutexOwnerForProbe(behind) && ms() < 5000) {}
                say("its own background perform", ms());
            }
            const uint32_t operations = call("_objc_allocateClassPair",
                                             {bridge.handleFor((void*)objc_getClass("NSOperation")),
                                              text(scratch + 0x160, "Ios32BehindOperation"), 0});
            call("_class_addMethod", {operations, messages, lock_trap, scratch + 0x180});
            call("_objc_registerClassPair", {operations});
            const uint32_t queue = object(bridge.handleFor((void*)objc_getClass("NSOperationQueue")));
            const uint32_t operation = object(operations), invoked = object(plain_class);
            say("a thread's operation",
                by_a_thread("_objc_msgSend", {queue, bridge.guestSelector("addOperation:"), operation}, operation));
            const uint32_t listed = object(operations);
            const uint32_t list = send(bridge.handleFor((void*)objc_getClass("NSArray")), "arrayWithObject:", listed);
            say("a thread's list of operations",
                by_a_thread("_objc_msgSend", {queue, bridge.guestSelector("addOperations:waitUntilFinished:"), list, 0}, listed));
            const uint32_t invocation = send(bridge.handleFor((void*)objc_getClass("NSInvocationOperation")), "alloc");
            memory.write<uint32_t>(scratch + 0x7000, 0);
            call("_objc_msgSend", {invocation, bridge.guestSelector("initWithTarget:selector:object:"), invoked, works});
            say("...made of a target",
                by_a_thread("_objc_msgSend", {queue, bridge.guestSelector("addOperation:"), invocation}, invoked));
            setGuestSingleCoreEra(false);
            say("linked for two cores", after(nullptr));
            say("pthread_create for two cores", plain(nullptr));
            // A body is seen from inside its call, so the last thread is still in the
            // bridge: nothing it uses may be taken down under it.
            fflush(stdout);
            _exit(0);
        }

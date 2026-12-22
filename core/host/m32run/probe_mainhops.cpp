// Part of core/host/m32run.cpp: main's probe --mainhops.
        if (do_mainhops) {
            hdr("UI sends while the main context waits");
            // A UI send a guest thread makes is remade on the main thread
            // (ObjCBridge::runOnMainThread): posted to the main queue, listed
            // for the main context to run from inside a wait, and waited for
            // -- kMainHopGiveUp at the longest, after which it is made on the
            // thread that sent it, where UIKit promises nothing. A main
            // context that waits on the guest without coming back to its run
            // loop has to run the list itself, and three of its waits did
            // not: for a guest mutex a thread of the guest's holds, in
            // +[NSThread sleepForTimeInterval:], and in +sleepUntilDate:.
            //
            // The worker here is a host thread with a guest context of its
            // own, which is all a hosted guest thread is to the bridge, and
            // its send is runOnMainThread itself with a block that says it
            // ran and on which thread. Nothing here turns a run loop, so the
            // main queue is never drained and the only thing that can take
            // the send is the wait under test.
            //
            // IOS32_MUTEX_WAIT_HOPS=0 and IOS32_MAIN_SLEEP_HOPS=0 are the
            // arms that have to see the send wait. A sleep comes back after
            // its interval whatever became of the send, so that arm reads
            // whether the send was taken by then and afterwards lets the
            // worker go; the mutex is the worker's until its send is over,
            // so that arm lasts the whole of kMainHopGiveUp.
            const uint32_t lock_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_pthread_mutex_lock"));
            const uint32_t unlock_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_pthread_mutex_unlock"));
            const uint32_t usleep_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_usleep"));
            const uint32_t send_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            if (lock_idx == UINT32_MAX || unlock_idx == UINT32_MAX ||
                usleep_idx == UINT32_MAX || send_idx == UINT32_MAX) {
                printf("  no room for the traps this needs\n");
                return 1;
            }
            const uint32_t scratch = 0xC0800000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            Interpreter mainp(img, memory, loader);
            mainp.cpu().sp() = scratch + 0x7000;
            auto say = [](const char* what, const std::string& value) {
                printf("  %-26s  %s\n", what, value.c_str());
            };
            auto on = [](const char* name) {
                const char* v = getenv(name);
                return std::string(!(v && v[0] == '0') ? "yes" : "no");
            };
            auto seconds_since = [](std::chrono::steady_clock::time_point t0) {
                return std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                    .count();
            };
            // What became of one send: whether the main thread made it, and
            // how long the worker waited for that.
            struct Sent {
                std::atomic<int> stage{0};
                std::atomic<bool> ran{false};
                std::atomic<bool> on_main{false};
                double waited = -1.0;
            };
            auto took = [](const Sent& s) {
                char buf[96];
                if (!s.ran.load()) return std::string("not made");
                snprintf(buf, sizeof buf, "%s, %s",
                         s.on_main.load() ? "by the main context" : "on the worker's thread",
                         s.waited < 0.0   ? "still waited for"
                         : s.waited < 1.0 ? "inside a second"
                                          : "after seconds");
                return std::string(buf);
            };
            // The send, from a thread that holds `mutex` if it is given one:
            // made once the main context has had time to reach its wait.
            auto worker_of = [&](Sent& s, uint32_t mutex) {
                return std::thread([&s, &bridge, &img, &memory, &loader, lock_idx, unlock_idx,
                                    mutex, seconds_since] {
                    armFaultStack();
                    Interpreter mine(img, memory, loader);
                    if (!bridge.adoptGuestContext()) return;
                    auto with_mutex = [&](uint32_t idx) {
                        mine.cpu().r[0] = mutex;
                        mine.cpu().lr() = 0;
                        bridge.dispatch(mine, idx);
                    };
                    if (mutex) with_mutex(lock_idx);
                    s.stage = 1;
                    while (s.stage.load() < 2) usleep(1000);
                    usleep(50000);
                    Sent* sp = &s;
                    const auto t0 = std::chrono::steady_clock::now();
                    bridge.runOnMainThread(^{
                        sp->on_main.store(pthread_main_np() != 0);
                        sp->ran.store(true);
                    });
                    s.waited = seconds_since(t0);
                    if (mutex) with_mutex(unlock_idx);
                    bridge.releaseGuestContext();
                    s.stage = 3;
                });
            };
            say("a mutex wait runs them", on("IOS32_MUTEX_WAIT_HOPS"));
            say("a sleep runs them", on("IOS32_MAIN_SLEEP_HOPS"));

            // ---- (a) the main context waits for a guest mutex the worker
            //      holds, and the worker's send is made meanwhile
            {
                const uint32_t mutex = scratch + 0x40;
                Sent s;
                std::thread worker = worker_of(s, mutex);
                while (s.stage.load() < 1) usleep(1000);
                s.stage = 2;
                const auto t0 = std::chrono::steady_clock::now();
                mainp.cpu().r[0] = mutex;
                mainp.cpu().lr() = 0;
                bridge.dispatch(mainp, lock_idx);
                const double held_off = seconds_since(t0);
                say("a: the send, mutex held", took(s));
                say("a: main got the mutex", held_off < 1.0 ? "inside a second"
                                                            : "after seconds");
                mainp.cpu().r[0] = mutex;
                mainp.cpu().lr() = 0;
                bridge.dispatch(mainp, unlock_idx);
                worker.join();
            }

            // The sends below are read when the main context's wait comes
            // back, taken or not, and the worker is then let go by running
            // what is pending, as the main context's pump does.
            auto finish = [&](Sent& s, std::thread& worker) {
                while (s.stage.load() < 3) {
                    bridge.pumpDuringGuestWait();
                    usleep(1000);
                }
                worker.join();
            };
            auto nsthread = [&](const char* sel, uint32_t a2, uint32_t a3) {
                mainp.cpu().r[0] = bridge.handleFor((void*)objc_getClass("NSThread"));
                mainp.cpu().r[1] = bridge.guestSelector(sel);
                mainp.cpu().r[2] = a2;
                mainp.cpu().r[3] = a3;
                mainp.cpu().lr() = 0;
                return bridge.dispatch(mainp, send_idx).handled;
            };

            // ---- (b) the main context sleeps for an interval. A double,
            //      which a guest passes in r2 and r3.
            {
                Sent s;
                std::thread worker = worker_of(s, 0);
                while (s.stage.load() < 1) usleep(1000);
                s.stage = 2;
                const double interval = 0.4;
                uint64_t bits;
                memcpy(&bits, &interval, sizeof bits);
                const auto t0 = std::chrono::steady_clock::now();
                const bool sent = nsthread("sleepForTimeInterval:", (uint32_t)bits,
                                           (uint32_t)(bits >> 32));
                const double slept = seconds_since(t0);
                say("b: the send, in a sleep",
                    !sent ? "the sleep was refused" : s.ran.load() ? "made by the time it ended"
                                                                   : "still waiting");
                say("b: the sleep lasted", slept >= 0.35 && slept < 1.0 ? "its interval"
                                           : slept < 0.35               ? "less"
                                                                        : "more");
                finish(s, worker);
                say("b: and the send was made", took(s));
            }

            // ---- (c) and until a date
            {
                Sent s;
                std::thread worker = worker_of(s, 0);
                while (s.stage.load() < 1) usleep(1000);
                s.stage = 2;
                using Make = void* (*)(void*, SEL, double);
                void* date = reinterpret_cast<Make>(objc_msgSend)(
                    (void*)objc_getClass("NSDate"),
                    sel_registerName("dateWithTimeIntervalSinceNow:"), 0.4);
                const auto t0 = std::chrono::steady_clock::now();
                const bool sent = nsthread("sleepUntilDate:", bridge.handleFor(date), 0);
                const double slept = seconds_since(t0);
                say("c: the send, until a date",
                    !sent ? "the sleep was refused" : s.ran.load() ? "made by the time it ended"
                                                                   : "still waiting");
                say("c: the sleep lasted", slept >= 0.35 && slept < 1.0 ? "its interval"
                                           : slept < 0.35               ? "less"
                                                                        : "more");
                finish(s, worker);
            }

            // ---- (d) and a libc sleep, which pumps on its way in and is
            //      ended by a send, and the pump runs what is pending (see
            //      --mainsleep for the sleep itself). A guest's poll, then,
            //      for as long as (b) slept. This one needed nothing and is
            //      here to say so.
            {
                Sent s;
                std::thread worker = worker_of(s, 0);
                while (s.stage.load() < 1) usleep(1000);
                s.stage = 2;
                const auto t0 = std::chrono::steady_clock::now();
                while (!s.ran.load() && seconds_since(t0) < 0.4) {
                    mainp.cpu().r[0] = 1000;
                    mainp.cpu().lr() = 0;
                    bridge.dispatch(mainp, usleep_idx);
                    usleep(1000);
                }
                say("d: the send, usleep polled", s.ran.load() ? "made while it polled"
                                                               : "still waiting");
                finish(s, worker);
            }
            return 0;
        }

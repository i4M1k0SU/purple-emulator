// Part of core/host/m32run.cpp: main's probe --mainsleep.
        if (do_mainsleep) {
            hdr("the main context's sleeps");
            // A libc sleep on the main context came back at once and pumped,
            // which made a loop that waits for a worker a millisecond at a
            // time into a spin on a core. A sleep of a millisecond or more is
            // now waited out (ObjCBridge::waitOutMainSleep): in passes of a
            // millisecond with the turn and the bridge lent and the pump
            // turned between them, and ended early by the one thing a worker
            // can be waiting on the main context for -- a UI send of its own,
            // remade on the main thread.
            //
            // The worker here is the one --mainhops has: a host thread with a
            // guest context of its own whose send is runOnMainThread itself.
            // Nothing turns a run loop, so the only thing that can take a
            // send is the sleep under test. IOS32_MAIN_SLEEPS=0 is the arm in
            // which every sleep comes back at once, as all of them did.
            const uint32_t usleep_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_usleep"));
            if (usleep_idx == UINT32_MAX) {
                printf("  no room for the trap this needs\n");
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
                printf("  %-34s  %s\n", what, value.c_str());
            };
            auto ms_since = [](std::chrono::steady_clock::time_point t0) {
                return std::chrono::duration<double, std::milli>(
                           std::chrono::steady_clock::now() - t0).count();
            };
            auto sleep_us = [&](uint32_t us) {
                mainp.cpu().r[0] = us;
                mainp.cpu().lr() = 0;
                bridge.dispatch(mainp, usleep_idx);
            };
            auto with_ms = [](const char* word, double ms) {
                char buf[96];
                snprintf(buf, sizeof buf, "%s (%.1f ms)", word, ms);
                return std::string(buf);
            };
            // A worker that sends to the main thread `count` times, the first
            // after `first_ms` and the rest `every_ms` apart, and keeps the
            // longest any one of them waited.
            struct Sends {
                std::atomic<int> stage{0};
                std::atomic<int> made{0};
                std::atomic<int> on_main{0};
                std::atomic<bool> stop{false};
                double worst_ms = 0.0;
            };
            auto worker_of = [&](Sends& s, int count, int first_ms, int every_ms) {
                return std::thread([&s, &bridge, &img, &memory, &loader, count, first_ms, every_ms] {
                    armFaultStack();
                    Interpreter mine(img, memory, loader);
                    if (!bridge.adoptGuestContext()) return;
                    s.stage = 1;
                    while (s.stage.load() < 2) usleep(500);
                    Sends* sp = &s;
                    for (int i = 0; i < count && !s.stop.load(); ++i) {
                        usleep(static_cast<useconds_t>((i ? every_ms : first_ms) * 1000));
                        if (s.stop.load()) break;
                        const auto t0 = std::chrono::steady_clock::now();
                        bridge.runOnMainThread(^{
                            if (pthread_main_np()) sp->on_main.fetch_add(1);
                            sp->made.fetch_add(1);
                        });
                        const double waited = std::chrono::duration<double, std::milli>(
                                                  std::chrono::steady_clock::now() - t0).count();
                        if (waited > s.worst_ms) s.worst_ms = waited;
                    }
                    bridge.releaseGuestContext();
                    s.stage = 3;
                });
            };
            // The worker is let go by running what is pending, as the main
            // context's pump does.
            auto finish = [&](Sends& s, std::thread& worker) {
                s.stop = true;
                while (s.stage.load() < 3) {
                    bridge.pumpDuringGuestWait();
                    usleep(500);
                }
                worker.join();
            };
            const char* v = getenv("IOS32_MAIN_SLEEPS");
            say("a sleep is waited out", !(v && v[0] == '0') ? "yes" : "no");

            // ---- (a) two hundred sleeps of a millisecond, the shape of a
            //      main thread waiting for a loader, while a worker sends to
            //      the main thread every ten.
            {
                Sends s;
                std::thread worker = worker_of(s, 1000, 10, 10);
                while (s.stage.load() < 1) usleep(500);
                s.stage = 2;
                const auto t0 = std::chrono::steady_clock::now();
                for (int i = 0; i < 200; ++i) sleep_us(1000);
                const double took = ms_since(t0);
                const int made = s.made.load(), on_main = s.on_main.load();
                const double worst = s.worst_ms;
                say("a: 200 sleeps of 1 ms took", with_ms(took >= 150.0 ? "their time" : "less", took));
                char buf[64];
                snprintf(buf, sizeof buf, "%d, %d by the main context", made, on_main);
                say("a: sends made meanwhile", buf);
                say("a: the slowest of them waited",
                    !made ? "none was made" : with_ms(worst < 50.0 ? "under 50 ms" : "longer", worst));
                finish(s, worker);
            }

            // ---- (b) a hundred thousand sleeps of a microsecond, which is a
            //      spinlock backing off and has to stay a yield.
            {
                const auto t0 = std::chrono::steady_clock::now();
                for (int i = 0; i < 100000; ++i) sleep_us(1);
                const double took = ms_since(t0);
                say("b: 100000 sleeps of 1 us took",
                    with_ms(took < 1000.0 ? "under a second" : "longer", took));
            }

            // ---- (c) one sleep of 300 ms with a send 50 ms into it: the
            //      send is run and the sleep comes back.
            {
                Sends s;
                std::thread worker = worker_of(s, 1, 50, 0);
                while (s.stage.load() < 1) usleep(500);
                s.stage = 2;
                const auto t0 = std::chrono::steady_clock::now();
                sleep_us(300000);
                const double took = ms_since(t0);
                const int on_main = s.on_main.load();
                say("c: 300 ms with a send at 50 lasted",
                    with_ms(took >= 250.0 ? "its whole time" : took >= 40.0 ? "until the send" : "no time",
                            took));
                say("c: and the send", on_main ? "was made by the main context by then"
                                               : "was still waiting");
                finish(s, worker);
            }

            // ---- (d) and one of 100 ms with nothing to end it.
            {
                const auto t0 = std::chrono::steady_clock::now();
                sleep_us(100000);
                const double took = ms_since(t0);
                say("d: 100 ms with nothing to run lasted",
                    with_ms(took >= 90.0 && took < 1000.0 ? "its time" : took < 90.0 ? "less" : "more",
                            took));
            }
            return 0;
        }

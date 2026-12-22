// Part of core/host/m32run.cpp: main's probe --condsignal.
        if (do_condsignal) {
            hdr("a signal sent between two passes of a wait");
            // -[NSCondition wait] sent by the guest is waited by the bridge in
            // passes (ObjCBridge::waitGuestCondition): a hundredth of a second
            // each on the main thread, half a second on a thread of the
            // guest's. At the end of a pass the waiter has left the
            // condition's queue and has to take the condition's lock back
            // before it can join again, so a signaller that holds the lock
            // across the end of a pass signals nobody. Here the signaller
            // takes the lock once the waiter is waiting, keeps it for longer
            // than a pass, signals and unlocks; what is read is whether the
            // waiter returned for that signal, or only for the one sent a
            // second and a half later to let it go.
            //
            // IOS32_COND_OWED=0 is the arm that has to see the signal lost.
            const uint32_t send_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            if (send_idx == UINT32_MAX) {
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
                printf("  %-30s  %s\n", what, value.c_str());
            };
            auto seconds_since = [](std::chrono::steady_clock::time_point t0) {
                return std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                    .count();
            };
            using Plain = void* (*)(void*, SEL);
            auto host_send = [](void* to, const char* sel) {
                return reinterpret_cast<Plain>(objc_msgSend)(to, sel_registerName(sel));
            };
            auto new_condition = [&] {
                return host_send(host_send((void*)objc_getClass("NSCondition"), "alloc"), "init");
            };
            using Make = void* (*)(void*, SEL, double);
            auto date_in = [&](double seconds) {
                return bridge.handleFor(reinterpret_cast<Make>(objc_msgSend)(
                    (void*)objc_getClass("NSDate"),
                    sel_registerName("dateWithTimeIntervalSinceNow:"), seconds));
            };
            // A send of the guest's, from the context given.
            auto guest_send = [&](Interpreter& from, void* to, const char* sel,
                                  uint32_t a2 = 0) -> uint32_t {
                from.cpu().r[0] = bridge.handleFor(to);
                from.cpu().r[1] = bridge.guestSelector(sel);
                from.cpu().r[2] = a2;
                from.cpu().r[3] = 0;
                from.cpu().lr() = 0;
                bridge.dispatch(from, send_idx);
                return from.cpu().r[0];
            };
            // The signal that lets go a waiter that missed the one it was
            // sent, and goes on being sent until `stage` says it is gone.
            const double kRescue = 1.5;
            auto let_go = [&](void* cond, std::atomic<int>& stage, int gone, bool pump) {
                const auto t0 = std::chrono::steady_clock::now();
                while (stage.load() < gone) {
                    if (pump) bridge.pumpDuringGuestWait();
                    usleep(5000);
                    if (seconds_since(t0) < kRescue) continue;
                    host_send(cond, "lock");
                    host_send(cond, "signal");
                    host_send(cond, "unlock");
                }
            };
            auto when = [&](double took, double sent_at) {
                return std::string(took < sent_at + kRescue - 0.3
                                       ? "for the signal"
                                       : "only for the one sent to let it go");
            };
            {
                const char* v = getenv("IOS32_COND_OWED");
                say("a missed signal is owed", !(v && v[0] == '0') ? "yes" : "no");
            }

            // One wait of the main context's, with a signaller that holds the
            // lock `held` microseconds before it signals. `by_guest` makes
            // the signaller's three sends the guest's, from a context of its
            // own; otherwise they are the host's, as a signal performed on
            // another thread or sent by a timer is.
            auto main_waits = [&](useconds_t held, bool by_guest, const char* wait_sel,
                                  uint32_t* answer) {
                void* cond = new_condition();
                std::atomic<int> stage{0};
                std::thread signaller([&] {
                    armFaultStack();
                    Interpreter mine(img, memory, loader);
                    mine.cpu().sp() = scratch + 0x5000;
                    if (by_guest && !bridge.adoptGuestContext()) return;
                    auto s = [&](const char* sel) {
                        if (by_guest) guest_send(mine, cond, sel);
                        else host_send(cond, sel);
                    };
                    while (stage.load() < 1) usleep(1000);
                    usleep(50000);
                    s("lock");
                    usleep(held);
                    s("signal");
                    s("unlock");
                    if (by_guest) bridge.releaseGuestContext();
                    let_go(cond, stage, 2, false);
                });
                guest_send(mainp, cond, "lock");
                const uint32_t date = strcmp(wait_sel, "wait") ? date_in(30.0) : 0;
                stage = 1;
                const auto t0 = std::chrono::steady_clock::now();
                const uint32_t r = guest_send(mainp, cond, wait_sel, date);
                const double took = seconds_since(t0);
                if (answer) *answer = r & 0xff;
                stage = 2;
                guest_send(mainp, cond, "unlock");
                signaller.join();
                host_send(cond, "release");
                return took;
            };
            say("a: main, lock held 30 ms", when(main_waits(30000, false, "wait", nullptr), 0.1));
            say("b: main, the guest's signal",
                when(main_waits(30000, true, "wait", nullptr), 0.1));
            say("c: main, signalled at once", when(main_waits(0, false, "wait", nullptr), 0.1));
            {
                uint32_t yes = 0;
                const std::string w =
                    when(main_waits(30000, false, "waitUntilDate:", &yes), 0.1);
                say("d: main, until a date", w + (yes ? ", YES" : ", NO"));
            }

            // ---- (e) a thread of the guest's, whose passes are half a
            //      second: the lock is held across the end of the first.
            {
                void* cond = new_condition();
                std::atomic<int> stage{0};
                std::atomic<double> took{-1.0};
                std::thread waiter([&] {
                    armFaultStack();
                    Interpreter mine(img, memory, loader);
                    mine.cpu().sp() = scratch + 0x5000;
                    if (!bridge.adoptGuestContext()) return;
                    guest_send(mine, cond, "lock");
                    stage = 1;
                    const auto t0 = std::chrono::steady_clock::now();
                    guest_send(mine, cond, "wait");
                    took = seconds_since(t0);
                    guest_send(mine, cond, "unlock");
                    bridge.releaseGuestContext();
                    stage = 2;
                });
                while (stage.load() < 1) usleep(1000);
                usleep(200000);
                host_send(cond, "lock");
                usleep(500000);
                host_send(cond, "signal");
                host_send(cond, "unlock");
                let_go(cond, stage, 2, true);
                waiter.join();
                host_send(cond, "release");
                say("e: a thread, lock held 500 ms", when(took.load(), 0.7));
            }

            // ---- (f) one signal is one return. The main context waits three
            //      times with no predicate: for a signal that was missed; for
            //      nothing, after a signal and a broadcast sent while nobody
            //      waited; and for a signal it is in the queue for. The
            //      second has to last until its date.
            {
                void* cond = new_condition();
                std::atomic<int> stage{0};
                std::thread signaller([&] {
                    armFaultStack();
                    while (stage.load() < 1) usleep(1000);
                    usleep(50000);
                    host_send(cond, "lock");
                    usleep(30000);
                    host_send(cond, "signal");
                    host_send(cond, "unlock");
                    let_go(cond, stage, 2, false);
                    host_send(cond, "signal");
                    host_send(cond, "broadcast");
                    stage = 3;
                    while (stage.load() < 4) usleep(1000);
                    usleep(50000);
                    host_send(cond, "lock");
                    host_send(cond, "signal");
                    host_send(cond, "unlock");
                });
                guest_send(mainp, cond, "lock");
                stage = 1;
                guest_send(mainp, cond, "wait");
                stage = 2;
                // Unlocked meanwhile: the signaller may be asking for the
                // lock to let this waiter go.
                guest_send(mainp, cond, "unlock");
                while (stage.load() < 3) usleep(1000);
                guest_send(mainp, cond, "lock");
                uint32_t date = date_in(0.4);
                auto t0 = std::chrono::steady_clock::now();
                const uint32_t second = guest_send(mainp, cond, "waitUntilDate:", date) & 0xff;
                const double lasted = seconds_since(t0);
                date = date_in(5.0);
                stage = 4;
                t0 = std::chrono::steady_clock::now();
                const uint32_t third = guest_send(mainp, cond, "waitUntilDate:", date) & 0xff;
                const double third_took = seconds_since(t0);
                guest_send(mainp, cond, "unlock");
                signaller.join();
                host_send(cond, "release");
                say("f: a wait with nothing sent",
                    std::string(second ? "returned YES" : "answered NO") +
                        (lasted >= 0.35 ? " at its date" : " early"));
                say("f: and the next, signalled",
                    std::string(third ? "returned YES" : "answered NO") +
                        (third_took < 1.0 ? " inside a second" : " late"));
            }

            // ---- (g) two waiters and one signal, sent while both are in the
            //      queue: one returns, and the other is still waiting after
            //      its pass has ended. A broadcast then lets both go.
            {
                void* cond = new_condition();
                std::atomic<int> waiting{0}, returned{0};
                auto waiter_of = [&](uint32_t stack) {
                    return std::thread([&, stack] {
                        armFaultStack();
                        Interpreter mine(img, memory, loader);
                        mine.cpu().sp() = stack;
                        if (!bridge.adoptGuestContext()) return;
                        guest_send(mine, cond, "lock");
                        ++waiting;
                        guest_send(mine, cond, "wait");
                        ++returned;
                        guest_send(mine, cond, "unlock");
                        bridge.releaseGuestContext();
                    });
                };
                std::thread one = waiter_of(scratch + 0x5000);
                std::thread two = waiter_of(scratch + 0x3000);
                auto pump_for = [&](double seconds) {
                    const auto t0 = std::chrono::steady_clock::now();
                    while (seconds_since(t0) < seconds) {
                        bridge.pumpDuringGuestWait();
                        usleep(5000);
                    }
                };
                while (waiting.load() < 2) pump_for(0.005);
                pump_for(0.1);
                host_send(cond, "lock");
                host_send(cond, "signal");
                host_send(cond, "unlock");
                pump_for(0.8);
                const int after_one = returned.load();
                host_send(cond, "lock");
                host_send(cond, "broadcast");
                host_send(cond, "unlock");
                pump_for(0.3);
                const int after_all = returned.load();
                // Whatever is still waiting is let go, so that the probe ends.
                while (returned.load() < 2) {
                    host_send(cond, "lock");
                    host_send(cond, "broadcast");
                    host_send(cond, "unlock");
                    pump_for(0.05);
                }
                one.join();
                two.join();
                host_send(cond, "release");
                say("g: two waiters, one signal", std::to_string(after_one) + " returned");
                say("g: and a broadcast", std::to_string(after_all) + " returned");
            }
            return 0;
        }

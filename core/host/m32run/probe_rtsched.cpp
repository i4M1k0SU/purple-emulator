// Part of core/host/m32run.cpp: main's probe --rtsched.
        if (do_rtsched) {
            hdr("real-time priority on one core");
            // A guest thread the guest made SCHED_FIFO above the thread that
            // wakes it, and what that thread is made to wait for. On the one
            // core of a device of the day the higher thread ran the moment
            // it was runnable and until it blocked, and a guest could be
            // written on that: a wait with no predicate round it, a signal
            // with no mutex. Here the threads run side by side, so the
            // bridge has the lower context stand aside at the points where
            // the core would have been taken from it -- see
            // ObjCBridge::rtWait.
            //
            // The interpreter runs the image's own lowered code and nothing
            // written here at run time, so a thread's body is one import
            // trap, as in --hthreads: here the wait itself, with the
            // condition as its argument. That is exactly the thread wanted
            // -- one whose next act is the wait -- and what each arm asks is
            // how far it has been *run* when the main context's call
            // returns.
            //
            // A thread with a host thread of its own is at its trap
            // microseconds after it is made, whatever the bridge does, so
            // "made, and not yet at its wait" -- the state every arm asks
            // about -- is one this holds it in: each thread made here waits
            // at the top of its host thread, before its first instruction,
            // until a context stands aside for it (rtWait lets it go) or
            // `settle` below does. That is the gap a device's one core left
            // between a thread being made and its being run, and whether the
            // bridge stood aside is plain to see. See
            // ObjCBridge::holdThreadStartsForProbe.
            //
            // The image is whatever it is, and says nothing of when it was
            // linked; the launcher reads that off the bundle. So this says
            // it: linked for one core, except in the arm that asks what an
            // image linked later gets.
            const uint32_t wait_trap = loader.trapForSymbol("_pthread_cond_wait");
            const uint32_t signal_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_pthread_cond_signal"));
            const uint32_t sched_idx = loader.importIndexForTrap(
                loader.trapForSymbol("_pthread_setschedparam"));
            const uint32_t self_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_pthread_self"));
            const uint32_t wait_idx = loader.importIndexForTrap(wait_trap);
            const uint32_t lock_trap = loader.trapForSymbol("_pthread_mutex_lock");
            const uint32_t lock_idx = loader.importIndexForTrap(lock_trap);
            const uint32_t unlock_idx = loader.importIndexForTrap(
                loader.trapForSymbol("_pthread_mutex_unlock"));
            if (!wait_trap || signal_idx == UINT32_MAX || sched_idx == UINT32_MAX ||
                self_idx == UINT32_MAX || !lock_trap || unlock_idx == UINT32_MAX) {
                printf("  no room for the traps this needs\n");
                return 1;
            }
            bridge.holdThreadStartsForProbe(true);
            ios32::setGuestSingleCoreEra(true);
            Interpreter probe(img, memory, loader);
            const uint32_t stack = bridge.libc().heap().alloc(4096);
            probe.cpu().sp() = (stack + 4096 - 64) & ~15u;
            // A condition is its address and nothing else to the bridge, so
            // a block apiece is a condition apiece.
            auto cond = [&] { return bridge.libc().heap().alloc(64); };
            // Through dispatch, as a guest's own call arrives: the signal has
            // to be ordered with the waits by the bridge's section.
            auto signal = [&](uint32_t c) {
                probe.cpu().r[0] = c;
                probe.cpu().lr() = 0;
                bridge.dispatch(probe, signal_idx);
            };
            // SCHED_FIFO at 47, which is what the guest this was written for
            // gives its workers; the main context is SCHED_OTHER at 31.
            const uint32_t param = bridge.libc().heap().alloc(8);
            auto make_real_time = [&](uint32_t thread) {
                memory.write<uint32_t>(param, 47);
                memory.write<uint32_t>(param + 4, 0);
                probe.cpu().r[0] = thread;
                probe.cpu().r[1] = 4 /* SCHED_FIFO */;
                probe.cpu().r[2] = param;
                probe.cpu().lr() = 0;
                bridge.dispatch(probe, sched_idx);
            };
            // Every thread still held let go, and long enough for each to
            // have done all it is going to: a thread parks for two
            // milliseconds at a time.
            auto settle = [&] {
                bridge.releaseHeldThreadsForProbe();
                std::this_thread::sleep_for(std::chrono::milliseconds(60));
            };
            // Read before the next thread is made: a finished thread's slot,
            // and its identity with it, goes to whichever thread is made
            // next.
            auto state = [&](uint32_t id) -> std::string {
                if (!id) return "not made";
                if (!bridge.threadFinished(id)) return "asleep";
                return "woke, returning " + std::to_string(bridge.threadExitValue(id));
            };
            auto say = [](const char* what, const std::string& value) {
                printf("  %-26s  %s\n", what, value.c_str());
            };
            auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };
            // What the bridge counted since `from`: hand-overs to a thread
            // just woken, waits for one still running, and waits that ran
            // out their cap.
            struct Counts {
                uint64_t handoffs, waits, expiries;
            };
            auto counts = [&] {
                return Counts{bridge.rtHandoffs(), bridge.rtWaits(), bridge.rtExpiries()};
            };
            auto since = [&](const Counts& from) {
                const Counts now = counts();
                return std::to_string(now.handoffs - from.handoffs) + " hand-overs, " +
                       std::to_string(now.waits - from.waits) + " waits, " +
                       std::to_string(now.expiries - from.expiries) + " out of time";
            };
            say("hand-overs are", yes(bridge.rtHandoffOn()));
            // The conditions something may be left asleep on, and the
            // threads, for the end.
            std::vector<uint32_t> asleep, owed;
            auto keep = [&](uint32_t id, uint32_t c) {
                if (!bridge.threadFinished(id)) asleep.push_back(id);
                owed.push_back(c);
            };

            // ---- (a) raised above the caller, it runs as far as its wait
            //      before pthread_setschedparam returns
            Counts from = counts();
            const uint32_t a_cond = cond();
            const uint32_t t_a = bridge.createThread(wait_trap, a_cond);
            make_real_time(t_a);
            say("a: raised, at its wait", yes(bridge.threadWaitingOn(t_a, a_cond)));
            say("a: counted", since(from));

            // ---- (b) signalled, it has run to its end before
            //      pthread_cond_signal returns
            from = counts();
            signal(a_cond);
            say("b: signalled, on return", state(t_a));
            say("b: counted", since(from));
            // Where it was not there to be signalled, it is asleep for good
            // from here; woken at the end with the rest.
            settle();
            keep(t_a, a_cond);

            // ---- (c) an ordinary thread is owed nothing for a signal sent
            //      before it was waiting, whenever it was made
            from = counts();
            const uint32_t c_cond = cond();
            signal(c_cond);
            const uint32_t t_c = bridge.createThread(wait_trap, c_cond);
            settle();
            say("c: signal, then the thread", state(t_c));
            keep(t_c, c_cond);
            {
                // The one that went wrong when a signal nobody was waiting
                // for was kept for the next wait on its condition: this
                // thread's wait is that next wait.
                const uint32_t c2_cond = cond();
                const uint32_t t_c2 = bridge.createThread(wait_trap, c2_cond);
                signal(c2_cond);
                settle();
                say("c: signal on its way", state(t_c2));
                keep(t_c2, c2_cond);
            }
            say("c: counted", since(from));

            // ---- (e) an image linked for two cores gets none of it
            ios32::setGuestSingleCoreEra(false);
            from = counts();
            const uint32_t e_cond = cond();
            const uint32_t t_e = bridge.createThread(wait_trap, e_cond);
            make_real_time(t_e);
            say("e: 4.3, at its wait", yes(bridge.threadWaitingOn(t_e, e_cond)));
            signal(e_cond);
            say("e: 4.3, on return", state(t_e));
            say("e: 4.3, counted", since(from));
            ios32::setGuestSingleCoreEra(true);
            settle();
            keep(t_e, e_cond);

            // ---- (f) a real-time thread that never stops costs the cap,
            //      three times, and is then not waited for
            //
            // No guest thread here can spin -- its body is one trap -- so the
            // spinner is a context on a host thread of this probe's, taking
            // a trap that waits for nothing over and over, as --turnwatch's
            // holder does.
            {
                std::atomic<uint32_t> spinner{0};
                std::atomic<bool> stop{false};
                std::thread spin([&] {
                    armFaultStack();
                    if (!bridge.adoptCallbackContext()) {
                        spinner = UINT32_MAX;
                        return;
                    }
                    Interpreter mine(img, memory, loader);
                    while (!stop.load()) {
                        mine.cpu().lr() = 0;
                        bridge.dispatch(mine, self_idx);
                        if (!spinner.load()) spinner = mine.cpu().r[0];
                    }
                    bridge.releaseGuestContext();
                });
                while (!spinner.load()) std::this_thread::yield();
                if (spinner.load() == UINT32_MAX) {
                    say("f: spinner", "no context for it");
                } else {
                    from = counts();
                    const uint32_t f_cond = cond();
                    double least = 1e9;
                    auto timed = [&](auto&& call) {
                        const auto t0 = std::chrono::steady_clock::now();
                        call();
                        const double s = std::chrono::duration<double>(
                            std::chrono::steady_clock::now() - t0).count();
                        if (s < least) least = s;
                    };
                    // Raised, it is waited for until it first stops,
                    // which it never does; and asked again, twice. A signal
                    // would not do: it has slept on no condition, and so is
                    // on its way to none.
                    timed([&] { make_real_time(spinner.load()); });
                    timed([&] { make_real_time(spinner.load()); });
                    timed([&] { make_real_time(spinner.load()); });
                    say("f: spinner, three raises", since(from));
                    // Eighteen of the cap's twenty milliseconds: the clock
                    // the bridge reads is not this one.
                    say("f: each cost the cap", yes(least >= 0.018));
                    say("f: not waited for now", yes(bridge.threadWrittenOff(spinner.load())));
                    from = counts();
                    make_real_time(spinner.load());
                    say("f: the fourth", since(from));
                    // And running as it is, a signal to a condition it has
                    // never slept on does not wait for it either way.
                    from = counts();
                    signal(f_cond);
                    say("f: a signal beside it", since(from));
                }
                stop = true;
                spin.join();
            }

            // ---- (g) an unlock is not a point at which anybody stands
            //      aside: a real-time thread waiting for the mutex gets it
            //      when it gets it
            {
                auto mutex_call = [&](uint32_t idx, uint32_t m) {
                    probe.cpu().r[0] = m;
                    probe.cpu().lr() = 0;
                    bridge.dispatch(probe, idx);
                };
                const uint32_t g_mutex = bridge.libc().heap().alloc(64);
                mutex_call(lock_idx, g_mutex);
                // Its body is the lock, which the main context holds. The
                // raise lets it go as far as that wait.
                const uint32_t t_g = bridge.createThread(lock_trap, g_mutex);
                make_real_time(t_g);
                from = counts();
                {
                    // The bridge kept across the unlock and the look after
                    // it, so that the thread, woken, cannot get back in to
                    // finish -- unless the unlock stood aside for it, which
                    // lends the bridge and waits until it has.
                    BridgeSection kept(bridge);
                    mutex_call(unlock_idx, g_mutex);
                    say("g: unlocked, on return", state(t_g));
                }
                say("g: unlock, counted", since(from));
                settle();
                say("g: unlocked, later", state(t_g));
            }

            // ---- (d) the loader, and (h) what is not one: a signal waits
            //      for a running real-time thread only if the condition is
            //      the one that thread last slept on
            //
            // A context on a host thread of this probe's again, because the
            // thread has to wait, wake and then go on running, which one
            // trap cannot. It sleeps on its condition, is woken with the
            // bridge told nothing is owed, and runs: a worker with work to
            // do, which will sleep on that condition again when it is done.
            // A signal to another condition must not wait for it (h). A
            // signal to its own (d) is the request queued while it is on its
            // way back: it goes back to its wait when it sees that somebody
            // is waiting for it -- or, with nobody waiting, once the signal
            // has been sent, which is the order that loses it.
            {
                const uint32_t d_cond = cond(), other = cond();
                std::atomic<uint32_t> who{0};
                std::atomic<int> stage{0};
                std::atomic<bool> delivered{false};
                std::thread worker([&] {
                    armFaultStack();
                    if (!bridge.adoptCallbackContext()) {
                        who = UINT32_MAX;
                        return;
                    }
                    Interpreter mine(img, memory, loader);
                    mine.cpu().lr() = 0;
                    bridge.dispatch(mine, self_idx);
                    who = mine.cpu().r[0];
                    // The wait, taken again until it is over, as a guest
                    // thread's own loop takes a trap that parked -- or until
                    // `limit` has gone by with no signal.
                    auto sleep_on = [&](uint32_t c, double limit) {
                        const auto t0 = std::chrono::steady_clock::now();
                        for (;;) {
                            mine.cpu().r[0] = c;
                            mine.cpu().r[1] = 0;
                            mine.cpu().lr() = 0;
                            bridge.dispatch(mine, wait_idx);
                            if (!bridge.libc().takeYield()) return true;
                            if (std::chrono::duration<double>(
                                    std::chrono::steady_clock::now() - t0).count() > limit)
                                return false;
                            std::this_thread::sleep_for(std::chrono::microseconds(200));
                        }
                    };
                    while (stage.load() < 1) std::this_thread::yield();
                    sleep_on(d_cond, 60.0);
                    stage = 2;
                    const uint64_t waits = bridge.rtWaits();
                    while (stage.load() < 3 && bridge.rtWaits() == waits) {
                        mine.cpu().lr() = 0;
                        bridge.dispatch(mine, self_idx);
                    }
                    delivered = sleep_on(d_cond, 0.3);
                    bridge.releaseGuestContext();
                });
                while (!who.load()) std::this_thread::yield();
                if (who.load() == UINT32_MAX) {
                    say("d: worker", "no context for it");
                    worker.join();
                } else {
                    // Made real-time and woken with nothing owed, so that
                    // what is seen below is the two signals' doing alone.
                    ios32::setGuestSingleCoreEra(false);
                    make_real_time(who.load());
                    stage = 1;
                    while (!bridge.threadWaitingOn(who.load(), d_cond))
                        std::this_thread::yield();
                    signal(d_cond);
                    while (stage.load() < 2) std::this_thread::yield();
                    ios32::setGuestSingleCoreEra(true);
                    from = counts();
                    signal(other);
                    say("h: another cond, counted", since(from));
                    from = counts();
                    signal(d_cond);
                    say("d: on its way, counted", since(from));
                    stage = 3;
                    worker.join();
                    say("d: on its way, the signal", delivered.load() ? "delivered" : "lost");
                }
            }

            // ---- and every thread left asleep above was only asleep: it is
            //      registered on its condition by now, and a signal there
            //      ends it
            settle();
            for (uint32_t c : owed) signal(c);
            int left = 0;
            settle();
            for (uint32_t id : asleep)
                if (!bridge.threadFinished(id)) ++left;
            say("left asleep at the end", std::to_string(left));
            bridge.holdThreadStartsForProbe(false);
            ios32::setGuestSingleCoreEra(false);
            return 0;
        }

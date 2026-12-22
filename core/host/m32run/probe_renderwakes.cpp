// Part of core/host/m32run.cpp: main's probe --renderwakes.
        if (do_renderwakes) {
            hdr("what a render callback's post wakes");
            // The audio pump asks a render callback for slice after slice,
            // and a device asked once an I/O period. FMOD's callback posts
            // its mixer thread's semaphore each time it is asked, and the
            // mixer, asked twice before it has run, mixes a whole ring of
            // the song over audio nobody has heard. So the pump writes down
            // the threads a callback's posts wake and asks for the next slice
            // once they have answered: taken the post and stopped again.
            //
            // The waiter here is a guest thread whose body is the
            // _semaphore_wait trap, parked on a semaphore nobody has posted.
            // It is posted from inside a watch, with the bridge's section held
            // the way the pump holds it -- so the waiter, whose take is made
            // inside the section, cannot have run yet -- and a second
            // semaphore nobody waits on is posted beside it. Then the section
            // is let go, the waiter takes its post and its body returns, and
            // the same question is asked again. IOS32_RENDER_SETTLE=0 is the
            // arm in which the pump does not wait for the answer.
            auto say = [](const char* what, const std::string& value) {
                printf("  %-40s  %s\n", what, value.c_str());
            };
            auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };
            const uint32_t wait_trap = loader.trapForSymbol("_semaphore_wait");
            const uint32_t post_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_semaphore_signal"));
            const uint32_t room = bridge.libc().heap().alloc(0x2000);
            if (!wait_trap || post_idx == UINT32_MAX || !room) {
                printf("  no semaphore traps to park on\n");
                return 0;
            }
            memset(memory.host(room), 0, 0x2000);
            Interpreter caller(img, memory, loader);
            // Through dispatch, as the guest's own post arrives.
            auto post = [&](uint32_t port) {
                for (uint32_t& r : caller.cpu().r) r = 0;
                caller.cpu().r[0] = port;
                caller.cpu().sp() = room + 0x1f00;
                caller.cpu().lr() = 0;
                bridge.dispatch(caller, post_idx);
            };
            auto since = [](std::chrono::steady_clock::time_point from) {
                return std::chrono::duration<double, std::milli>(
                           std::chrono::steady_clock::now() - from).count();
            };
            const uint32_t port = bridge.libc().semaphoreCreate(0);
            const uint32_t lone = bridge.libc().semaphoreCreate(0);
            const uint64_t parks_before = bridge.hostedParks();
            const uint32_t id = bridge.createThread(wait_trap, port);
            const auto made = std::chrono::steady_clock::now();
            while (id && bridge.hostedParks() == parks_before && since(made) < 1000.0)
                usleep(200);
            const bool parked = id && bridge.hostedParks() != parks_before;
            // Into its wait, past the trap's own note of it.
            usleep(5000);
            std::vector<ObjCBridge::GuestWake> woke;
            bool answered_held = true;
            {
                BridgeSection section(bridge);
                ObjCBridge::watchGuestWakes(&woke);
                post(port);
                post(lone);
                ObjCBridge::watchGuestWakes(nullptr);
                answered_held = bridge.guestWakesAnswered(woke);
            }
            const auto posted = std::chrono::steady_clock::now();
            while (id && !bridge.threadFinished(id) && since(posted) < 1000.0) usleep(200);
            bool answered_after = false;
            {
                BridgeSection section(bridge);
                answered_after = bridge.guestWakesAnswered(woke);
            }
            // And a post with no watch open writes nothing: a second waiter,
            // posted plainly, adds nothing to the list the watch filled.
            const size_t watched = woke.size();
            const uint32_t port2 = bridge.libc().semaphoreCreate(0);
            const uint64_t parks_before2 = bridge.hostedParks();
            const uint32_t id2 = bridge.createThread(wait_trap, port2);
            const auto made2 = std::chrono::steady_clock::now();
            while (id2 && bridge.hostedParks() == parks_before2 && since(made2) < 1000.0)
                usleep(200);
            usleep(5000);
            post(port2);
            const auto posted2 = std::chrono::steady_clock::now();
            while (id2 && !bridge.threadFinished(id2) && since(posted2) < 1000.0) usleep(200);
            say("the waiter parked", yes(parked));
            say("threads the watched posts woke", std::to_string(woke.size()));
            say("answered before the waiter could run", yes(answered_held));
            say("the waiter took its post and ended", yes(id && bridge.threadFinished(id)));
            say("answered after it had", yes(answered_after));
            say("a post with no watch open added", std::to_string(woke.size() - watched));
            say("...and its waiter ended", yes(id2 && bridge.threadFinished(id2)));
            say("the pump waits for the answer", yes(ObjCBridge::renderSettleOn()));

            // And the pump's own step, settleBeforeSlice, run as pumpChannel
            // runs it: inside the audio pump, the section held, each slice's
            // callback standing in as a post of a waiter's semaphore inside a
            // watch. A waiter that answers -- it takes the post once the
            // section is lent, and its body ends -- is to have the pump ask a
            // second slice in the same pump, after the answer; one that never
            // answers -- noted as woken and never posted, a thread still
            // asleep in the wait the post was to end -- ends the wait at its
            // deadline (a slice's length on, where the slice is asked anyway,
            // or the end of the pump's share, where the pump leaves), and the
            // next pump does not wait for it: the waiting is held off.
            // IOS32_RENDER_SETTLE=0 asks at once; IOS32_RENDER_SETTLE_WAIT
            // moves the pump's share.
            const double slice_s = 1024 / 44100.0;
            auto steady = [] {
                return std::chrono::duration<double>(
                           std::chrono::steady_clock::now().time_since_epoch())
                    .count();
            };
            auto park_waiter = [&](uint32_t sem) -> uint32_t {
                const uint64_t before = bridge.hostedParks();
                const uint32_t tid = bridge.createThread(wait_trap, sem);
                const auto t0 = std::chrono::steady_clock::now();
                while (tid && bridge.hostedParks() == before && since(t0) < 1000.0) usleep(200);
                usleep(5000);
                return tid;
            };
            struct PumpRun {
                int asked = 0;
                bool answered_at_second = false;
                double first_ms = 0.0;   // the look before the first slice
                double second_ms = 0.0;  // ...and before the second
                std::vector<ObjCBridge::GuestWake> first_woke;
            };
            auto pump_once = [&](ObjCBridge::RenderSettle& s, uint32_t sem, bool post_it,
                                 uint32_t waiter) {
                PumpRun r;
                bridge.runInAudioPumpForProbe([&] {
                    BridgeSection section(bridge);
                    double until = 0.0;
                    for (int i = 0; i < 2; ++i) {
                        const double t0 = steady();
                        const ObjCBridge::SettleStep step =
                            bridge.settleBeforeSlice(s, slice_s, &until, nullptr, i + 1);
                        if (i == 0) r.first_ms = (steady() - t0) * 1000.0;
                        if (i == 1) {
                            r.second_ms = (steady() - t0) * 1000.0;
                            r.answered_at_second = waiter && bridge.threadFinished(waiter);
                        }
                        if (step != ObjCBridge::SettleStep::Ask) break;
                        ++r.asked;
                        s.woke.clear();
                        s.deferred = false;
                        ObjCBridge::watchGuestWakes(&s.woke);
                        if (i == 0) {
                            if (post_it) post(sem);
                            else bridge.noteGuestWakesForProbe(sem);
                        }
                        ObjCBridge::watchGuestWakes(nullptr);
                        if (i == 0) r.first_woke = s.woke;
                        s.asked_at = steady();
                    }
                });
                return r;
            };
            // A waiter that answers, twenty times over for the cost.
            std::vector<double> waits_us;
            int asked_answering = 0;
            bool after_answer = true;
            std::vector<ObjCBridge::GuestWake> answered_woke;
            for (int round = 0; round < 20; ++round) {
                const uint32_t sem = bridge.libc().semaphoreCreate(0);
                const uint32_t waiter = park_waiter(sem);
                ObjCBridge::RenderSettle s;
                const PumpRun r = pump_once(s, sem, true, waiter);
                if (round == 0) asked_answering = r.asked;
                if (r.asked != asked_answering) asked_answering = -1;
                after_answer = after_answer && r.answered_at_second;
                waits_us.push_back(r.second_ms * 1000.0);
                const auto t0 = std::chrono::steady_clock::now();
                while (waiter && !bridge.threadFinished(waiter) && since(t0) < 1000.0)
                    usleep(200);
                answered_woke = r.first_woke;
            }
            std::sort(waits_us.begin(), waits_us.end());
            // A look whose threads have all answered: what every slice after
            // the first pays once the mixer is back in its wait.
            double look_ns = 0.0;
            {
                BridgeSection section(bridge);
                ObjCBridge::RenderSettle s;
                double until = 0.0;
                const int n = 10000;
                const auto t0 = std::chrono::steady_clock::now();
                for (int i = 0; i < n; ++i) {
                    s.woke = answered_woke;
                    bridge.settleBeforeSlice(s, slice_s, &until, nullptr, 0);
                }
                look_ns = std::chrono::duration<double, std::nano>(
                              std::chrono::steady_clock::now() - t0).count() / n;
            }
            // A waiter that never answers.
            const uint32_t mute = bridge.libc().semaphoreCreate(0);
            const uint32_t sleeper = park_waiter(mute);
            ObjCBridge::RenderSettle ms;
            const PumpRun first = pump_once(ms, mute, false, 0);
            const PumpRun next = pump_once(ms, mute, false, 0);
            post(mute);
            {
                const auto t0 = std::chrono::steady_clock::now();
                while (sleeper && !bridge.threadFinished(sleeper) && since(t0) < 1000.0)
                    usleep(200);
            }
            auto num = [](double v, int places) {
                char b[32];
                snprintf(b, sizeof b, "%.*f", places, v);
                return std::string(b);
            };
            say("slices asked, the waiter answering", std::to_string(asked_answering));
            say("...the second after the answer", yes(after_answer));
            say("the wait for an answer, median us", num(waits_us[waits_us.size() / 2], 0));
            say("the wait for an answer, worst us", num(waits_us.back(), 0));
            say("a look once answered, ns", num(look_ns, 0));
            say("slices asked, the waiter not answering", std::to_string(first.asked));
            say("...the pump waited for it, ms", num(first.second_ms, 1));
            say("...holding waiting off for, ms", num(ms.hold_s * 1000.0, 0));
            say("...and the next pump waited for it, ms", num(next.first_ms + next.second_ms, 1));
            say("...which asked", std::to_string(next.asked));
            say("a slice's length, ms", num(slice_s * 1000.0, 1));
            say("the pump's share of waiting, ms",
                num(ObjCBridge::renderSettleWaitSeconds(slice_s) * 1000.0, 1));
            say("...the sleeper ended once posted", yes(sleeper && bridge.threadFinished(sleeper)));
            return 0;
        }

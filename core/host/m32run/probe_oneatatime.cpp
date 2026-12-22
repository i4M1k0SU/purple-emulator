// Part of core/host/m32run.cpp: main's probe --oneatatime.
        if (do_oneatatime) {
            hdr("one context at a time");
            // Four answers that were written when the guest's threads took
            // turns on one context, so that two of them were never inside
            // the same section, and that every guest thread now runs past on
            // a host thread of its own: a stream held with flockfile, the
            // mutex shared_ptr's atomic functions take, std::call_once, and a
            // function-local static's guard. Each is asked here by the main
            // context and by two contexts of their own on host threads of
            // their own, with the traps made for the names, and what is read
            // is whether the second asker was kept out until the first was
            // done -- by whether its call had come back 300 ms after it was
            // made, while the first could not yet have finished.
            //
            // A call that leaves the pc on its trap is made again, a
            // millisecond later, for up to five seconds: that is how a guest
            // thread is put back to try once more.
            //
            // IOS32_GUEST_MUTEX=0 is the arm in which the stream and the
            // shared_ptr mutex have to be seen to let the second asker in:
            // they are the guest's mutex, and that switch puts its old
            // no-op back.
            const uint32_t scratch = 0xC0880000u, span = 0x10000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t lock_trap = loader.trapForSymbol("_pthread_mutex_lock");
            if (!lock_trap) {
                printf("  no room for the traps this needs\n");
                return 1;
            }
            constexpr uint32_t kUnanswered = 0xFFFFFFFFu, kStillThere = 0xFFFFFFFEu;
            auto call = [&](Interpreter& p, const char* sym,
                            const std::vector<uint32_t>& args) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = loader.importIndexForTrap(trap);
                if (idx == UINT32_MAX) return kUnanswered;
                const auto t0 = std::chrono::steady_clock::now();
                for (;;) {
                    for (size_t i = 0; i < 4; ++i) p.cpu().r[i] = i < args.size() ? args[i] : 0;
                    p.cpu().lr() = 0;
                    p.cpu().pc() = trap;
                    if (!bridge.dispatch(p, idx).handled) return kUnanswered;
                    if (p.cpu().pc() != trap) return p.cpu().r[0];
                    if (std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                            .count() > 5.0)
                        return kStillThere;
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
            };
            // A host thread with a context of its own, marked as a thread's
            // body so that a wait it makes has no bound, as a guest thread's
            // has none; it runs one job at a time.
            struct Worker {
                std::function<uint32_t(Interpreter&)> job;
                std::atomic<bool> has_job{false}, quit{false}, done{true};
                std::atomic<uint32_t> answer{0};
                std::atomic<int> slot{0};  // 0 not yet, 1 adopted, -1 none left
                std::thread t;
            };
            Worker a, b;
            auto start = [&](Worker& w, uint32_t sp) {
                w.t = std::thread([&, sp] {
                    armFaultStack();
                    Interpreter p(img, memory, loader);
                    p.cpu().sp() = sp;
                    const bool mine = bridge.adoptCallbackContext();
                    if (mine) bridge.markThreadBody();
                    w.slot.store(mine ? 1 : -1);
                    while (!w.quit.load()) {
                        if (!w.has_job.load()) {
                            std::this_thread::sleep_for(std::chrono::milliseconds(1));
                            continue;
                        }
                        w.answer.store(w.job(p));
                        w.has_job.store(false);
                        w.done.store(true);
                    }
                    if (mine) bridge.releaseGuestContext();
                });
                while (!w.slot.load()) std::this_thread::sleep_for(std::chrono::milliseconds(1));
            };
            auto ask = [&](Worker& w, std::function<uint32_t(Interpreter&)> job) {
                w.done.store(false);
                w.job = std::move(job);
                w.has_job.store(true);
            };
            auto answer_of = [&](Worker& w) {
                for (int i = 0; i < 10000 && !w.done.load(); ++i)
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                return w.done.load() ? w.answer.load() : kStillThere;
            };
            auto a_while = [] { std::this_thread::sleep_for(std::chrono::milliseconds(300)); };
            auto say = [](const char* what, const std::string& value) {
                printf("  %-50s  %s\n", what, value.c_str());
            };
            auto number = [&](uint32_t v) {
                return v == kUnanswered   ? std::string("unanswered")
                       : v == kStillThere ? std::string("still waiting after 5 s")
                                          : std::to_string(v);
            };
            start(a, scratch + 0x9000);
            start(b, scratch + 0xB000);
            if (a.slot.load() < 0 || b.slot.load() < 0) {
                printf("  no context left for the probe's threads\n");
                a.quit = b.quit = true;
                a.t.join();
                b.t.join();
                return 1;
            }
            Interpreter mainp(img, memory, loader);
            mainp.cpu().sp() = scratch + 0x7000;
            {
                const char* v = getenv("IOS32_GUEST_MUTEX");
                say("the guest's mutex excludes", v && strcmp(v, "0") == 0 ? "no" : "yes");
            }
            // Whether `w` was kept waiting: its call made, the 300 ms, then
            // `let_go` -- the first asker's unlock or release -- and its
            // answer. Said as the word the check reads, and the answer.
            auto kept = [&](Worker& w, const std::function<void()>& let_go) {
                a_while();
                const bool waited = !w.done.load();
                let_go();
                const uint32_t got = answer_of(w);
                return std::string(waited ? "waited" : "went in at once") + ", " + number(got);
            };

            // ---- a stream held with flockfile
            //
            // stderr, which every session has, and a plain call that writes
            // nothing to it.
            const uint32_t err = LibcBridge::kStderrHandle;
            const uint32_t empty = scratch + 0x20;  // ""
            call(mainp, "_flockfile", {err});
            ask(a, [&](Interpreter& p) { return call(p, "_ftrylockfile", {err}); });
            {
                const uint32_t v = answer_of(a);
                say("ftrylockfile on a stream another holds",
                    v == kUnanswered ? "unanswered" : v ? "refused" : "took");
                if (v == 0) {
                    ask(a, [&](Interpreter& p) { return call(p, "_funlockfile", {err}); });
                    answer_of(a);
                }
            }
            ask(a, [&](Interpreter& p) { return call(p, "_flockfile", {err}); });
            say("flockfile on a stream another holds",
                kept(a, [&] { call(mainp, "_funlockfile", {err}); }));
            ask(a, [&](Interpreter& p) { return call(p, "_funlockfile", {err}); });
            answer_of(a);
            call(mainp, "_flockfile", {err});
            say("the holder's own fputs", number(call(mainp, "_fputs", {empty, err})));
            ask(a, [&](Interpreter& p) { return call(p, "_fputs", {empty, err}); });
            say("a plain fputs on a stream another holds",
                kept(a, [&] { call(mainp, "_funlockfile", {err}); }));
            say("the stream afterwards",
                bridge.guestMutexOwnerForProbe(err) ? "still held" : "free");

            // ---- shared_ptr's atomic functions' mutex
            const uint32_t sp1 = call(mainp, "__ZNSt3__112__get_sp_mutEPKv", {0x1000});
            const uint32_t sp2 = call(mainp, "__ZNSt3__112__get_sp_mutEPKv", {0x2000});
            say("one mutex for every pointer",
                sp1 == sp2 && sp1 && sp1 != kUnanswered ? "yes" : "no");
            call(mainp, "__ZNSt3__18__sp_mut4lockEv", {sp1});
            say("held once locked",
                bridge.guestMutexOwnerForProbe(sp1) ? "yes" : "no");
            ask(a, [&](Interpreter& p) { return call(p, "__ZNSt3__18__sp_mut4lockEv", {sp1}); });
            say("__sp_mut::lock while another holds it",
                kept(a, [&] { call(mainp, "__ZNSt3__18__sp_mut6unlockEv", {sp1}); }));
            ask(a, [&](Interpreter& p) { return call(p, "__ZNSt3__18__sp_mut6unlockEv", {sp1}); });
            answer_of(a);
            say("the mutex afterwards", bridge.guestMutexOwnerForProbe(sp1) ? "still held" : "free");

            // ---- std::call_once
            //
            // The function is pthread_mutex_lock, on a mutex the main context
            // holds, so the first caller is inside it until the main context
            // lets go. The second caller arrives once the flag says it has
            // been started.
            {
                const uint32_t flag = scratch + 0x100, held = scratch + 0x140;
                const char* once = "__ZNSt3__111__call_onceERVmPvPFvS2_E";
                call(mainp, "_pthread_mutex_lock", {held});
                ask(a, [&](Interpreter& p) { return call(p, once, {flag, held, lock_trap}); });
                for (int i = 0; i < 5000 && !memory.read<uint32_t>(flag); ++i)
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                ask(b, [&](Interpreter& p) { return call(p, once, {flag, held, lock_trap}); });
                a_while();
                const bool went_on = b.done.load() && !a.done.load();
                call(mainp, "_pthread_mutex_unlock", {held});
                answer_of(a);
                answer_of(b);
                // The function's lock is the first caller's now.
                ask(a, [&](Interpreter& p) { return call(p, "_pthread_mutex_unlock", {held}); });
                answer_of(a);
                say("call_once while another runs the function",
                    went_on ? "went on while it ran" : "waited for it");
                say("the flag afterwards",
                    memory.read<uint32_t>(flag) == ~0u ? "done" : "not done");
            }

            // ---- a function-local static's guard
            {
                const char* acquire = "___cxa_guard_acquire";
                const char* release = "___cxa_guard_release";
                const char* abort_ = "___cxa_guard_abort";
                const uint32_t g1 = scratch + 0x200, g2 = scratch + 0x208,
                               g3 = scratch + 0x210, g4 = scratch + 0x218;
                ask(a, [&](Interpreter& p) { return call(p, acquire, {g1}); });
                say("the first to ask runs the initialiser", number(answer_of(a)));
                ask(b, [&](Interpreter& p) { return call(p, acquire, {g1}); });
                say("a second asker while it runs", kept(b, [&] {
                        ask(a, [&](Interpreter& p) { return call(p, release, {g1}); });
                        answer_of(a);
                    }));
                ask(a, [&](Interpreter& p) { return call(p, acquire, {g2}); });
                answer_of(a);
                ask(b, [&](Interpreter& p) { return call(p, acquire, {g2}); });
                say("a second asker, the first aborting", kept(b, [&] {
                        ask(a, [&](Interpreter& p) { return call(p, abort_, {g2}); });
                        answer_of(a);
                    }));
                ask(b, [&](Interpreter& p) { return call(p, release, {g2}); });
                answer_of(b);
                ask(a, [&](Interpreter& p) { return call(p, acquire, {g3}); });
                answer_of(a);
                ask(a, [&](Interpreter& p) { return call(p, acquire, {g3}); });
                say("the runner asking again", number(answer_of(a)));
                ask(a, [&](Interpreter& p) { return call(p, release, {g3}); });
                answer_of(a);
                // And the main context as the second asker, which waits where
                // it is rather than being put back.
                ask(a, [&](Interpreter& p) { return call(p, acquire, {g4}); });
                answer_of(a);
                std::atomic<bool> released{false};
                std::thread later([&] {
                    a_while();
                    released.store(true);
                    ask(a, [&](Interpreter& p) { return call(p, release, {g4}); });
                    answer_of(a);
                });
                const uint32_t got = call(mainp, acquire, {g4});
                const bool after = released.load();
                later.join();
                say("the main context asking while it runs",
                    std::string(after ? "waited" : "went in at once") + ", " + number(got));
                say("the guards afterwards",
                    std::to_string(memory.read<uint8_t>(g1)) + " " +
                        std::to_string(memory.read<uint8_t>(g2)) + " " +
                        std::to_string(memory.read<uint8_t>(g3)) + " " +
                        std::to_string(memory.read<uint8_t>(g4)));
            }
            a.quit = b.quit = true;
            a.t.join();
            b.t.join();
            return 0;
        }

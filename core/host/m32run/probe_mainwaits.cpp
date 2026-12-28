// Part of core/host/m32run.cpp: main's probe --mainwaits.
        if (do_mainwaits) {
            hdr("waits for another thread's work");
            // What the main context, and a thread of the guest's, are told by
            // a wait for work that takes 600 ms on another thread: a dispatch
            // group whose block is out on a thread of its own, and a
            // dispatch, a Mach and a POSIX semaphore posted late. Each line
            // is whether the wait lasted until the work was done, and its
            // answer; and what a wait with a deadline, or with
            // DISPATCH_TIME_NOW, answers before it is.
            //
            // The block is pthread_mutex_lock, on a mutex this probe holds:
            // it has run once the probe lets go of it.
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
            constexpr uint32_t kUnanswered = 0xFFFFFFFFu;
            auto call = [&](Interpreter& p, const char* sym,
                            const std::vector<uint32_t>& args) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = loader.importIndexForTrap(trap);
                if (idx == UINT32_MAX) return kUnanswered;
                for (int again = 0; again < 20000; ++again) {
                    for (size_t i = 0; i < 4; ++i) p.cpu().r[i] = i < args.size() ? args[i] : 0;
                    p.cpu().lr() = 0;
                    p.cpu().pc() = trap;
                    if (!bridge.dispatch(p, idx).handled) return kUnanswered;
                    if (p.cpu().pc() != trap) return p.cpu().r[0];
                    // Put back to try again, as a guest thread is.
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
                return kUnanswered;
            };
            // One context of its own on a host thread of its own, for the
            // length of `job`.
            auto on_a_thread = [&](uint32_t sp, const std::function<void(Interpreter&)>& job) {
                return std::thread([&, sp, job] {
                    armFaultStack();
                    Interpreter p(img, memory, loader);
                    p.cpu().sp() = sp;
                    const bool mine = bridge.adoptCallbackContext();
                    if (mine) bridge.markThreadBody();
                    job(p);
                    if (mine) bridge.releaseGuestContext();
                });
            };
            Interpreter mainp(img, memory, loader);
            mainp.cpu().sp() = scratch + 0x7000;
            using Clock = std::chrono::steady_clock;
            auto since = [](Clock::time_point t) {
                return std::chrono::duration<double>(Clock::now() - t).count();
            };
            auto say = [](const std::string& what, const std::string& value) {
                printf("  %-58s  %s\n", what.c_str(), value.c_str());
            };
            constexpr auto kWork = std::chrono::milliseconds(600);
            // `wait` made while a thread of its own does `finish` 600 ms on.
            auto late = [&](Interpreter& p, const std::function<uint32_t(Interpreter&)>& wait,
                            const std::function<void(Interpreter&)>& finish) {
                std::atomic<bool> finished{false};
                std::thread t = on_a_thread(scratch + 0xB000, [&](Interpreter& q) {
                    std::this_thread::sleep_for(kWork);
                    finished.store(true);
                    finish(q);
                });
                const uint32_t v = wait(p);
                const bool after = finished.load();
                t.join();
                return std::string(after ? "waited" : "went on without it") + ", " +
                       std::to_string(static_cast<int32_t>(v));
            };
            const uint32_t global = call(mainp, "_dispatch_get_global_queue", {0, 0});
            uint32_t next_mutex = scratch + 0x100;
            auto both = [&](const char* what, const std::function<std::string(Interpreter&)>& ask) {
                say(std::string(what) + ", the main thread", ask(mainp));
                std::string said;
                on_a_thread(scratch + 0x9000, [&](Interpreter& p) { said = ask(p); }).join();
                say(std::string(what) + ", another", said);
            };
            both("dispatch_group_wait for ever", [&](Interpreter& p) {
                const uint32_t held = next_mutex, group = call(p, "_dispatch_group_create", {});
                next_mutex += 0x40;
                std::atomic<bool> holding{false};
                std::string answer;
                // Held and let go of by one thread, which is the finisher.
                std::atomic<bool> finished{false};
                std::thread t = on_a_thread(scratch + 0xB000, [&](Interpreter& q) {
                    call(q, "_pthread_mutex_lock", {held});
                    holding.store(true);
                    std::this_thread::sleep_for(kWork);
                    finished.store(true);
                    call(q, "_pthread_mutex_unlock", {held});
                });
                while (!holding.load()) std::this_thread::sleep_for(std::chrono::milliseconds(1));
                call(p, "_dispatch_group_async_f", {group, global, held, lock_trap});
                const uint32_t now = call(p, "_dispatch_group_wait", {group, 0, 0});
                const auto t0 = Clock::now();
                const uint32_t in = 100000000;  // 100 ms
                call(p, "_dispatch_time", {0, 0, in, 0});
                const uint32_t lo = p.cpu().r[0], hi = p.cpu().r[1];
                const uint32_t timed = call(p, "_dispatch_group_wait", {group, lo, hi});
                const double timed_for = since(t0);
                const bool early = !finished.load();
                const uint32_t v = call(p, "_dispatch_group_wait", {group, ~0u, ~0u});
                const bool after = finished.load();
                t.join();
                return std::string(after ? "waited" : "went on without it") + ", " +
                       std::to_string(v) + "; now " + std::to_string(now) + "; in 100 ms " +
                       std::to_string(timed) +
                       (early && timed_for >= 0.09 ? " in its time" : " at another time") +
                       "; empty " +
                       std::to_string(call(p, "_dispatch_group_wait", {group, ~0u, ~0u}));
            });
            uint32_t next_literal = scratch + 0x800;
            both("one block in a group twice and in another", [&](Interpreter& p) {
                // A global literal, which has nothing in it to copy, so that
                // every submission is of the one address. Its invoke is
                // pthread_self, which takes no notice of it.
                const uint32_t blk = next_literal;
                next_literal += 0x40;
                memory.write<uint32_t>(blk + 4, 1u << 28);  // BLOCK_IS_GLOBAL
                memory.write<uint32_t>(blk + 12, loader.trapForSymbol("_pthread_self"));
                const uint32_t one = call(p, "_dispatch_group_create", {});
                const uint32_t two = call(p, "_dispatch_group_create", {});
                call(p, "_dispatch_group_async", {one, global, blk});
                call(p, "_dispatch_group_async", {one, global, blk});
                call(p, "_dispatch_group_async", {two, global, blk});
                const uint32_t in = 2000000000;  // 2 s
                auto wait = [&](uint32_t group) {
                    call(p, "_dispatch_time", {0, 0, in, 0});
                    const uint32_t lo = p.cpu().r[0], hi = p.cpu().r[1];
                    return std::to_string(call(p, "_dispatch_group_wait", {group, lo, hi}));
                };
                const std::string first = wait(one);
                return first + ", " + wait(two);
            });
            both("dispatch_semaphore_wait for ever", [&](Interpreter& p) {
                const uint32_t sem = call(p, "_dispatch_semaphore_create", {0});
                const std::string v = late(
                    p, [&](Interpreter& q) { return call(q, "_dispatch_semaphore_wait", {sem, ~0u, ~0u}); },
                    [&](Interpreter& q) { call(q, "_dispatch_semaphore_signal", {sem}); });
                // The post was the wait's: nothing is left, and nothing owed.
                const uint32_t left = call(p, "_dispatch_semaphore_wait", {sem, 0, 0});
                call(p, "_dispatch_semaphore_signal", {sem});
                const uint32_t owed = call(p, "_dispatch_semaphore_wait", {sem, 0, 0});
                return v + "; then now " + std::to_string(left) + "; after a signal " +
                       std::to_string(owed);
            });
            both("semaphore_wait", [&](Interpreter& p) {
                const uint32_t cell = scratch + 0x40;
                call(p, "_semaphore_create", {0, cell, 0, 0});
                const uint32_t port = memory.read<uint32_t>(cell);
                return late(p, [&](Interpreter& q) { return call(q, "_semaphore_wait", {port}); },
                            [&](Interpreter& q) { call(q, "_semaphore_signal", {port}); });
            });
            both("semaphore_timedwait of 200 ms", [&](Interpreter& p) {
                const uint32_t cell = scratch + 0x44;
                call(p, "_semaphore_create", {0, cell, 0, 0});
                const auto t0 = Clock::now();
                const uint32_t v =
                    call(p, "_semaphore_timedwait", {memory.read<uint32_t>(cell), 0, 200000000});
                const double took = since(t0);
                return std::string(took >= 0.19 && took < 1.0 ? "in its time" : "at another time") +
                       ", " + std::to_string(v);
            });
            uint32_t names = 0;
            both("sem_wait", [&](Interpreter& p) {
                const uint32_t name = scratch + 0x60;
                snprintf(reinterpret_cast<char*>(memory.host(name)), 32, "/mainwaits-%u", names++);
                const uint32_t sem = call(p, "_sem_open", {name, 0x200 /* O_CREAT */, 0600, 0});
                const std::string v = late(
                    p, [&](Interpreter& q) { return call(q, "_sem_wait", {sem}); },
                    [&](Interpreter& q) { call(q, "_sem_post", {sem}); });
                call(p, "_sem_unlink", {name});
                return v;
            });
            return 0;
        }

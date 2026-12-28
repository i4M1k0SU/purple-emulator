// Part of core/host/m32run.cpp: main's probe --setwaitname.
        if (do_setwaitname) {
            hdr("a set, a block wait and a name, each thread's");
            // Three answers that were written when the guest's threads took
            // turns on one context: <future>'s set, which did not take the
            // shared state's mutex; dispatch_block_wait, which drained the
            // FIFO and said done whatever became of the block; and a thread's
            // name, which was one for the whole process. Each is asked here
            // by the main context and by two contexts of their own on host
            // threads of their own, with the traps made for the names, as
            // --oneatatime asks its four.
            //
            // A call that leaves the pc on its trap is made again, a
            // millisecond later, for up to five seconds: that is how a guest
            // thread is put back to try once more.
            const uint32_t scratch = 0xC0890000u, span = 0x10000u;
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
            auto ms_since = [](std::chrono::steady_clock::time_point t0) {
                return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0)
                    .count();
            };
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
            const uint32_t main_id = call(mainp, "_pthread_self", {});
            ask(a, [&](Interpreter& p) { return call(p, "_pthread_self", {}); });
            const uint32_t a_id = answer_of(a);
            ask(b, [&](Interpreter& p) { return call(p, "_pthread_self", {}); });
            const uint32_t b_id = answer_of(b);
            // Whether `w` was kept waiting: its call made, the 300 ms, then
            // `let_go`, and its answer. Said as the word the check reads, and
            // the answer.
            auto kept = [&](Worker& w, const std::function<void()>& let_go) {
                a_while();
                const bool waited = !w.done.load();
                let_go();
                const uint32_t got = answer_of(w);
                return std::string(waited ? "waited" : "went in at once") + ", " + number(got);
            };

            // ---- <future>'s set, under the shared state's mutex
            //
            // A state laid out as promise<void>'s is (see dispatchCxxFuture):
            // the mutex at +12, the condition at +56, the bits at +84, and
            // ten owners, so that nothing here frees it. Each question has a
            // state of its own, and a promise -- one word, the state's
            // address -- beside it.
            const char* set_value = "__ZNSt3__17promiseIvE9set_valueEv";
            const char* sub_wait =
                "__ZNSt3__117__assoc_sub_state10__sub_waitERNS_11unique_lockINS_5mutexEEE";
            const char* state_wait = "__ZNSt3__117__assoc_sub_state4waitEv";
            const char* promise_end = "__ZNSt3__17promiseIvED1Ev";
            auto state = [&](uint32_t st, uint32_t promise) {
                memory.write<uint32_t>(st + 4, 10);
                memory.write<uint32_t>(st + 12, 0x32AAABA7u);  // _PTHREAD_MUTEX_SIG_init
                memory.write<uint32_t>(st + 56, 0x3CB0B1BBu);  // _PTHREAD_COND_SIG_init
                memory.write<uint32_t>(promise, st);
            };
            {
                // A waiter in __sub_wait, its unique_lock holding the state's
                // mutex, and the main context's set. It walks out holding
                // the lock it walked in with, and waiting on nothing.
                const uint32_t st = scratch + 0x400, promise = scratch + 0x480, lk = scratch + 0x4A0;
                state(st, promise);
                memory.write<uint32_t>(lk, st + 12);
                memory.write<uint8_t>(lk + 4, 1);
                ask(a, [&](Interpreter& p) {
                    call(p, "_pthread_mutex_lock", {st + 12});
                    return call(p, sub_wait, {st, lk});
                });
                bool registered = false;
                for (int i = 0; i < 5000 && !(registered = bridge.threadWaitingOn(a_id, st + 56)); ++i)
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                call(mainp, set_value, {promise});
                const uint32_t got = answer_of(a);
                const uint32_t owner = bridge.guestMutexOwnerForProbe(st + 12);
                say("__sub_wait, woken by a set",
                    std::string(registered ? "waited" : "never waited") + ", " + number(got));
                say("...the lock it returns with",
                    owner == a_id ? "the waiter's" : owner ? "another's" : "nobody's");
                say("...still registered on the condition",
                    bridge.threadWaitingOn(a_id, st + 56) ? "yes" : "no");
                ask(a, [&](Interpreter& p) { return call(p, "_pthread_mutex_unlock", {st + 12}); });
                answer_of(a);
            }
            {
                // A waiter held between its look at the bit and its wait --
                // the one moment the mutex is there to close -- while a
                // second context sets the value.
                const uint32_t st = scratch + 0x500, promise = scratch + 0x580;
                state(st, promise);
                std::atomic<bool> held{false}, went_in{false};
                bridge.holdFutureWaitForProbe([&] {
                    held.store(true);
                    ask(b, [&](Interpreter& p) { return call(p, set_value, {promise}); });
                    a_while();
                    went_in.store(b.done.load());
                });
                ask(a, [&](Interpreter& p) { return call(p, state_wait, {st}); });
                const uint32_t got = answer_of(a);
                answer_of(b);
                say("set while a thread is between its look and its wait",
                    !held.load() ? "never held" : went_in.load() ? "went in at once" : "waited for the wait");
                say("...the waiter", number(got));
                say("...the state's mutex afterwards",
                    bridge.guestMutexOwnerForProbe(st + 12) ? "held" : "free");
            }
            {
                // The main context held there instead. Its wait cannot sleep
                // for good, and goes on without a signal after half a second
                // (kMainCondWaitSeconds): that is what a broadcast it missed
                // costs it.
                const uint32_t st = scratch + 0x600, promise = scratch + 0x680;
                state(st, promise);
                std::atomic<bool> held{false}, went_in{false};
                auto left = std::chrono::steady_clock::now();
                bridge.holdFutureWaitForProbe([&] {
                    held.store(true);
                    ask(b, [&](Interpreter& p) { return call(p, set_value, {promise}); });
                    a_while();
                    went_in.store(b.done.load());
                    left = std::chrono::steady_clock::now();
                });
                const uint32_t got = call(mainp, state_wait, {st});
                const double after = ms_since(left);
                answer_of(b);
                say("set while the main context is in that gap",
                    !held.load() ? "never held" : went_in.load() ? "went in at once" : "waited for the wait");
                say("...its wait ended",
                    std::string(after < 250.0 ? "promptly" : "only at its bound") + ", " + number(got));
            }
            {
                // A promise's end while the state's mutex is held: it waits,
                // changes nothing meanwhile, and gives up its owner once.
                const uint32_t st = scratch + 0x700, promise = scratch + 0x780;
                state(st, promise);
                call(mainp, "_pthread_mutex_lock", {st + 12});
                ask(b, [&](Interpreter& p) { return call(p, promise_end, {promise}); });
                a_while();
                const bool went_in = b.done.load();
                const bool untouched =
                    memory.read<uint32_t>(st + 4) == 10 && memory.read<uint32_t>(promise) == st &&
                    !(memory.read<uint32_t>(st + 84) & 4);
                call(mainp, "_pthread_mutex_unlock", {st + 12});
                answer_of(b);
                say("a promise's end while the state's mutex is held",
                    went_in ? "went in at once" : "waited");
                say("...the state while it waited", untouched ? "untouched" : "changed");
                say("...owners given up, the promise, the state",
                    std::to_string(10 - memory.read<uint32_t>(st + 4)) + ", " +
                        (memory.read<uint32_t>(promise) ? "kept" : "emptied") + ", " +
                        (memory.read<uint32_t>(st + 84) & 4 ? "ready" : "not ready"));
            }

            // ---- dispatch_block_wait, for a block wherever it was put
            //
            // The block is held open as --dispatch holds one: its invoke is
            // _pthread_mutex_lock and its literal is the mutex, so whoever
            // takes that mutex first decides when it ends. Each goes on a
            // serial queue of its own, which hands it to a thread of its own.
            const uint32_t label = scratch + 0x20;
            memcpy(memory.host(label), "probe", 6);
            uint32_t next = scratch + 0x1000;
            auto held_block = [&] {
                const uint32_t at = next;
                next += 32;
                memory.write<uint32_t>(at + 12, lock_trap);
                return call(mainp, "_dispatch_block_create", {0, at});
            };
            auto submit = [&](uint32_t blk) {
                const uint32_t q = call(mainp, "_dispatch_queue_create", {label, 0});
                call(mainp, "_dispatch_async", {q, blk});
            };
            const char* block_wait = "_dispatch_block_wait";
            auto after_ms = [&](uint32_t ms) -> std::pair<uint32_t, uint32_t> {
                const uint32_t lo = call(mainp, "_dispatch_time", {0, 0, ms * 1000000u, 0});
                return {lo, mainp.cpu().r[1]};
            };
            constexpr uint32_t kAll = 0xFFFFFFFFu;  // DISPATCH_TIME_FOREVER, both halves
            {
                const uint32_t blk = held_block();
                call(mainp, "_pthread_mutex_lock", {blk});
                submit(blk);
                ask(a, [&](Interpreter& p) { return call(p, block_wait, {blk, kAll, kAll}); });
                say("a thread's wait for a block out on a thread",
                    kept(a, [&] { call(mainp, "_pthread_mutex_unlock", {blk}); }));
                call(mainp, block_wait, {blk, kAll, kAll});
            }
            {
                const uint32_t blk = held_block();
                call(mainp, "_pthread_mutex_lock", {blk});
                submit(blk);
                ask(a, [&](Interpreter& p) { return call(p, block_wait, {blk, 0, 0}); });
                say("...and with DISPATCH_TIME_NOW", number(answer_of(a)));
                const auto [lo, hi] = after_ms(100);
                const auto t0 = std::chrono::steady_clock::now();
                ask(a, [&, lo = lo, hi = hi](Interpreter& p) { return call(p, block_wait, {blk, lo, hi}); });
                const uint32_t got = answer_of(a);
                say("...and with 100 ms",
                    number(got) + (ms_since(t0) >= 90.0 ? ", after them" : ", before them"));
                call(mainp, "_pthread_mutex_unlock", {blk});
                ask(a, [&](Interpreter& p) { return call(p, block_wait, {blk, kAll, kAll}); });
                answer_of(a);
                const auto t1 = std::chrono::steady_clock::now();
                const uint32_t again = call(mainp, block_wait, {blk, kAll, kAll});
                say("a block that has finished",
                    number(again) + (ms_since(t1) < 50.0 ? ", at once" : ", late"));
            }
            {
                // The main context waits where it is, for a block another
                // context lets go of 100 ms on.
                const uint32_t blk = held_block();
                ask(b, [&](Interpreter& p) { return call(p, "_pthread_mutex_lock", {blk}); });
                answer_of(b);
                submit(blk);
                std::thread later([&] {
                    std::this_thread::sleep_for(std::chrono::milliseconds(100));
                    ask(b, [&](Interpreter& p) { return call(p, "_pthread_mutex_unlock", {blk}); });
                });
                const auto t0 = std::chrono::steady_clock::now();
                const uint32_t got = call(mainp, block_wait, {blk, kAll, kAll});
                const double took = ms_since(t0);
                later.join();
                answer_of(b);
                say("the main context's wait for a block out on a thread",
                    std::string(took >= 80.0 ? "waited" : "went on at once") + ", " + number(got));
            }
            {
                // ...and for one nobody lets go of: a deadline, and then none,
                // which it gives up on after its bound.
                const uint32_t blk = held_block();
                ask(b, [&](Interpreter& p) { return call(p, "_pthread_mutex_lock", {blk}); });
                answer_of(b);
                submit(blk);
                const auto [lo, hi] = after_ms(50);
                say("...one that does not end, with 50 ms",
                    number(call(mainp, block_wait, {blk, lo, hi})));
                const auto t0 = std::chrono::steady_clock::now();
                const uint32_t got = call(mainp, block_wait, {blk, kAll, kAll});
                const double took = ms_since(t0);
                say("...and with none",
                    number(got) + (took >= kMainWaitGiveUp * 1000.0 && took < kMainWaitGiveUp * 1000.0 + 2000.0
                                       ? ", at its bound" : ", not at its bound"));
                ask(b, [&](Interpreter& p) { return call(p, "_pthread_mutex_unlock", {blk}); });
                answer_of(b);
            }
            {
                const uint32_t blk = held_block();
                const auto t0 = std::chrono::steady_clock::now();
                const uint32_t got = call(mainp, block_wait, {blk, kAll, kAll});
                say("a block never submitted",
                    number(got) + (ms_since(t0) < 50.0 ? ", at once" : ", late"));
            }

            // ---- a name per thread
            const uint32_t names = scratch + 0x2000, buf = scratch + 0x2400;
            auto put_name = [&](uint32_t at, const std::string& s) {
                memcpy(memory.host(at), s.c_str(), s.size() + 1);
                return at;
            };
            auto read_name = [&](Interpreter& p, uint32_t into, uint32_t thread) {
                memset(memory.host(into), 0x55, 128);
                const uint32_t r = call(p, "_pthread_getname_np", {thread, into, 128});
                if (r) return std::string("error ") + std::to_string(r);
                return "'" + std::string(reinterpret_cast<const char*>(memory.host(into))) + "'";
            };
            say("a name before any is set", read_name(mainp, buf, main_id));
            const uint32_t n_main = put_name(names, "the main one");
            const uint32_t n_a = put_name(names + 0x40, "worker a");
            const uint32_t n_b = put_name(names + 0x80, "worker b");
            const uint32_t n_long = put_name(names + 0xC0, std::string(80, 'x'));
            call(mainp, "_pthread_setname_np", {n_main});
            ask(a, [&](Interpreter& p) { return call(p, "_pthread_setname_np", {n_a}); });
            answer_of(a);
            ask(b, [&](Interpreter& p) { return call(p, "_pthread_setname_np", {n_b}); });
            answer_of(b);
            say("the main context's, read by itself", read_name(mainp, buf, main_id));
            say("a thread's, read by the main context", read_name(mainp, buf, a_id));
            say("another thread's, read by the main context", read_name(mainp, buf, b_id));
            ask(a, [&](Interpreter& p) {
                const std::string own = read_name(p, buf + 0x100, a_id);
                const std::string main_one = read_name(p, buf + 0x200, main_id);
                say("a thread's own, read by itself", own);
                say("the main context's, read by a thread", main_one);
                return 0u;
            });
            answer_of(a);
            say("a pthread_t that names no thread", read_name(mainp, buf, 0x7777u));
            ask(b, [&](Interpreter& p) { return call(p, "_pthread_setname_np", {n_long}); });
            answer_of(b);
            say("a name longer than a device keeps",
                std::to_string(read_name(mainp, buf, b_id).size() - 2) + " bytes kept");

            a.quit = b.quit = true;
            a.t.join();
            b.t.join();
            return 0;
        }

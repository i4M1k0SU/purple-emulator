// Part of core/host/m32run.cpp: main's probe --suspend.
        if (do_suspend) {
            hdr("suspended queues and sources");
            // What dispatch_suspend holds back, and what its resume lets go,
            // asked through the guest's imports as a guest asks them: every
            // dispatch call is its trap, and every block is guest code that
            // takes the next number of one count and writes it into a slot of
            // its own. This thread takes numbers from the same count for its
            // own marks -- the resume above all -- so that "ran after the
            // resume" is the order of two numbers and not a guess about time.
            // A block that has not run has 0 in its slot.
            //
            //   record:  n = ++*lit->count (ldrex/strex); *lit->slot = n
            //   resumer: usleep(c->usec); record(c); dispatch_resume(c->queue)
            //   syncer:  dispatch_sync(x->queue, x->block); record(x)
            //            -- a block's invoke, or a thread's body
            //   resumes: record(x); dispatch_resume(x->queue) -- a block's invoke
            //   where:   record(x); x->where = pthread_main_np() + 1 -- a
            //            block's invoke: 1 on a thread, 2 on the main one
            static const uint32_t kCode[] = {
                0xe5901014, 0xe5902018, 0xe1913f9f, 0xe2833001,
                0xe181cf93, 0xe35c0000, 0x1afffffa, 0xe5823000,
                0xe12fff1e, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe320f000, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe92d4010, 0xe1a04000, 0xe5940000, 0xe594c004,
                0xe12fff3c, 0xe1a00004, 0xe594c01c, 0xe12fff3c,
                0xe5940008, 0xe594c00c, 0xe12fff3c, 0xe3a00000,
                0xe8bd8010, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe92d4010, 0xe1a04000, 0xe5940020, 0xe5941024,
                0xe594c028, 0xe12fff3c, 0xe1a00004, 0xe594c02c,
                0xe12fff3c, 0xe3a00000, 0xe8bd8010, 0xe320f000,
                0xe320f000, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe92d4010, 0xe1a04000, 0xe594c02c, 0xe12fff3c,
                0xe5940020, 0xe594c024, 0xe12fff3c, 0xe8bd8010,
                0xe320f000, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe320f000, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe92d4010, 0xe1a04000, 0xe594c02c, 0xe12fff3c,
                0xe594c024, 0xe12fff3c, 0xe2800001, 0xe5840028,
                0xe8bd8010,
            };
            const uint32_t scratch = 0xB6200000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            memcpy(memory.host(scratch), kCode, sizeof kCode);
            noteCodeCopiedOutOfAnImage(scratch, sizeof kCode);
            const uint32_t record_fn = scratch + 0x00, resumer_fn = scratch + 0x40;
            const uint32_t syncer_fn = scratch + 0x80, resumes_fn = scratch + 0xC0;
            const uint32_t where_fn = scratch + 0x100;
            const uint32_t count = scratch + 0x200;
            const uint32_t main_q = scratch + 0x210;
            const uint32_t timer_type = scratch + 0x214, add_type = scratch + 0x218;
            const uint32_t label = scratch + 0x220;
            memcpy(memory.host(label), "suspend", 8);
            const uint32_t stack_top = scratch + 0x10000 - 256;
            // The main queue and two source types, at addresses of this
            // probe's, as the bind gives an app that imported them theirs.
            bridge.noteDispatchVariable("__dispatch_main_q", main_q);
            bridge.noteDispatchVariable("__dispatch_source_type_timer", timer_type);
            bridge.noteDispatchVariable("__dispatch_source_type_data_add", add_type);

            Interpreter probe(img, memory, loader);
            // A C function through the guest's trap for it, with up to four
            // registers and then words on the stack, as the guest calls it.
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs,
                            std::initializer_list<uint32_t> stack = {}) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                memset(memory.host(stack_top), 0, 16);
                uint32_t at = 0;
                for (uint32_t v : regs) probe.cpu().r[at++] = v;
                at = 0;
                for (uint32_t v : stack) memory.write<uint32_t>(stack_top + 4 * at++, v);
                probe.cpu().lr() = 0;
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (!trap || idx == UINT32_MAX) {
                    printf("  no trap for %s\n", sym);
                    return 0;
                }
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %s: \033[33m%s\033[0m\n", sym, br.error.c_str());
                    return 0;
                }
                return probe.cpu().r[0];
            };
            // A block that records itself, and its slot.
            uint32_t next = scratch + 0x400;
            auto block = [&]() -> uint32_t {
                const uint32_t lit = next, slot = next + 28;
                next += 32;
                memory.write<uint32_t>(lit + 12, record_fn);
                memory.write<uint32_t>(lit + 20, count);
                memory.write<uint32_t>(lit + 24, slot);
                return lit;
            };
            auto ran = [&](uint32_t lit) { return memory.read<uint32_t>(lit + 28); };
            // A mark of this thread's own, numbered from the same count.
            auto mark = [&] {
                return __atomic_add_fetch(reinterpret_cast<uint32_t*>(memory.host(count)), 1u,
                                          __ATOMIC_SEQ_CST);
            };
            // The pump turned, as the main thread turns it, for a while: long
            // enough for a block handed to a thread to have run many times
            // over, which is what it did before the fix.
            auto settle = [&](int ms) {
                const auto until =
                    std::chrono::steady_clock::now() + std::chrono::milliseconds(ms);
                while (std::chrono::steady_clock::now() < until) {
                    bridge.pumpThreads(false, true);
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
            };
            auto wait_for = [&](auto done, double seconds) {
                const auto t0 = std::chrono::steady_clock::now();
                while (!done()) {
                    if (std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                            .count() >= seconds)
                        return false;
                    bridge.pumpThreads(false, true);
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
                return true;
            };
            // ...and without the pump: what only a thread already handed the
            // block can do.
            auto wait_unpumped = [&](auto done, double seconds) {
                const auto t0 = std::chrono::steady_clock::now();
                while (!done()) {
                    if (std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                            .count() >= seconds)
                        return false;
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
                return true;
            };
            auto yes = [](bool b) { return b ? "yes" : "no"; };
            auto queue = [&] { return call("_dispatch_queue_create", {label, 0}); };
            constexpr double kRun = 5.0;

            // ---- dispatch_async and dispatch_barrier_async
            {
                const uint32_t q = queue();
                const uint32_t a = block(), b = block();
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, a});
                call("_dispatch_barrier_async", {q, b});
                settle(60);
                const bool early = ran(a) != 0;
                const uint32_t resumed = mark();
                call("_dispatch_resume", {q});
                // The resume itself puts the first out, with no pump between.
                const bool at_once = wait_unpumped([&] { return ran(a) != 0; }, 1.0);
                const bool late = wait_for([&] { return ran(a) && ran(b); }, kRun);
                printf("  a block given to a suspended serial queue has run before the "
                       "resume: %s\n", yes(early));
                printf("  ...and after it: %s, numbered after the resume: %s\n", yes(late),
                       yes(ran(a) > resumed));
                printf("  ...put out by the resume, with no pump between: %s\n", yes(at_once));
                printf("  a barrier block given behind it runs after it: %s\n",
                       yes(ran(b) > ran(a) && ran(a)));
            }
            // ---- a suspend nests
            {
                const uint32_t q = queue();
                const uint32_t c = block();
                call("_dispatch_suspend", {q});
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, c});
                settle(30);
                call("_dispatch_resume", {q});
                settle(60);
                const bool once = ran(c) != 0;
                call("_dispatch_resume", {q});
                printf("  suspended twice and resumed once, the block has run: %s\n",
                       yes(once));
                printf("  ...and resumed again: %s\n",
                       yes(wait_for([&] { return ran(c) != 0; }, kRun)));
                // A resume with nothing to resume, which libdispatch ends the
                // process for: said, and the count left where it was.
                call("_dispatch_resume", {q});
                const uint32_t d = block(), e = block();
                call("_dispatch_async", {q, d});
                const bool running = wait_for([&] { return ran(d) != 0; }, kRun);
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, e});
                settle(60);
                const bool held = ran(e) == 0;
                call("_dispatch_resume", {q});
                printf("  a resume of a queue not suspended leaves it running: %s\n",
                       yes(running));
                printf("  ...and a suspend after it still holds: %s, until its resume: %s\n",
                       yes(held), yes(wait_for([&] { return ran(e) != 0; }, kRun)));
            }
            // ---- dispatch_after: its time comes, and the block waits
            {
                const uint32_t q = queue();
                const uint32_t f = block();
                call("_dispatch_suspend", {q});
                const uint32_t lo = call("_dispatch_time", {0, 0, 30000000u, 0});
                const uint32_t hi = probe.cpu().r[1];
                call("_dispatch_after", {lo, hi, q, f});
                settle(120);
                const bool early = ran(f) != 0;
                const uint32_t resumed = mark();
                call("_dispatch_resume", {q});
                const bool late = wait_for([&] { return ran(f) != 0; }, kRun);
                printf("  dispatch_after on a suspended queue, its time passed, has run "
                       "before the resume: %s\n", yes(early));
                printf("  ...and after it: %s\n", yes(late && ran(f) > resumed));
            }
            // ---- a block given behind one the queue still owes
            //
            // A dispatch_after of now is a dispatch_async, and on a serial
            // queue it is owed its turn before a block given after it. It
            // goes out to a thread at once (it waited for the main thread's
            // drain until 2026-12-17); the block behind it must not go out
            // past it, which the sleep, with no pump in it, gives it every
            // chance to do. The rule this held when the after waited on the
            // FIFO is asked again below, of a block given to a queue a drain
            // has just resumed.
            {
                const uint32_t q = queue();
                const uint32_t u = block(), v = block();
                call("_dispatch_after", {0, 0, q, u});
                call("_dispatch_async", {q, v});
                std::this_thread::sleep_for(std::chrono::milliseconds(60));
                const bool both = wait_for([&] { return ran(u) && ran(v); }, kRun);
                printf("  a block given behind a dispatch_after that is due runs after it: "
                       "%s\n", yes(both && ran(v) > ran(u)));
            }
            // ---- a block already running goes on to its end
            //
            // Held open on a mutex this thread took first, as --dispatch holds
            // its serial queue's block: its invoke is pthread_mutex_lock and
            // its literal the mutex.
            {
                const uint32_t q = queue();
                const uint32_t held = next;
                next += 64;
                memory.write<uint32_t>(held + 12, loader.trapForSymbol("_pthread_mutex_lock"));
                loader.trapForSymbol("_pthread_mutex_unlock");
                const uint32_t g = block();
                call("_pthread_mutex_lock", {held});
                call("_dispatch_async", {q, held});
                call("_dispatch_async", {q, g});
                const bool out = wait_for([&] { return bridge.queueThread(q) != 0; }, kRun);
                const uint32_t thread = bridge.queueThread(q);
                call("_dispatch_suspend", {q});
                call("_pthread_mutex_unlock", {held});
                const bool ended =
                    out && wait_for([&] { return bridge.threadFinished(thread); }, kRun);
                settle(60);
                const bool behind = ran(g) == 0;
                const uint32_t resumed = mark();
                call("_dispatch_resume", {q});
                const bool after = wait_for([&] { return ran(g) != 0; }, kRun);
                printf("  a block running when its queue is suspended ends: %s\n",
                       yes(ended));
                printf("  ...and the one behind it waits for the resume: %s\n",
                       yes(behind && after && ran(g) > resumed));
            }
            // ---- a target chain: a queue aimed at a suspended queue
            {
                const uint32_t q = queue(), target = queue();
                const uint32_t i = block();
                call("_dispatch_set_target_queue", {q, target});
                call("_dispatch_suspend", {target});
                call("_dispatch_async", {q, i});
                settle(60);
                const bool early = ran(i) != 0;
                const uint32_t resumed = mark();
                call("_dispatch_resume", {target});
                const bool late = wait_for([&] { return ran(i) != 0; }, kRun);
                printf("  a block on a queue whose target is suspended has run before "
                       "the resume: %s\n", yes(early));
                printf("  ...and after it: %s\n", yes(late && ran(i) > resumed));
            }
            // ---- a group's block, and the group's notify behind it
            {
                const uint32_t q = queue(), qn = queue();
                const uint32_t j = block(), k = block();
                const uint32_t group = call("_dispatch_group_create", {});
                call("_dispatch_suspend", {q});
                call("_dispatch_group_async", {group, q, j});
                call("_dispatch_group_notify", {group, qn, k});
                settle(60);
                const bool early_j = ran(j) != 0, early_k = ran(k) != 0;
                const uint32_t resumed = mark();
                call("_dispatch_resume", {q});
                const bool late = wait_for([&] { return ran(j) && ran(k); }, kRun);
                printf("  a group's block on a suspended queue, and the group's notify, "
                       "have run before the resume: %s, %s\n", yes(early_j), yes(early_k));
                printf("  ...and after it, the block first: %s\n",
                       yes(late && ran(j) > resumed && ran(k) > ran(j)));
            }
            // ---- a source is born suspended
            {
                const uint32_t q = queue();
                const uint32_t l = block();
                const uint32_t src = call("_dispatch_source_create", {timer_type, 0, 0, q});
                call("_dispatch_source_set_event_handler", {src, l});
                // Now, once: the start in r1:r2, the interval split across r3
                // and the stack, the leeway on the stack.
                call("_dispatch_source_set_timer", {src, 0, 0, 0}, {0, 0, 0});
                settle(60);
                const bool early = ran(l) != 0;
                call("_dispatch_resume", {src});
                printf("  a timer source never resumed has fired: %s\n", yes(early));
                printf("  ...and resumed: %s\n",
                       yes(wait_for([&] { return ran(l) != 0; }, kRun)));
            }
            {
                const uint32_t q = queue();
                const uint32_t m = block();
                const uint32_t src = call("_dispatch_source_create", {add_type, 0, 0, q});
                call("_dispatch_source_set_event_handler", {src, m});
                call("_dispatch_source_merge_data", {src, 1});
                settle(60);
                const bool early = ran(m) != 0;
                call("_dispatch_resume", {src});
                printf("  a data source never resumed, data merged, has run its handler: "
                       "%s\n", yes(early));
                printf("  ...and resumed: %s\n",
                       yes(wait_for([&] { return ran(m) != 0; }, kRun)));
            }
            // ---- cancelled before its first resume
            {
                const uint32_t q = queue();
                const uint32_t n = block(), o = block();
                const uint32_t src = call("_dispatch_source_create", {add_type, 0, 0, q});
                call("_dispatch_source_set_event_handler", {src, n});
                call("_dispatch_source_set_cancel_handler", {src, o});
                call("_dispatch_source_merge_data", {src, 1});
                call("_dispatch_source_cancel", {src});
                settle(60);
                const bool early = ran(o) != 0;
                call("_dispatch_resume", {src});
                const bool late = wait_for([&] { return ran(o) != 0; }, kRun);
                settle(60);
                printf("  a source cancelled before its first resume has run its cancel "
                       "handler: %s\n", yes(early));
                printf("  ...and resumed: %s, and its event handler never: %s\n", yes(late),
                       yes(ran(n) == 0));
            }
            // ---- dispatch_sync waits for the resume
            //
            // From this thread, the main one, with a block the suspend holds
            // ahead of it; a guest thread sleeps a tenth of a second, takes a
            // number and resumes the queue.
            {
                const uint32_t q = queue();
                const uint32_t p = block(), s = block();
                const uint32_t c = next;
                next += 32;
                memory.write<uint32_t>(c + 0, 100000);
                memory.write<uint32_t>(c + 4, loader.trapForSymbol("_usleep"));
                memory.write<uint32_t>(c + 8, q);
                memory.write<uint32_t>(c + 12, loader.trapForSymbol("_dispatch_resume"));
                memory.write<uint32_t>(c + 20, count);
                memory.write<uint32_t>(c + 24, c + 16);  // the resumer's number
                memory.write<uint32_t>(c + 28, record_fn);
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, p});
                const uint32_t thread = bridge.createThread(resumer_fn, c);
                call("_dispatch_sync", {q, s});
                const uint32_t resumed = memory.read<uint32_t>(c + 16);
                printf("  a dispatch_sync onto a suspended queue returns before the "
                       "resume: %s\n", yes(!thread || !resumed));
                printf("  ...and its block runs after the block the suspend held, behind "
                       "the resume: %s\n",
                       yes(resumed && ran(p) > resumed && ran(s) > ran(p)));
                wait_for([&] { return !thread || bridge.threadFinished(thread); }, kRun);
            }
            // ---- dispatch_sync from where a drain is, and resumed by work
            // that needs the main thread's drain or the main thread itself
            //
            // The literals of the two routines above: the queue at +32, the
            // block or the trap at +36, the trap at +40, the record at +44,
            // and the routine's own number at +48.
            const uint32_t sync_trap = loader.trapForSymbol("_dispatch_sync");
            const uint32_t resume_trap = loader.trapForSymbol("_dispatch_resume");
            auto literal = [&](uint32_t invoke, uint32_t w32, uint32_t w36, uint32_t w40) {
                const uint32_t lit = next;
                next += 64;
                memory.write<uint32_t>(lit + 12, invoke);
                memory.write<uint32_t>(lit + 20, count);
                memory.write<uint32_t>(lit + 24, lit + 48);
                memory.write<uint32_t>(lit + 32, w32);
                memory.write<uint32_t>(lit + 36, w36);
                memory.write<uint32_t>(lit + 40, w40);
                memory.write<uint32_t>(lit + 44, record_fn);
                return lit;
            };
            auto ran_lit = [&](uint32_t lit) { return memory.read<uint32_t>(lit + 48); };
            // Each routine arrived at once on a thread of its own first. Code
            // outside an image is lowered where the guest arrives in it, by
            // the instruction set the arrival names; a thread's start names
            // it, and a block's invoke the drain calls does not -- run from
            // there first, it is "no IR at pc". The guest's own blocks are in
            // its image and need none of this. Harmless: a sync onto a queue
            // that holds nothing, and the resume of a queue suspended once.
            const uint32_t main_np_trap = loader.trapForSymbol("_pthread_main_np");
            {
                const uint32_t warm_q = queue(), held_q = queue();
                const uint32_t w1 = literal(syncer_fn, warm_q, block(), sync_trap);
                const uint32_t w2 = literal(resumes_fn, held_q, resume_trap, 0);
                const uint32_t w3 = literal(where_fn, 0, main_np_trap, 0);
                call("_dispatch_suspend", {held_q});
                const uint32_t t1 = bridge.createThread(syncer_fn, w1);
                const uint32_t t2 = bridge.createThread(resumes_fn, w2);
                const uint32_t t3 = bridge.createThread(where_fn, w3);
                wait_for([&] { return (!t1 || bridge.threadFinished(t1)) &&
                                      (!t2 || bridge.threadFinished(t2)) &&
                                      (!t3 || bridge.threadFinished(t3)); }, kRun);
            }
            // From a block of the main queue, which the main thread's drain is
            // running -- as a measurement app's runner starts each case --
            // resumed by a guest thread. And a main-queue block given behind
            // it, which the device's main thread, blocked in the sync, does
            // not run until the sync returns.
            {
                const uint32_t q = queue();
                const uint32_t p = block(), s = block(), m = block();
                const uint32_t x = literal(syncer_fn, q, s, sync_trap);
                const uint32_t c = next;
                next += 32;
                memory.write<uint32_t>(c + 0, 100000);
                memory.write<uint32_t>(c + 4, loader.trapForSymbol("_usleep"));
                memory.write<uint32_t>(c + 8, q);
                memory.write<uint32_t>(c + 12, resume_trap);
                memory.write<uint32_t>(c + 20, count);
                memory.write<uint32_t>(c + 24, c + 16);
                memory.write<uint32_t>(c + 28, record_fn);
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, p});
                bridge.createThread(resumer_fn, c);
                call("_dispatch_async", {main_q, x});
                call("_dispatch_async", {main_q, m});
                wait_for([&] { return ran_lit(x) && ran(m); }, kRun);
                const uint32_t resumed = memory.read<uint32_t>(c + 16);
                printf("  a dispatch_sync from a main-queue block onto a suspended queue "
                       "returns before the resume: %s\n",
                       yes(!resumed || !ran_lit(x) || ran_lit(x) < resumed));
                printf("  ...and its block runs after the block the suspend held, behind "
                       "the resume: %s\n",
                       yes(resumed && ran(p) > resumed && ran(s) > ran(p) &&
                           ran_lit(x) > ran(s)));
                printf("  ...and the main-queue block behind it runs once it has "
                       "returned: %s\n", yes(ran(m) && ran(m) > ran_lit(x)));
            }
            // The same, resumed by a dispatch_after on a global queue: a block
            // a device runs on a thread of its pool, and so does this side,
            // handed out by the reap of the wait the sync is in. (Until
            // 2026-12-17 the main thread's drain ran it, which the sync is
            // inside, and the wait ran it from runPoolBlocksFromMainWait.)
            {
                const uint32_t q = queue();
                const uint32_t p = block(), s = block();
                const uint32_t x = literal(syncer_fn, q, s, sync_trap);
                const uint32_t r = literal(resumes_fn, q, resume_trap, 0);
                const uint32_t gq = call("_dispatch_get_global_queue", {0, 0});
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, p});
                const uint32_t lo = call("_dispatch_time", {0, 0, 100000000u, 0});
                const uint32_t hi = probe.cpu().r[1];
                call("_dispatch_after", {lo, hi, gq, r});
                call("_dispatch_async", {main_q, x});
                wait_for([&] { return ran_lit(x) != 0; }, kRun + 1.0);
                printf("  a dispatch_sync from a main-queue block, resumed by a "
                       "dispatch_after on a global queue, returns before the resume: %s\n",
                       yes(!ran_lit(r) || !ran_lit(x) || ran_lit(x) < ran_lit(r)));
                printf("  ...and runs behind the resume and the held block: %s\n",
                       yes(ran_lit(r) && ran(p) > ran_lit(r) && ran(s) > ran(p) &&
                           ran_lit(x) > ran(s)));
            }
            // A guest thread's dispatch_sync, resumed by a block of the main
            // queue: the main thread's drain runs while a worker waits.
            {
                const uint32_t q = queue();
                const uint32_t p = block(), s = block();
                const uint32_t x = literal(syncer_fn, q, s, sync_trap);
                const uint32_t r = literal(resumes_fn, q, resume_trap, 0);
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, p});
                const uint32_t thread = bridge.createThread(syncer_fn, x);
                // Into its wait before the main queue is given the resume.
                std::this_thread::sleep_for(std::chrono::milliseconds(50));
                call("_dispatch_async", {main_q, r});
                wait_for([&] { return ran_lit(x) != 0; }, kRun + 3.0);
                printf("  a guest thread's dispatch_sync, resumed by a main-queue block, "
                       "runs behind the resume and the held block: %s\n",
                       yes(ran_lit(r) && ran(p) > ran_lit(r) && ran(s) > ran(p) &&
                           ran_lit(x) > ran(s)));
                wait_for([&] { return !thread || bridge.threadFinished(thread); }, kRun);
            }
            // The main thread's dispatch_sync, resumed by a worker that makes a
            // UI send first: on a device the worker makes it itself, and here
            // the main thread makes it for it (runOnMainThread), from inside
            // the wait. A host thread with a guest context of its own, as
            // --mainhops makes one.
            {
                const uint32_t q = queue();
                const uint32_t p = block(), s = block();
                // And a main-queue block given before the sync, which the
                // device's main thread, blocked in it, does not run meanwhile.
                const uint32_t mb = block();
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, p});
                call("_dispatch_async", {main_q, mb});
                std::atomic<bool> sent{false}, by_main{false};
                std::atomic<uint32_t> resumed{0};
                const uint32_t resume_idx = loader.importIndexForTrap(resume_trap);
                std::thread worker([&] {
                    armFaultStack();
                    Interpreter mine(img, memory, loader);
                    if (!bridge.adoptGuestContext()) return;
                    usleep(50000);
                    std::atomic<bool>* sp = &sent;
                    std::atomic<bool>* mp = &by_main;
                    bridge.runOnMainThread(^{
                        mp->store(pthread_main_np() != 0);
                        sp->store(true);
                    });
                    resumed = mark();
                    mine.cpu().r[0] = q;
                    mine.cpu().lr() = 0;
                    bridge.dispatch(mine, resume_idx);
                    bridge.releaseGuestContext();
                });
                call("_dispatch_sync", {q, s});
                const uint32_t returned = mark();
                // Not run while it waited: before the sync's own block. The
                // sync is this probe's outermost call into the guest, and the
                // end of an outermost call pumps (callGuest), so the block may
                // have run on the way out once the pace of the pump allowed --
                // which under a loaded host it did, after the wait was over.
                const bool main_held = ran(mb) == 0 || ran(mb) > ran(s);
                worker.join();
                printf("  a dispatch_sync on the main thread, resumed by a worker after a "
                       "UI send of its own, runs behind the resume and the held block: %s\n",
                       yes(resumed && ran(p) > resumed && ran(s) > ran(p) && returned > ran(s)));
                printf("  ...and the send was made by the main context while it waited: %s\n",
                       yes(sent && by_main));
                printf("  ...and a main-queue block given before it has not run while it "
                       "waited: %s\n", yes(main_held));
                wait_for([&] { return ran(mb) != 0; }, kRun);
            }
            // A block given to a serial queue that a block of the main queue
            // has just resumed, from the next main-queue block of the same
            // drain. The resume puts nothing out inside a drain (queueResumed)
            // and leaves the held block on the FIFO for the reap after it; the
            // block given meanwhile must not go out past it.
            const uint32_t async_trap = loader.trapForSymbol("_dispatch_async");
            {
                const uint32_t q = queue();
                const uint32_t p = block(), v = block();
                const uint32_t r = literal(resumes_fn, q, resume_trap, 0);
                const uint32_t x = literal(syncer_fn, q, v, async_trap);
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, p});
                call("_dispatch_async", {main_q, r});
                call("_dispatch_async", {main_q, x});
                wait_for([&] { return ran(p) && ran(v); }, kRun);
                printf("  a block given to a queue a main-queue block has just resumed runs "
                       "after the block the resume let go: %s\n",
                       yes(ran_lit(r) && ran(p) > ran_lit(r) && ran(v) > ran(p)));
            }

            // ---- a dispatch_sync waits for the resume however long it takes
            //
            // Six seconds, past the five a wait for a resume once gave up at,
            // from the main thread and from a guest thread at once: each queue
            // is resumed by a guest thread that sleeps first.
            {
                const uint32_t qm = queue(), qh = queue();
                const uint32_t pm = block(), sm = block(), ph = block(), sh = block();
                const uint32_t xh = literal(syncer_fn, qh, sh, sync_trap);
                auto resumer = [&](uint32_t q) {
                    const uint32_t c = next;
                    next += 32;
                    memory.write<uint32_t>(c + 0, 6000000);
                    memory.write<uint32_t>(c + 4, loader.trapForSymbol("_usleep"));
                    memory.write<uint32_t>(c + 8, q);
                    memory.write<uint32_t>(c + 12, resume_trap);
                    memory.write<uint32_t>(c + 20, count);
                    memory.write<uint32_t>(c + 24, c + 16);
                    memory.write<uint32_t>(c + 28, record_fn);
                    return c;
                };
                const uint32_t cm = resumer(qm), ch = resumer(qh);
                call("_dispatch_suspend", {qm});
                call("_dispatch_suspend", {qh});
                call("_dispatch_async", {qm, pm});
                call("_dispatch_async", {qh, ph});
                const uint32_t rm = bridge.createThread(resumer_fn, cm);
                const uint32_t rh = bridge.createThread(resumer_fn, ch);
                const uint32_t th = bridge.createThread(syncer_fn, xh);
                const auto t0 = std::chrono::steady_clock::now();
                call("_dispatch_sync", {qm, sm});
                const double waited =
                    std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
                const uint32_t returned = mark();
                wait_for([&] { return ran_lit(xh) != 0; }, kRun);
                const uint32_t resumed_m = memory.read<uint32_t>(cm + 16);
                const uint32_t resumed_h = memory.read<uint32_t>(ch + 16);
                printf("  a dispatch_sync on the main thread onto a suspended queue resumed six "
                       "seconds later returns before the resume: %s\n",
                       yes(!rm || !resumed_m || returned < resumed_m));
                printf("  ...and its block runs after the block the suspend held, behind the "
                       "resume: %s, having waited more than five seconds: %s\n",
                       yes(resumed_m && ran(pm) > resumed_m && ran(sm) > ran(pm) &&
                           returned > ran(sm)),
                       yes(waited > 5.5));
                printf("  a guest thread's dispatch_sync onto a suspended queue resumed six "
                       "seconds later runs behind the resume and the held block: %s\n",
                       yes(rh && th && resumed_h && ran(ph) > resumed_h && ran(sh) > ran(ph) &&
                           ran_lit(xh) > ran(sh)));
                wait_for([&] { return (!rm || bridge.threadFinished(rm)) &&
                                      (!rh || bridge.threadFinished(rh)) &&
                                      (!th || bridge.threadFinished(th)); }, kRun);
            }

            // ---- dispatch_after on a queue whose blocks go to threads
            //
            // When its time comes the block goes to its queue as a
            // dispatch_async's does: to a thread for a serial queue of the
            // guest's and for a global queue, to the main thread for the main
            // queue and a queue aimed at it. Each block says where it ran:
            // 1 on a thread, 2 on the main one, 0 not at all.
            auto where = [&] { return literal(where_fn, 0, main_np_trap, 0); };
            auto on = [&](uint32_t lit) { return memory.read<uint32_t>(lit + 40); };
            auto after = [&](uint32_t q, uint32_t lit, uint32_t ns) {
                const uint32_t lo = call("_dispatch_time", {0, 0, ns, 0});
                const uint32_t hi = probe.cpu().r[1];
                call("_dispatch_after", {lo, hi, q, lit});
            };
            {
                const uint32_t q = queue(), qt = queue();
                const uint32_t gq = call("_dispatch_get_global_queue", {0, 0});
                call("_dispatch_set_target_queue", {qt, main_q});
                const uint32_t a = where(), g = where(), m = where(), t = where();
                after(q, a, 30000000u);
                after(gq, g, 30000000u);
                after(main_q, m, 30000000u);
                after(qt, t, 30000000u);
                wait_for([&] { return on(a) && on(g) && on(m) && on(t); }, kRun);
                printf("  a dispatch_after on a serial queue runs on a thread that is not the "
                       "main one: %s\n", yes(on(a) == 1));
                printf("  ...on a global queue: %s\n", yes(on(g) == 1));
                printf("  ...and on the main queue and a queue aimed at it, on the main thread: "
                       "%s, %s\n", yes(on(m) == 2), yes(on(t) == 2));
            }
            // In the serial queue's order: given to the queue when its time
            // comes, so after an async block given right after it and before
            // one given once its time has passed, the queue kept busy past
            // that time by a block held on a mutex this thread took first.
            {
                const uint32_t q = queue();
                const uint32_t held = next;
                next += 64;
                memory.write<uint32_t>(held + 12, loader.trapForSymbol("_pthread_mutex_lock"));
                const uint32_t a = where(), b = block(), d = block();
                call("_pthread_mutex_lock", {held});
                call("_dispatch_async", {q, held});
                after(q, a, 30000000u);
                call("_dispatch_async", {q, b});
                settle(120);
                call("_dispatch_async", {q, d});
                call("_pthread_mutex_unlock", {held});
                wait_for([&] { return ran_lit(a) && ran(b) && ran(d); }, kRun);
                printf("  a dispatch_after on a serial queue busy past its time runs after the "
                       "async block given right after it and before the one given after its "
                       "time: %s\n",
                       yes(ran(b) && ran_lit(a) > ran(b) && ran(d) > ran_lit(a)));
                printf("  ...on a thread that is not the main one: %s\n", yes(on(a) == 1));
            }
            // Held by a suspend, and given to the queue at its time all the
            // same: ahead of a block given to the suspended queue after it.
            {
                const uint32_t q = queue();
                const uint32_t a = where(), b = block();
                call("_dispatch_suspend", {q});
                after(q, a, 30000000u);
                settle(120);
                call("_dispatch_async", {q, b});
                settle(30);
                const bool early = ran_lit(a) != 0;
                const uint32_t resumed = mark();
                call("_dispatch_resume", {q});
                wait_for([&] { return ran_lit(a) && ran(b); }, kRun);
                printf("  a dispatch_after on a suspended serial queue, its time passed, runs "
                       "before the resume: %s\n", yes(early));
                printf("  ...and after it, on a thread that is not the main one, ahead of a "
                       "block given after its time: %s\n",
                       yes(ran_lit(a) > resumed && on(a) == 1 && ran(b) > ran_lit(a)));
            }
            // ---- the main queue and a global queue, which libdispatch
            // neither suspends nor resumes
            {
                const uint32_t mq = main_q;
                const uint32_t r = block();
                call("_dispatch_suspend", {mq});
                call("_dispatch_async", {mq, r});
                const bool drained = wait_for([&] { return ran(r) != 0; }, 1.0);
                call("_dispatch_resume", {mq});
                printf("  the main queue suspended runs its block at the next drain: %s\n",
                       yes(drained));
                const uint32_t gq = call("_dispatch_get_global_queue", {0, 0});
                const uint32_t t = block();
                call("_dispatch_suspend", {gq});
                call("_dispatch_async", {gq, t});
                const bool global = wait_for([&] { return ran(t) != 0; }, kRun);
                call("_dispatch_resume", {gq});
                printf("  a global queue suspended runs its block: %s\n", yes(global));
            }

            // ---- the session's end ends a wait for a resume that never comes
            //
            // On the main thread, the end that reaches a wait there: a
            // goodbye's budget spent, as -applicationWillTerminate: waiting
            // in a dispatch_sync would spend it. A second, not two seconds,
            // so that a wait the five seconds ended would read as too long.
            {
                const uint32_t q = queue();
                const uint32_t p = block(), s = block();
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, p});
                bridge.beginGoodbyeBudgetForProbe(1.0);
                const auto t0 = std::chrono::steady_clock::now();
                call("_dispatch_sync", {q, s});
                const double waited =
                    std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
                bridge.beginGoodbyeBudgetForProbe(0.0);
                printf("  a main-thread dispatch_sync onto a suspended queue never resumed, "
                       "inside a goodbye, ends when the goodbye's time is spent: %s\n",
                       yes(waited >= 0.9 && waited < 3.0));
                printf("  ...and the block the suspend holds has not run: %s\n", yes(ran(p) == 0));
            }
            // And a guest thread's, which the launcher's stop finds waiting:
            // the teardown stops the hosted threads, and gives each three
            // seconds before it leaves it to finish on its own. Last, since
            // the session is over after it.
            {
                const uint32_t q = queue();
                const uint32_t p = block(), s = block();
                const uint32_t x = literal(syncer_fn, q, s, sync_trap);
                call("_dispatch_suspend", {q});
                call("_dispatch_async", {q, p});
                const uint32_t thread = bridge.createThread(syncer_fn, x);
                settle(300);
                const bool waiting = thread && !bridge.threadFinished(thread) && ran(s) == 0;
                const auto t0 = std::chrono::steady_clock::now();
                bridge.shutdown();
                const double took =
                    std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
                printf("  a guest thread's dispatch_sync onto a suspended queue never resumed "
                       "is still waiting: %s\n", yes(waiting));
                printf("  ...and the session's end stops it at once: %s, the queue's blocks "
                       "not run: %s\n",
                       yes(took < 2.0), yes(ran(p) == 0 && ran(s) == 0));
            }
            return 0;
        }

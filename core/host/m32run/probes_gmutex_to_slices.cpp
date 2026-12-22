// Part of core/host/m32run.cpp: main's probes --gmutex, --parallel, --threads and --slices.
        if (do_gmutex) {
            hdr("guest mutex");
            // The guest's own pthread_mutex, driven through the guest's own
            // import trap by two host threads that really are two guest
            // contexts.
            //
            // What is being falsified is not a count. IOS32_GUEST_MUTEX=0 puts
            // the old answer back -- `ret32(cpu, 0)` and nothing else -- and
            // this probe has to *detect* that, by content, in both halves. A
            // lost-increment count could pass by luck on a machine that never
            // overlapped the two threads; a shared buffer that has to hold one
            // thread's byte from end to end cannot, because a single overlap
            // leaves the other thread's byte in it.
            //
            // The addresses are just scratch. The table is keyed by guest
            // address and never reads what is there, which is what a real
            // pthread_mutex_t's contents are to this bridge as well: the guest
            // may put anything in the object it hands us.
            constexpr uint32_t kScratch = 0xB1000000u;
            constexpr uint32_t kScratchSize = 0x10000u;
            {
                std::string perr;
                if (!memory.mapRange(kScratch, kScratchSize, kProtRead | kProtWrite,
                                  &perr) || !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
            }
            memset(memory.host(kScratch), 0, kScratchSize);
            const uint32_t mtx = kScratch + 0x40;
            const uint32_t witness = kScratch + 0x1000;   // shared, stamped
            const uint32_t counter = kScratch + 0x4000;   // read-modify-write
            constexpr uint32_t kWitness = 4096;

            uint32_t lock_idx = UINT32_MAX, unlock_idx = UINT32_MAX,
                     try_idx = UINT32_MAX, destroy_idx = UINT32_MAX;
            for (size_t i = 0; i < loader.imports().size(); ++i) {
                const std::string& s = loader.imports()[i].symbol;
                if (s == "_pthread_mutex_lock") lock_idx = (uint32_t)i;
                if (s == "_pthread_mutex_unlock") unlock_idx = (uint32_t)i;
                if (s == "_pthread_mutex_trylock") try_idx = (uint32_t)i;
                if (s == "_pthread_mutex_destroy") destroy_idx = (uint32_t)i;
            }
            if (lock_idx == UINT32_MAX || unlock_idx == UINT32_MAX) {
                printf("  this app does not import pthread_mutex_lock/unlock\n");
                return 0;
            }
            auto call = [&](Interpreter& p, uint32_t idx, uint32_t arg) {
                p.cpu().r[0] = arg;
                p.cpu().sp() = kScratch + kScratchSize - 4096;
                p.cpu().lr() = 0;
                bridge.dispatch(p, idx);
                return p.cpu().r[0];
            };

            // ---- ownership is by guest context, on one host thread
            //
            // The case a host mutex cannot express, and the reason the table
            // exists at all. Every line below runs on *this* thread: a
            // std::recursive_mutex would have let the stranger straight in,
            // because the host thread already owns it, and the emulator would
            // then be certifying that two contexts are not both inside a
            // section they are both inside.
            //
            // Every question is asked with trylock and from the main context,
            // so that asking does not itself move the depth -- and so that a
            // wrong answer is a printed word rather than a hang. All four
            // answers flip under IOS32_GUEST_MUTEX=0, where trylock is
            // `ret32(cpu, 0)`.
            if (try_idx != UINT32_MAX) {
                Interpreter one(img, memory, loader);
                const uint32_t id = bridge.adoptGuestContext();
                // Re-adopting has to land on the same slot, or the sequence
                // below is asking about somebody else. It does because
                // releaseGuestContext leaves the slot done-but-free and the
                // scan takes the first of those.
                auto as_context = [&] {
                    return bridge.adoptGuestContext() == id;
                };
                auto as_stranger = [&] { bridge.releaseGuestContext(); };
                printf("  adopted context %#x on this host thread\n", id);
                call(one, lock_idx, mtx);
                call(one, lock_idx, mtx);   // the same section, re-entered
                as_stranger();
                printf("  held by another context on this same host thread: "
                       "trylock %s\n",
                       call(one, try_idx, mtx) ? "refused" : "took");
                // An unlock from a context that does not own it is ignored --
                // CRI unlocks defensively, and the guest ran before this table
                // existed. What must not happen is that it frees the section
                // somebody else is inside.
                call(one, unlock_idx, mtx);
                printf("  after a stranger's unlock: trylock %s\n",
                       call(one, try_idx, mtx) ? "refused" : "took");
                bool same = as_context();
                call(one, unlock_idx, mtx);
                as_stranger();
                printf("  one unlock of two%s: trylock %s\n",
                       same ? "" : " (on a different context!)",
                       call(one, try_idx, mtx) ? "refused" : "took");
                same = as_context();
                call(one, unlock_idx, mtx);
                as_stranger();
                printf("  and the second%s: trylock %s\n",
                       same ? "" : " (on a different context!)",
                       call(one, try_idx, mtx) ? "refused" : "took");
                call(one, unlock_idx, mtx);  // the trylock above took it
                // Held once, and unlocked by somebody else -- which a default
                // mutex on Darwin honours. Marmalade's loader unlocks what a
                // function it ran on the main thread locked, and refused, the
                // mutex was the main context's for good.
                same = as_context();
                call(one, lock_idx, mtx);
                as_stranger();
                call(one, unlock_idx, mtx);
                printf("  held once, then a stranger's unlock%s: trylock %s\n",
                       same ? "" : " (on a different context!)",
                       call(one, try_idx, mtx) ? "refused" : "took");
                call(one, unlock_idx, mtx);
                // ...and not a recursive one, which libpthread owner-checks:
                // PTHREAD_RECURSIVE_MUTEX_INITIALIZER's signature, written
                // before the first lock as the static initialiser would.
                const uint32_t rmtx = kScratch + 0x80;
                memory.write<uint32_t>(rmtx, 0x32AAABA2u);
                same = as_context();
                call(one, lock_idx, rmtx);
                as_stranger();
                call(one, unlock_idx, rmtx);
                printf("  a recursive one held once, then a stranger's unlock%s: trylock %s\n",
                       same ? "" : " (on a different context!)",
                       call(one, try_idx, rmtx) ? "refused" : "took");
                same = as_context();
                call(one, unlock_idx, rmtx);
                as_stranger();
            } else {
                printf("  this app does not import pthread_mutex_trylock\n");
            }

            // ---- an rwlock's readers share it
            //
            // Two contexts on this one host thread, as above. A reader that
            // waits inside its section for another context which then wants
            // to read the same lock is Titanium's TiViewProxy children: as a
            // mutex the second reader waited for the first for good.
            {
                auto import_of = [&](const char* sym) {
                    loader.trapForSymbol(sym);
                    for (size_t i = 0; i < loader.imports().size(); ++i) {
                        if (loader.imports()[i].symbol == sym) return (uint32_t)i;
                    }
                    return UINT32_MAX;
                };
                const uint32_t rd = import_of("_pthread_rwlock_rdlock");
                const uint32_t tryrd = import_of("_pthread_rwlock_tryrdlock");
                const uint32_t trywr = import_of("_pthread_rwlock_trywrlock");
                const uint32_t un = import_of("_pthread_rwlock_unlock");
                const uint32_t rw = kScratch + 0xC0;
                Interpreter one(img, memory, loader);
                const uint32_t id = bridge.adoptGuestContext();
                auto as_context = [&] { return bridge.adoptGuestContext() == id; };
                auto as_stranger = [&] { bridge.releaseGuestContext(); };
                call(one, rd, rw);  // the owner reads
                as_stranger();
                printf("  rwlock read by another context: tryrdlock %s, trywrlock %s\n",
                       call(one, tryrd, rw) ? "refused" : "took",
                       call(one, trywr, rw) ? "refused" : "took");
                // The owner goes while the second reader is still inside: the
                // lock is the reader's now, so a writer is still kept out.
                bool same = as_context();
                call(one, un, rw);
                const uint32_t writer_while_read = call(one, trywr, rw);
                if (!writer_while_read) call(one, un, rw);
                as_stranger();
                printf("  the first reader gone%s, the second still reading: trywrlock %s\n",
                       same ? "" : " (on a different context!)",
                       writer_while_read ? "refused" : "took");
                call(one, un, rw);
                same = as_context();
                const uint32_t writer_after = call(one, trywr, rw);
                printf("  both readers gone%s: trywrlock %s\n",
                       same ? "" : " (on a different context!)",
                       writer_after ? "refused" : "took");
                if (!writer_after) call(one, un, rw);
                // And a writer keeps a reader out.
                call(one, trywr, rw);
                as_stranger();
                printf("  written by another context: tryrdlock %s\n",
                       call(one, tryrd, rw) ? "refused" : "took");
                same = as_context();
                call(one, un, rw);
                as_stranger();
            }

            // ---- a host thread that adopted nothing, which is every one of
            //      them in the app
            //
            // The arm above adopts a context on purpose and the arm below
            // does it on both threads. Nothing in the app calls
            // adoptGuestContext at all -- see its own comment saying so -- so
            // a framework calling the guest back on a thread of its own
            // arrives with current_thread_ null, and contextId() answers it
            // with the *main context's* identity. This is that thread.
            //
            // The main context takes the section and stays in it. Then a
            // second host thread, adopting nothing, asks for the same mutex
            // with trylock -- which cannot hang whatever the answer is. If it
            // is told it may enter, the two are not two contexts to this
            // table, and every guest critical section a framework calls into
            // is open for the length of the callback.
            //
            // Printed rather than asserted here, because the harness's job is
            // to make the fact readable; run_tests reads the word.
            if (try_idx != UINT32_MAX) {
                Interpreter mainp(img, memory, loader);
                call(mainp, lock_idx, mtx);
                uint32_t answer = 0, adopted_answer = 0;
                std::thread stranger([&] {
                    armFaultStack();
                    Interpreter p(img, memory, loader);
                    answer = call(p, try_idx, mtx);
                    // Only if it got in, and it is the borrowed identity that
                    // makes this an unlock of somebody else's section.
                    if (!answer) call(p, unlock_idx, mtx);

                    // The same thread again, through the call trampolineCall
                    // now makes on the way into every off-main callback. One
                    // line apart, and it is the whole of the change: with a
                    // context of its own this thread is not the main context
                    // and the section is closed to it.
                    if (bridge.adoptCallbackContext()) {
                        adopted_answer = call(p, try_idx, mtx);
                        if (!adopted_answer) call(p, unlock_idx, mtx);
                        // Every diagnostic that walks threads_ now sees a slot
                        // that holds an identity and nothing else -- no start
                        // routine and no interpreter of ours; see
                        // adoptGuestContext. logProgress read `interpreter->steps()`
                        // for every slot, and on a guest's launch that
                        // was a null dereference at offset 0x2a0 the moment a
                        // framework callback got a context: the heartbeat that
                        // says the app is alive killed it. Called here because
                        // this is the only place in the suite where such a slot
                        // exists at all.
                        bridge.logProgress(0);
                        bridge.releaseGuestContext();
                    } else {
                        // No slot left. Reported rather than hidden: the
                        // fallback is the borrow, so the line below would be
                        // measuring the wrong thing.
                        adopted_answer = UINT32_MAX;
                    }
                });
                stranger.join();
                printf("  held by the main context, a host thread that adopted "
                       "nothing: trylock %s\n", answer ? "refused" : "took");
                printf("  and the same thread with a callback context: trylock "
                       "%s\n",
                       adopted_answer == UINT32_MAX ? "not asked (no slot)"
                       : adopted_answer            ? "refused"
                                                   : "took");
                call(mainp, unlock_idx, mtx);
            }

            // ---- a callback's wait has a bound, and a thread body's has none
            //
            // The main context holds the section for longer than a callback
            // is allowed to wait. A callback's context waits out its second
            // and takes the section over, because its host thread is lent and
            // somebody may be waiting for it. A thread body's context, marked
            // the way trampolineCall marks one, waits for the unlock, as a
            // hosted thread would. Taking the section over is two contexts
            // inside it. A sound-loading thread's body did that, and the main
            // context then faulted.
            //
            // Each one has a mutex of its own, so neither half depends on how
            // the other left its mutex.
            {
                Interpreter mainp(img, memory, loader);
                struct Waited { double seconds = -1; uint64_t seized = 0; bool slot = false; };
                auto wait_on = [&](uint32_t m, bool body, double hold) {
                    Waited w;
                    call(mainp, lock_idx, m);
                    const uint64_t before = bridge.callbackMutexSeized();
                    std::atomic<bool> in{false};
                    std::thread waiter([&] {
                        armFaultStack();
                        Interpreter p(img, memory, loader);
                        if (!bridge.adoptCallbackContext()) return;
                        w.slot = true;
                        if (body) bridge.markThreadBody();
                        const auto t0 = std::chrono::steady_clock::now();
                        call(p, lock_idx, m);
                        w.seconds = std::chrono::duration<double>(
                            std::chrono::steady_clock::now() - t0).count();
                        in.store(true);
                        call(p, unlock_idx, m);
                        bridge.releaseGuestContext();
                    });
                    const auto start = std::chrono::steady_clock::now();
                    while (!in.load() &&
                           std::chrono::duration<double>(
                               std::chrono::steady_clock::now() - start).count() < hold)
                        std::this_thread::sleep_for(std::chrono::milliseconds(10));
                    call(mainp, unlock_idx, m);
                    waiter.join();
                    w.seized = bridge.callbackMutexSeized() - before;
                    return w;
                };
                const Waited cb = wait_on(kScratch + 0xC0, false, 1.6);
                const Waited body = wait_on(kScratch + 0x100, true, 1.6);
                auto say = [](const char* who, const Waited& w) {
                    if (!w.slot) {
                        printf("  %s, the main context holding it 1.6 s: not asked (no slot)\n", who);
                        return;
                    }
                    printf("  %s, the main context holding it 1.6 s: in after %.1f s, %s\n",
                           who, w.seconds, w.seized ? "took it over" : "after the unlock");
                };
                say("a callback's lock", cb);
                say("a thread body's lock", body);
            }

            // ---- and the two pools do not starve each other
            //
            // An adopted context sits in the same table as a guest thread,
            // because it has to be found by identity and has to carry a lock
            // count of its own. It must not sit in the same *bound*: a
            // callback that adopts and does not come back holds its slot for
            // as long as it runs, and the guest's own threadMain -- an
            // NSThread whose body is a run loop -- is exactly that shape.
            // Eight of those against one bound of eight and createThread has
            // nothing left, which is the failure its comment already
            // describes from the last time it happened: every later
            // pthread_create fails silently and the scene never changes.
            //
            // So: fill the callback pool from host threads of their own, and
            // ask what the guest has left while they are all inside.
            {
                const size_t room_before = bridge.guestThreadRoom();
                std::atomic<int> in{0};
                std::atomic<bool> go{true};
                std::atomic<size_t> got{0};
                size_t room_during = 0, adopt_room_during = 0;
                std::vector<std::thread> holders;
                const size_t want = 8;
                for (size_t i = 0; i < want; ++i) {
                    holders.emplace_back([&] {
                        armFaultStack();
                        if (bridge.adoptCallbackContext())
                            got.fetch_add(1, std::memory_order_relaxed);
                        ++in;
                        while (go.load()) std::this_thread::yield();
                        bridge.releaseGuestContext();
                    });
                }
                while (in.load() < (int)want) std::this_thread::yield();
                room_during = bridge.guestThreadRoom();
                adopt_room_during = bridge.adoptedContextRoom();

                // ---- and a thread's body past the pool is one of the guest's
                //
                // With all eight inside, a ninth entry. A callback goes
                // without, and answers pthread_self with the main context's
                // identity for its length. The body of a thread the guest
                // started must not: whatever it does to what is kept per
                // thread -- making no GL context current on its way out, for
                // one -- it would do to the main thread's. It is given a
                // slot out of the guest's threads' room, counted there, and
                // gives it back.
                const uint32_t main_id = bridge.guestContextId();
                uint32_t callback_id = 0, body_id = 0;
                bool callback_got = true, body_got = false;
                size_t room_with_body = 0, adopt_room_with_body = 0;
                std::thread ninth([&] {
                    armFaultStack();
                    callback_got = bridge.adoptCallbackContext();
                    callback_id = bridge.guestContextId();
                    if (callback_got) bridge.releaseGuestContext();
                    body_got = bridge.adoptCallbackContext(true);
                    body_id = bridge.guestContextId();
                    room_with_body = bridge.guestThreadRoom();
                    adopt_room_with_body = bridge.adoptedContextRoom();
                    if (body_got) bridge.releaseGuestContext();
                });
                ninth.join();
                const size_t room_after_body = bridge.guestThreadRoom();
                // And not into the last of that room: bodies are started
                // until one is refused, and what is left then is
                // pthread_create's.
                std::atomic<int> bodies_in{0};
                std::atomic<size_t> bodies_got{0};
                std::vector<std::thread> bodies;
                for (size_t i = 0; i < room_before; ++i) {
                    bodies.emplace_back([&] {
                        armFaultStack();
                        const bool mine = bridge.adoptCallbackContext(true);
                        if (mine) bodies_got.fetch_add(1, std::memory_order_relaxed);
                        ++bodies_in;
                        while (go.load()) std::this_thread::yield();
                        if (mine) bridge.releaseGuestContext();
                    });
                }
                while (bodies_in.load() < (int)room_before) std::this_thread::yield();
                const size_t room_with_bodies = bridge.guestThreadRoom();
                go.store(false);
                for (std::thread& t : holders) t.join();
                for (std::thread& t : bodies) t.join();
                printf("  %zu of %zu callback contexts taken; the guest had "
                       "room for %zu threads before and %zu with all of them "
                       "inside, and the callback pool had %zu left\n",
                       got.load(), want, room_before, room_during,
                       adopt_room_during);
                printf("  a ninth entry, the pool full: a callback %s (it is %s), "
                       "a thread's body %s (it is %s); the guest had room for "
                       "%zu threads with the body inside and %zu after, and the "
                       "callback pool had %zu left\n",
                       callback_got ? "got a context" : "went without",
                       callback_id == main_id ? "the main context" : "a context of its own",
                       body_got ? "got a context" : "went without",
                       !body_id || body_id == main_id ? "the main context"
                                                      : "a context of its own",
                       room_with_body, room_after_body, adopt_room_with_body);
                printf("  %zu of %zu more bodies got one, which left the guest "
                       "room for %zu threads; all out, it has room for %zu\n",
                       bodies_got.load(), room_before, room_with_bodies,
                       bridge.guestThreadRoom());
            }

            // ---- two host threads, one guest mutex, checked by content
            //
            // Each round: take the mutex, stamp the whole witness with this
            // thread's byte, give the core away, and check the stamp is still
            // ours end to end. Two contexts inside at once leave the other
            // one's byte behind, and one byte is enough. The yield is there to
            // make the window wide rather than to make the check valid -- what
            // makes it valid is that a torn witness cannot happen while the
            // mutex works, however narrow the window is.
            //
            // The counter is the second, weaker assertion, kept because it
            // catches a different failure: a read-modify-write of a guest word
            // through the *host*, with no LDREX in sight, so it counts sections
            // entered rather than bytes overwritten.
            constexpr int kThreads = 2;
            constexpr int kRounds = 4000;
            std::atomic<int> ready{0}, prelude_done{0};
            std::atomic<uint64_t> torn{0};
            std::atomic<bool> holder_in{false};
            std::atomic<double> waited_ms{0.0};
            std::atomic<bool> prelude_torn{false};
            const uint64_t contended_before = bridge.mutexContentions();
            const uint64_t waits_before = bridge.mutexWaits();
            auto worker = [&](int id) {
                armFaultStack();
                // A context of its own, and with it the right to really block:
                // this thread runs one guest context and nothing waits on it,
                // so a mutex it cannot have is a condition variable rather
                // than a spin. That is the branch real guest threads will take
                // and the only reason this probe is two host threads.
                bridge.adoptGuestContext();
                Interpreter p(img, memory, loader);
                ++ready;
                while (ready.load() < kThreads) std::this_thread::yield();
                uint8_t* w = (uint8_t*)memory.host(witness);

                // ---- one collision that is arranged rather than hoped for
                //
                // The loop below leaves overlap to the scheduler, and the
                // scheduler declines: measured, 29 of 8000 acquires ever found
                // the mutex held, because a thread that has just released it
                // is still running and takes it again long before the one it
                // woke gets a core. That is real behaviour and not a fault in
                // the probe -- but it means "the blocking path ran at all"
                // cannot rest on it. So one collision is built: the first
                // context takes the section and stays in it for a fixed
                // twenty milliseconds while the second walks into the lock.
                //
                // Both halves are readable from the outside. With the mutex
                // real the second context's lock takes about twenty
                // milliseconds and the first one's stamp is still its own when
                // it looks; with IOS32_GUEST_MUTEX=0 the lock takes no time at
                // all and the first context finds the second's byte in its own
                // witness.
                constexpr int kHoldMs = 20;
                if (id == 0) {
                    call(p, lock_idx, mtx);
                    memset(w, 'A', kWitness);
                    holder_in.store(true);
                    std::this_thread::sleep_for(std::chrono::milliseconds(kHoldMs));
                    for (uint32_t o = 0; o < kWitness; ++o)
                        if (w[o] != 'A') { prelude_torn.store(true); break; }
                    call(p, unlock_idx, mtx);
                } else {
                    while (!holder_in.load()) std::this_thread::yield();
                    const auto t0 = std::chrono::steady_clock::now();
                    call(p, lock_idx, mtx);
                    waited_ms.store(std::chrono::duration<double, std::milli>(
                                        std::chrono::steady_clock::now() - t0)
                                        .count());
                    memset(w, 'A' + id, kWitness);
                    call(p, unlock_idx, mtx);
                }
                ++prelude_done;
                while (prelude_done.load() < kThreads) std::this_thread::yield();

                for (int n = 0; n < kRounds; ++n) {
                    call(p, lock_idx, mtx);
                    memset(w, 'A' + id, kWitness);
                    std::this_thread::yield();
                    for (uint32_t o = 0; o < kWitness; ++o) {
                        if (w[o] != (uint8_t)('A' + id)) {
                            torn.fetch_add(1, std::memory_order_relaxed);
                            break;
                        }
                    }
                    memory.write<uint32_t>(counter, memory.read<uint32_t>(counter) + 1);
                    call(p, unlock_idx, mtx);
                }
                bridge.releaseGuestContext();
            };
            {
                std::vector<std::thread> ts;
                for (int i = 1; i < kThreads; ++i) ts.emplace_back(worker, i);
                worker(0);
                for (std::thread& t : ts) t.join();
            }
            printf("  the arranged collision: the second context waited %.0f ms, "
                   "the first one's stamp %s\n", waited_ms.load(),
                   prelude_torn.load() ? "was overwritten" : "survived");
            printf("  %d host threads x %d sections: %llu torn, counter %u of "
                   "%u, %llu found it held, %llu of those really waited\n",
                   kThreads, kRounds, (unsigned long long)torn.load(),
                   memory.read<uint32_t>(counter), (unsigned)(kThreads * kRounds),
                   (unsigned long long)(bridge.mutexContentions() - contended_before),
                   (unsigned long long)(bridge.mutexWaits() - waits_before));

            // ---- the hand-off, swept across the window it can be lost in
            //
            // An uncontended release does not take the table lock (see
            // ObjCBridge::guestMutexFreed). What that costs is a window: a
            // context that has evaluated its wait predicate, found the mutex
            // held, and not yet gone to sleep is holding the table lock, and a
            // notify made in that window is lost. A lost notify there is not a
            // delay, it is a hang -- branch (1)'s wait has no timeout -- so
            // the releaser reads a count of sleepers *after* clearing the
            // owner and the sleeper raises it *before* reading the owner, both
            // sequentially consistent, so at least one of the two sees the
            // other.
            //
            // The loop above cannot test that: it leaves overlap to the
            // scheduler, which declines. This sweeps the window instead. Each
            // round the holder keeps the section for a different number of
            // microseconds, from none up to past the point where the waiter is
            // long asleep, so the release lands at every phase of the waiter's
            // descent into the wait -- including inside the window itself.
            //
            // The failure is a hang, which is why the suite runs this with a
            // timeout. What it prints is how many rounds really blocked: a
            // sweep in which nothing ever waited would prove nothing, exactly
            // as --excl's refused-store count does not.
            {
                constexpr int kSweep = 3000;
                constexpr int kPhases = 24;   // microseconds of hold
                std::atomic<bool> in{false};
                std::atomic<int> done{0};
                const uint64_t held_before = bridge.mutexContentions();
                const uint64_t slept_before = bridge.mutexWaits();
                const auto sweep0 = std::chrono::steady_clock::now();
                auto sweeper = [&](int id) {
                    armFaultStack();
                    bridge.adoptGuestContext();
                    Interpreter p(img, memory, loader);
                    ++done;
                    while (done.load() < kThreads) std::this_thread::yield();
                    for (int n = 0; n < kSweep; ++n) {
                        if (id == 0) {
                            call(p, lock_idx, mtx);
                            in.store(true);
                            const auto until =
                                std::chrono::steady_clock::now() +
                                std::chrono::microseconds(n % kPhases);
                            while (std::chrono::steady_clock::now() < until) {
                            }
                            call(p, unlock_idx, mtx);
                            while (in.load()) std::this_thread::yield();
                        } else {
                            while (!in.load()) std::this_thread::yield();
                            // Straight into the lock. Whether this blocks
                            // depends on the phase, and that is the point.
                            call(p, lock_idx, mtx);
                            call(p, unlock_idx, mtx);
                            in.store(false);
                        }
                    }
                    bridge.releaseGuestContext();
                };
                std::vector<std::thread> ts;
                for (int i = 1; i < kThreads; ++i) ts.emplace_back(sweeper, i);
                sweeper(0);
                for (std::thread& t : ts) t.join();
                printf("  the hand-off swept over %d phases x %d rounds: %llu "
                       "found it held, %llu really waited, %.0f ms and no "
                       "notify lost\n", kPhases, kSweep,
                       (unsigned long long)(bridge.mutexContentions() - held_before),
                       (unsigned long long)(bridge.mutexWaits() - slept_before),
                       std::chrono::duration<double, std::milli>(
                           std::chrono::steady_clock::now() - sweep0).count());
            }

            // ---- destroy, over a mutex somebody is inside
            //
            // Undefined for the guest and done anyway: a pool that frees a
            // block and mallocs it back runs pthread_mutex_init over an
            // address this table still has an owner for. The entry has to come
            // free -- the slot is kept and emptied, since a lock-free reader
            // may be holding a pointer to it -- and the holder's own
            // critical-section count has to come down with it, or the
            // scheduler treats that context as permanently mid-section.
            if (destroy_idx != UINT32_MAX && try_idx != UINT32_MAX) {
                constexpr uint32_t kDoomed = 0xC1000000u;
                Interpreter p(img, memory, loader);
                bridge.adoptGuestContext();
                call(p, lock_idx, kDoomed);
                call(p, lock_idx, kDoomed);   // twice, so a depth is lost too
                bridge.releaseGuestContext();
                const bool held_first = call(p, try_idx, kDoomed) != 0;
                call(p, destroy_idx, kDoomed);
                const bool free_after = call(p, try_idx, kDoomed) == 0;
                if (free_after) call(p, unlock_idx, kDoomed);
                printf("  a mutex destroyed under its holder: trylock %s "
                       "before, %s after\n", held_first ? "refused" : "took",
                       free_after ? "took" : "refused");
            }
            // ---- more mutexes than the fast table has slots
            //
            // Ownership lives in a fixed open-addressed table with an overflow
            // map behind it (see ObjCBridge::GuestMutex). The two have to
            // agree about which record an address has: a lock-free probe that
            // missed an entry the locked one had placed would give that
            // address two records, and a section either of them was inside
            // would be open. That is a silent wrong answer rather than a
            // crash, so it is asked by content, over more addresses than the
            // table can hold, in one sweep per phase so that a wrong record
            // shows up as a section that was never really taken.
            //
            // The addresses are not memory. The table is keyed by guest
            // address and never reads what is there.
            if (try_idx != UINT32_MAX) {
                constexpr uint32_t kManyBase = 0xC0000000u;
                constexpr int kMany = 6000;   // > the table's 4096 slots
                Interpreter p(img, memory, loader);
                int refused = 0, took_free = 0;
                const uint32_t owner = bridge.adoptGuestContext();
                for (int i = 0; i < kMany; ++i)
                    call(p, lock_idx, kManyBase + (uint32_t)i * 64u);
                bridge.releaseGuestContext();
                // Every one of them belongs to somebody else now.
                for (int i = 0; i < kMany; ++i)
                    if (call(p, try_idx, kManyBase + (uint32_t)i * 64u))
                        ++refused;
                if (bridge.adoptGuestContext() != owner)
                    printf("  (the sweep changed context under itself)\n");
                for (int i = 0; i < kMany; ++i)
                    call(p, unlock_idx, kManyBase + (uint32_t)i * 64u);
                bridge.releaseGuestContext();
                // ...and now none of them does.
                for (int i = 0; i < kMany; ++i)
                    if (!call(p, try_idx, kManyBase + (uint32_t)i * 64u))
                        ++took_free;
                for (int i = 0; i < kMany; ++i)
                    call(p, unlock_idx, kManyBase + (uint32_t)i * 64u);
                printf("  %d mutexes, more than the fast table holds: %d of %d "
                       "refused while held, %d of %d taken once free\n",
                       kMany, refused, kMany, took_free, kMany);
            }

            return 0;
        }
        if (do_parallel) {
            hdr("bridge lock");
            // What --excl proved was that two guest contexts may share memory.
            // What this proves is the other half: that they may share the
            // *bridge* -- interpreting on host threads of their own, with the
            // bridge entered one at a time. See ObjCBridge::enterBridge.
            //
            // The arrangement is the one parallel interpretation will use, and
            // it is here rather than in the app because on the app's path the
            // section is never contended: a callback holds the turn from the
            // moment it enters guest code, so every trap under it is an inner
            // frame. Only a context that interpreted its way to a trap without
            // one can collide, and until guest threads get host threads this
            // is the only thing in the tree that is one.
            constexpr int kThreads = 4;

            // Every thread's scratch, mapped here rather than inside the
            // thread. mapRange appends to GuestMemory's region list and rebuilds
            // its span table, and four threads doing that at once is a race
            // whatever else is going on -- it was one before any of this, and
            // it is worse now that strlen bounds its argument against that
            // table without holding anything.
            //
            // And at 0xB0000000, past the mmap arena, rather than the
            // 0x50100000 it used to be -- which is *inside* the guest malloc
            // heap, a megabyte and a half above its base. Every block the two
            // halves below hand out lands in that same range, so the scratch
            // was being written over live blocks and a guest pointer aimed at
            // the scratch was a pointer at somebody's allocation. Nothing has
            // gone wrong that anyone noticed, which is the usual way this
            // particular thing is found.
            constexpr uint32_t kScratchBase = 0xB0000000u;
            constexpr uint32_t kScratchSize = 0x10000u;
            auto scratch_for = [](int id) {
                return kScratchBase + (uint32_t)id * kScratchSize;
            };
            {
                std::string err;
                for (int id = 0; id < kThreads; ++id) {
                    if (!memory.mapRange(scratch_for(id), kScratchSize,
                                      kProtRead | kProtWrite, &err) ||
                        !memory.commit(&err)) {
                        printf("  could not map scratch: %s\n", err.c_str());
                        return 1;
                    }
                }
            }

            // ---- what the lock is actually protecting: the guest allocator
            //
            // malloc and free no longer enter the bridge's critical section at
            // all -- they are on the allowlist in ObjCBridge::classifyImports,
            // because GuestHeap has a lock of its own now. So this half stopped
            // testing the bridge lock and started testing the heap lock, which
            // is the *same* falsifiable check pointed at the thing that now
            // does the work: a bump pointer, a std::map of live sizes and a
            // sorted free list, four threads deep.
            //
            // Overlap, not equality: the bump can be lost as easily as
            // duplicated, so the check is that every block still holds the byte
            // its owner wrote over the whole of it. An address comparison alone
            // would miss a block handed out inside another one.
            //
            // Checked by taking the lock back out -- `auto held = take();`
            // removed from GuestHeap::alloc and ::free: this does not report a
            // wrong number, it takes the process down before it reports
            // anything at all, in well under a second. Exactly what removing
            // BridgeSection from dispatch used to do, which is the standard
            // this had to keep meeting once malloc left the section.
            //
            // Frees as well as allocations, and interleaved with them: the
            // allocation path alone only exercises the bump, and the free list
            // -- an insert into a sorted vector, with a merge either side -- is
            // where two threads at once are actually fatal.
            uint32_t malloc_idx = UINT32_MAX, free_idx = UINT32_MAX;
            for (size_t i = 0; i < loader.imports().size(); ++i) {
                if (loader.imports()[i].symbol == "_malloc") malloc_idx = (uint32_t)i;
                if (loader.imports()[i].symbol == "_free") free_idx = (uint32_t)i;
            }
            if (malloc_idx == UINT32_MAX || free_idx == UINT32_MAX) {
                printf("  this app does not import malloc and free\n");
                return 0;
            }
            constexpr int kBlocks = 20000;
            constexpr uint32_t kBlockSize = 96;
            std::vector<std::vector<uint32_t>> got(kThreads);
            const uint64_t heap_collisions_before = bridge.libc().heap().collisions();
            std::atomic<int> ready{0};
            auto allocator = [&](int id) {
                armFaultStack();
                Interpreter probe(img, memory, loader);
                got[id].reserve(kBlocks);
                std::vector<uint32_t> mine;
                ++ready;
                while (ready.load() < kThreads) std::this_thread::yield();
                for (int n = 0; n < kBlocks; ++n) {
                    probe.cpu().r[0] = kBlockSize;
                    probe.cpu().lr() = 0;
                    if (!bridge.dispatch(probe, malloc_idx).handled) break;
                    uint32_t p = probe.cpu().r[0];
                    if (!p) break;
                    got[id].push_back(p);
                    mine.push_back(p);
                    // Written immediately, not at the end: what is being
                    // caught is two blocks that overlap *now*, and a pass that
                    // wrote everything after all the allocation was over would
                    // let the second writer simply win.
                    memset(memory.host(p), 'A' + id, kBlockSize);
                    // Every fourth block goes straight back, so the free list
                    // is being merged into while the others are allocating out
                    // of it. Not the newest one: giving back what was just
                    // taken is the one case a bump allocator handles without
                    // ever reaching the list.
                    if (mine.size() >= 8 && (n % 4) == 3) {
                        uint32_t back = mine.front();
                        mine.erase(mine.begin());
                        got[id].erase(std::find(got[id].begin(), got[id].end(), back));
                        probe.cpu().r[0] = back;
                        probe.cpu().lr() = 0;
                        bridge.dispatch(probe, free_idx);
                    }
                }
            };
            {
                std::vector<std::thread> ts;
                for (int i = 1; i < kThreads; ++i) ts.emplace_back(allocator, i);
                allocator(0);
                for (std::thread& t : ts) t.join();
            }
            size_t handed = 0, torn = 0;
            std::map<uint32_t, int> seen;
            size_t duplicate = 0;
            for (int id = 0; id < kThreads; ++id) {
                handed += got[id].size();
                for (uint32_t p : got[id]) {
                    if (!seen.emplace(p, id).second) ++duplicate;
                    const uint8_t* b = (const uint8_t*)memory.host(p);
                    for (uint32_t o = 0; o < kBlockSize; ++o) {
                        if (b[o] != (uint8_t)('A' + id)) { ++torn; break; }
                    }
                }
            }
            // The collision count is this half's version of --excl's refused
            // stores: four threads that never once found the heap held are four
            // threads that never overlapped, and the zeroes above would then be
            // zeroes about one thread at a time.
            printf("  %d threads x %d mallocs: %zu still held, %zu at an "
                   "address already given away, %zu overwritten by another "
                   "thread, %llu found the heap held\n",
                   kThreads, kBlocks, handed, duplicate, torn,
                   (unsigned long long)(bridge.libc().heap().collisions() -
                                        heap_collisions_before));

            // ---- the allowlist itself, every entry of it, four at a time
            //
            // The half above covers malloc and free because they have a lock.
            // This one covers the rest of ObjCBridge::classifyImports -- the
            // symbols answered with no lock at all -- and its one design rule
            // is that it reads the list **from the bridge** rather than
            // repeating it. An entry added to classifyImports is driven here
            // the next time this runs, without anyone remembering to add it.
            // That is the whole value: a test that passes when a symbol is
            // wrongly marked lock-free is worthless, and the way a symbol gets
            // wrongly marked is by being added.
            //
            // What it would catch: a shim that touches a shared container --
            // pthread_setspecific's map, the FILE* table, the handle table --
            // driven by four threads with nothing held is a concurrent insert,
            // which is a crash or a torn read and not a debatable one.
            //
            // Arguments are the same for every symbol and deliberately crude:
            // r0 a guest pointer the thread owns, r1 another, r2 and r3 small
            // integers. A string shim reads them as a destination and a source,
            // a softfloat helper reads the same bits as a double, malloc reads
            // r0 as an enormous size and answers zero. All that is required is
            // that the call is *legal* and its answer is a function of the
            // caller's own state -- which is exactly the claim being tested.
            //
            // The assertion is per thread and against itself: each one takes
            // its own answers while it is alone, and then has to keep giving
            // them once the other three are running. Against a shared baseline
            // it could not be an assertion at all -- half of these answers are
            // a pointer into the caller's own scratch, so four threads
            // legitimately differ. "Concurrency changed nothing" is also the
            // sharper claim.
            //
            // Determinism is discovered rather than declared: the baseline is
            // sampled for a millisecond, and a symbol whose answers ever differ
            // over it (gettimeofday reads the clock) is still called but not
            // compared. Nothing here is a per-symbol table, because a
            // per-symbol table is a place for a new entry to be forgotten.
            std::vector<uint32_t> allow;
            for (size_t i = 0; i < loader.imports().size(); ++i) {
                if (bridge.unlockedImport((uint32_t)i)) allow.push_back((uint32_t)i);
            }
            {
                constexpr int kEachSym = 2000;
                const char* kSrc = "ios32-parallel-check";
                const char* kDst = "abc";
                // One call, on this thread's own scratch, answered as a triple:
                // the two result registers and what the destination holds after.
                struct Answer { uint32_t r0, r1, hash; };
                auto once = [&](Interpreter& probe, uint32_t scratch,
                                uint32_t idx) -> Answer {
                    const uint32_t src = scratch + 0x100, dst = scratch + 0x200;
                    // Rewritten before every call, so that a shim which appends
                    // to its destination (strcat) answers the same thing twice.
                    memset(memory.host(src), 0, 0x100);
                    memset(memory.host(dst), 0, 0x100);
                    memcpy(memory.host(src), kSrc, strlen(kSrc) + 1);
                    memcpy(memory.host(dst), kDst, strlen(kDst) + 1);
                    probe.cpu().r[0] = dst;
                    probe.cpu().r[1] = src;
                    probe.cpu().r[2] = 64;
                    probe.cpu().r[3] = 4;
                    probe.cpu().sp() = scratch + kScratchSize - 4096;
                    probe.cpu().lr() = 0;
                    bridge.dispatch(probe, idx);
                    uint32_t h = 2166136261u;
                    const uint8_t* b = (const uint8_t*)memory.host(dst);
                    for (int k = 0; k < 64; ++k) h = (h ^ b[k]) * 16777619u;
                    return {probe.cpu().r[0], probe.cpu().r[1], h};
                };
                std::atomic<int> go{0};
                std::atomic<uint64_t> checked{0}, wrong{0}, varies{0};
                auto driver = [&](int id) {
                    armFaultStack();
                    Interpreter probe(img, memory, loader);
                    const uint32_t scratch = scratch_for(id);
                    std::vector<Answer> want(allow.size());
                    std::vector<bool> fixed(allow.size());
                    for (size_t k = 0; k < allow.size(); ++k) {
                        // Sampled until a millisecond of them has gone by, not
                        // twice. Twice was flaky and instructively so: two
                        // gettimeofday calls two hundred nanoseconds apart
                        // often land in the same microsecond, and the symbol
                        // then looked deterministic and failed every one of its
                        // two thousand comparisons afterwards. A shim that
                        // reads a clock cannot hold still for a millisecond;
                        // one that computes from its arguments cannot stop.
                        Answer a = once(probe, scratch, allow[k]);
                        bool same = true;
                        auto until = std::chrono::steady_clock::now() +
                                     std::chrono::milliseconds(1);
                        do {
                            Answer b = once(probe, scratch, allow[k]);
                            same = same && a.r0 == b.r0 && a.r1 == b.r1 &&
                                   a.hash == b.hash;
                        } while (std::chrono::steady_clock::now() < until);
                        want[k] = a;
                        fixed[k] = same;
                        if (!same) ++varies;
                    }
                    ++go;
                    while (go.load() < kThreads) std::this_thread::yield();
                    uint64_t mine = 0, bad_here = 0;
                    for (int n = 0; n < kEachSym; ++n) {
                        for (size_t k = 0; k < allow.size(); ++k) {
                            Answer a = once(probe, scratch, allow[k]);
                            if (!fixed[k]) continue;
                            ++mine;
                            if (a.r0 != want[k].r0 || a.r1 != want[k].r1 ||
                                a.hash != want[k].hash) ++bad_here;
                        }
                    }
                    checked += mine;
                    wrong += bad_here;
                };
                {
                    std::vector<std::thread> ts;
                    for (int i = 1; i < kThreads; ++i) ts.emplace_back(driver, i);
                    driver(0);
                    for (std::thread& t : ts) t.join();
                }
                printf("  %d threads x %d x %zu unlocked symbols: %llu answers "
                       "checked, %llu wrong, %llu vary by nature\n",
                       kThreads, kEachSym, allow.size(),
                       (unsigned long long)checked.load(),
                       (unsigned long long)wrong.load(),
                       (unsigned long long)varies.load());
            }

            // ---- and the shape itself: real guest code, interpreted at once
            //
            // The mix's own entries (--mix), which is the point -- these are
            // the functions a real profile of the app is made of, and the ones
            // the mix marks trap-dense trap often enough for the bridge to be
            // in the way. Nothing is compared across threads: a decoder's
            // result can depend on the addresses malloc gave it, so two
            // threads interleaving legitimately end up somewhere different.
            // What is asserted is the *outcome* -- how many of each thread's
            // calls ran to a return -- and that it is the same at one thread
            // as at four. Some of a mix's entries do not finish from a zeroed
            // scratch and never have; --bench-mix reports them as unfinished
            // and carries on. The number that do is what must not move: a torn
            // handle table or a heap block handed out twice stops a run
            // somewhere it did not stop before, and that shows up here as a
            // count that is no longer a multiple of the thread width.
            // Three workloads, and the difference between the first and the
            // last is the finding. The call counts are chosen so that each
            // does several hundred thousand instructions per thread.
            //
            //   the trap-dense entries call into the bridge every few dozen
            //   instructions, so they are the bridge-bound end of the app;
            //   the compute-only one is hundreds of instructions and not one
            //   trap, which is the other end, and the end the whole idea was
            //   started for: a texture load can hold the guest for most of a
            //   second without a single bridge call, and a movie decode for
            //   seconds of it.
            struct Load { const char* what; std::vector<uint32_t> fns; int calls; };
            const Load kLoads[] = {
                {"trap-dense", mixOf(kMixTrapDense), 20000},
                {"whole-mix", mixOf(), 3000},
                {"compute-only", mixOf(kMixComputeOnly), 800},
            };
            std::atomic<int> ok{0}, bad{0};
            std::atomic<uint64_t> instructions{0}, traps{0}, unlocked{0};
            const Load* load = &kLoads[0];
            // One host thread's share of the run, at whatever width the sweep
            // below is up to. `width` is only there for the start barrier: a
            // sweep that lets the first thread finish before the last one
            // begins measures nothing about either.
            auto runner = [&](int id, int width, std::atomic<int>* ready) {
                armFaultStack();
                Interpreter probe(img, memory, loader);
                const uint32_t scratch = scratch_for(id);
                memset(memory.host(scratch), 0, kScratchSize);
                ++*ready;
                while (ready->load() < width) std::this_thread::yield();
                const uint64_t before = probe.steps();
                uint64_t mine = 0, mine_free = 0;
                for (int n = 0; n < load->calls; ++n) {
                    const uint32_t fn = load->fns[n % load->fns.size()];
                    probe.cpu().sp() = scratch + kScratchSize - 4096;
                    StopReason r = probe.call(fn, {scratch}, budget);
                    while (r == StopReason::ImportTrap) {
                        ++mine;
                        // Counted here rather than in the bridge: what the
                        // whole change claims is that the *serialised* density
                        // fell, and a counter on the fast path would charge
                        // that path for saying so. See ObjCBridge::classifyImports.
                        if (bridge.unlockedImport(probe.stopImport())) ++mine_free;
                        if (!bridge.dispatch(probe, probe.stopImport()).handled) break;
                        r = probe.run(budget);
                    }
                    if (r == StopReason::Returned) ++ok;
                    else ++bad;
                }
                instructions += probe.steps() - before;
                traps += mine;
                unlocked += mine_free;
            };
            // ---- and what it is worth, which is the whole reason for any of
            // this: the same work at one, two and four host threads.
            //
            // This is the ceiling, not a promise. It is the mix's real trap
            // rate -- a bridge call every few dozen instructions, said beside
            // each load -- against a single global lock, so it prices exactly the Amdahl term the
            // design predicted and nothing else. A real guest thread also has
            // its own waits, its own mutexes and a scheduler around it, none
            // of which is here.
            //
            // Warmed up first, on the compute-only entry at the full width,
            // and thrown away. Not fussiness: without it the sweep measures the
            // machine waking up. Six interleaved pairs of two binaries put this
            // load's one-thread rate at 28.6 M instructions/s in one and 83.6 in the
            // other -- a workload with no bridge call in it that neither binary
            // changed -- purely because the second process had been busy for a
            // second and a half longer by the time it reached here, and was on
            // a faster core at a higher clock. x1 runs first and is therefore
            // always the coldest, which inflates every speedup that divides by
            // it.
            //
            // Each width is still measured exactly once. Repeating a width was
            // tried and is not available: the guest heap carries over between
            // runs, so the second pass through whole-mix reaches a different
            // number of returns and the fourth faults outright -- and "each
            // thread's outcome is identical at every width" is the assertion
            // this whole probe rests on. The warm-up can be repeated because
            // the compute-only function allocates nothing.
            {
                const Load warm{"warm", mixOf(kMixComputeOnly), 4000};
                load = &warm;
                auto until = std::chrono::steady_clock::now() +
                             std::chrono::milliseconds(300);
                do {
                    std::atomic<int> ready{0};
                    std::vector<std::thread> ts;
                    for (int i = 1; i < kThreads; ++i)
                        ts.emplace_back(runner, i, kThreads, &ready);
                    runner(0, kThreads, &ready);
                    for (std::thread& t : ts) t.join();
                } while (std::chrono::steady_clock::now() < until);
            }
            for (const Load& l : kLoads) {
                load = &l;
                double one_rate = 0.0;
                for (int width : {1, 2, 4}) {
                    const uint64_t before = bridge.bridgeCollisions();
                    ok = 0; bad = 0; instructions = 0; traps = 0; unlocked = 0;
                    std::atomic<int> ready{0};
                    auto t0 = std::chrono::steady_clock::now();
                    {
                        std::vector<std::thread> ts;
                        for (int i = 1; i < width; ++i)
                            ts.emplace_back(runner, i, width, &ready);
                        runner(0, width, &ready);
                        for (std::thread& t : ts) t.join();
                    }
                    const double ns = std::chrono::duration<double, std::nano>(
                        std::chrono::steady_clock::now() - t0).count();
                    const double rate = instructions.load() / ns * 1000.0;  // M instructions/s
                    if (width == 1) one_rate = rate;
                    // The collision count is the assertion the rest lean on: a
                    // run in which no thread ever found the bridge held is a
                    // run in which nothing was serialised, and every other
                    // number in it is a number about one thread at a time.
                    // --excl learned that on its first outing -- 40000 of
                    // 40000, entirely correct, with zero refused stores,
                    // because the second thread had not been scheduled yet.
                    // Width 1 has nothing to collide with and is not asked to;
                    // neither is the compute-only load, which is the point of
                    // it -- it never enters the bridge at all.
                    // The trap density is printed rather than asserted in a
                    // comment, because it is the axis the whole result turns
                    // on and a number written down by hand goes stale the
                    // moment the window into the mix moves.
                    // Two densities, and the second one is the finding. The
                    // first is every trap, which is a property of the guest
                    // code and does not move. The second counts only the traps
                    // that enter the critical section, which is the number
                    // Amdahl's serial fraction is actually about -- and taking
                    // pthread_self, the string family, the softfloat helpers,
                    // gettimeofday and (with a lock of its own) the allocator
                    // off the list is what moves it.
                    char density[80];
                    const uint64_t locked = traps.load() - unlocked.load();
                    if (traps.load() && locked) {
                        snprintf(density, sizeof density,
                                 "1 trap per %.0f instructions, 1 locked per %.0f",
                                 (double)instructions.load() / traps.load(),
                                 (double)instructions.load() / locked);
                    } else if (traps.load()) {
                        snprintf(density, sizeof density,
                                 "1 trap per %.0f instructions, none locked",
                                 (double)instructions.load() / traps.load());
                    } else {
                        snprintf(density, sizeof density, "no traps at all");
                    }
                    printf("  %s (%s), %d threads x %d "
                           "calls: %d returned, %d did not, %llu found the "
                           "bridge held; %llu instructions in %.0f ms, %.1f M instructions/s, "
                           "%.2fx\n",
                           l.what, density,
                           width, l.calls, ok.load(), bad.load(),
                           (unsigned long long)(bridge.bridgeCollisions() - before),
                           (unsigned long long)instructions.load(), ns / 1e6, rate,
                           one_rate > 0 ? rate / one_rate : 1.0);
                }
            }
            // Which symbols made up those two densities, by name. The split is
            // the whole claim here, and "1 locked per N" cannot say which
            // entries of the allowlist earned it. See IOS32_SYMHIST.
            bridge.reportSymbolHistogram();
            return 0;
        }

        if (do_threads) {
            hdr("guest threads");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50030000u;
            std::string perr;
            if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 4096);
            probe.cpu().sp() = scratch + 4096 - 64;

            // By trap, made where the image does not import the call: the
            // calls are the bridge's to answer whoever imports them, and a
            // late trap is one dlsym could have handed the guest.
            auto shim = [&](const char* sym, uint32_t a0, uint32_t a1,
                            uint32_t a2, uint32_t a3) -> uint32_t {
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX) {
                    printf("  no room for a trap for %s\n", sym);
                    return 0;
                }
                probe.cpu().r[0] = a0;
                probe.cpu().r[1] = a1;
                probe.cpu().r[2] = a2;
                probe.cpu().r[3] = a3;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) printf("  %s: \033[33m%s\033[0m\n", sym, br.error.c_str());
                return probe.cpu().r[0];
            };
            // A thread whose body is the exit itself. The interpreter runs the
            // image's own lowered code and nothing written here at run time,
            // so the one start routine this probe can build is an import trap
            // -- and the import under test is exactly the one a real thread
            // reaches after its work anyway.
            const uint32_t exit_trap = loader.trapForSymbol("_pthread_exit");
            constexpr uint32_t kValue = 0xC0FFEE04;
            const uint32_t handle = scratch + 0x10, value = scratch + 0x20;
            // Poisoned, so that a join which writes nothing is told apart from
            // one that writes the answer.
            memory.write<uint32_t>(value, 0xDEADBEEF);
            // 0x%x rather than %#x throughout: what is being reported is
            // whether a number arrived at all, and %#x prints a zero -- the
            // answer of every one of these steps going wrong -- as "0", which
            // is the one form that reads like something else.
            printf("  start 0x%x (the _pthread_exit trap), exiting with 0x%x\n",
                   exit_trap, kValue);
            const uint32_t live_before = bridge.hostedLive();
            shim("_pthread_create", handle, 0, exit_trap, kValue);
            uint32_t id = memory.read<uint32_t>(handle);
            printf("  created thread 0x%x\n", id);
            // On a host thread of its own, so nothing here runs it: the exit
            // is reached, and the thread ended, by that thread alone. Waited
            // for on the clock, as a harness waits for one (threadFinished),
            // and then for its host thread to let go -- which it does only
            // by leaving hostedThreadMain, the one way out that does not run
            // the guest on into code it has already left.
            const auto t0 = std::chrono::steady_clock::now();
            auto within = [&](double s) {
                return std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                           .count() < s;
            };
            while (!bridge.threadFinished(id) && within(5.0))
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            printf("  the thread ended by itself: %s\n",
                   bridge.threadFinished(id) ? "yes" : "no");
            while (bridge.hostedLive() != live_before && within(5.0))
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            printf("  its host thread let go: %s\n",
                   bridge.hostedLive() == live_before ? "yes" : "no");
            // And it stays ended: a thread left running would be back in
            // the exit, or past it, by now.
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
            printf("  still ended later: %s\n", bridge.threadFinished(id) ? "yes" : "no");
            uint32_t rc = shim("_pthread_join", id, value, 0, 0);
            printf("  join returned %u with value 0x%x\n", rc, memory.read<uint32_t>(value));

            // The same call with no guest thread under it, which is where
            // a Mono runtime made it: the running call ends and the
            // session carries on.
            probe.cpu().pc() = 0;
            shim("_pthread_exit", 0x5150, 0, 0, 0);
            printf("  main-context exit lands at %s, thread table still holds %zu\n",
                   probe.cpu().pc() == kReturnSentinel ? "the return sentinel" : "its caller",
                   bridge.liveThreads());
            return 0;
        }

        if (do_slices) {
            hdr("sliced runs");
            const uint32_t scratch = kMixScratch;
            std::string serr;
            if (!memory.mapRange(scratch, kMixScratchSize, kProtRead | kProtWrite,
                              &serr) ||
                !memory.commit(&serr)) {
                fprintf(stderr, "error: %s\n", serr.c_str());
                return 1;
            }
            // Where a run ended, in every term the guest can tell apart.
            struct End {
                int stop;
                uint32_t pc, steps;
                uint32_t r[16];
                uint64_t memory_digest;
                bool operator==(const End& o) const {
                    return stop == o.stop && pc == o.pc && steps == o.steps &&
                           memory_digest == o.memory_digest &&
                           memcmp(r, o.r, sizeof r) == 0;
                }
            };
            // `cut` is the step budget each run() gets: 0 means one run with
            // no limit worth reaching. Imports are not serviced -- a bridge
            // call has side effects, and two runs of the same function have to
            // start from the same world -- so a function that traps stops at
            // its trap, which is a comparable end like any other.
            auto once = [&](uint32_t addr, uint64_t cut) -> End {
                memset(memory.host(scratch), 0, kMixScratchSize);
                Interpreter probe(img, memory, loader);
                probe.cpu().sp() = scratch + kMixScratchSize - 256;
                StopReason r = probe.call(addr, {scratch}, cut ? cut : (1u << 30));
                while (cut && r == StopReason::StepLimit) r = probe.run(cut);
                End e{};
                e.stop = static_cast<int>(r);
                e.pc = probe.stopPc();
                e.steps = static_cast<uint32_t>(probe.steps());
                memcpy(e.r, probe.cpu().r, sizeof e.r);
                // The scratch struct the function was handed, because two runs
                // that agree on every register can still disagree about what
                // they wrote through one.
                for (uint32_t o = 0; o < kMixScratchSize; o += 4) {
                    e.memory_digest = e.memory_digest * 1099511628211ull +
                                   memory.read<uint32_t>(scratch + o);
                }
                return e;
            };
            size_t agreed = 0, unstable = 0;
            for (const MixEntry& m : theMix) {
                // Run whole, sliced, then whole again. The third run is what
                // makes the second one mean anything: these are real functions
                // off a real profile and some of them move state outside the
                // scratch, so a difference between the first two is only the
                // slicing's fault if the first and third agree.
                const End whole = once(m.addr, 0);
                const End sliced = once(m.addr, 1);
                const End again = once(m.addr, 0);
                if (!(whole == again)) {
                    ++unstable;
                    printf("  %#010x not repeatable, skipped\n", m.addr);
                    continue;
                }
                ++agreed;
                if (!(whole == sliced)) {
                    printf("  %#010x \033[31mdiffers\033[0m: whole %s at 0x%x "
                           "after %u, sliced %s at 0x%x after %u\n",
                           m.addr, stopReasonName((StopReason)whole.stop),
                           whole.pc, whole.steps,
                           stopReasonName((StopReason)sliced.stop), sliced.pc,
                           sliced.steps);
                    printf("  cut at every instruction changes the answer\n");
                    return 1;
                }
            }
            printf("  %zu repeatable functions, %zu skipped as unstable\n",
                   agreed, unstable);
            printf("  cut at every instruction: identical\n");
            return 0;
        }

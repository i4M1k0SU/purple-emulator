// Part of core/host/m32run.cpp: main's probes --hthreads, --tstacks, --faultstacks, --bridge, --signals and --tokens.
        if (do_hthreads) {
            hdr("guest threads on host threads");
            // What is under test is that a guest thread runs itself, on a host
            // thread of its own, and the probe is arranged around that --
            // **it never pumps.** (Until 2026-12 the cooperative scheduler was
            // the arm that had to lose: its threads were bites taken by
            // whoever called pumpThreads, and with no pump in the process
            // they never ran an instruction. It is gone.)
            //
            // The interpreter runs the image's own lowered code and nothing
            // written here at run time, so the only start routines this can
            // build are import traps -- the same constraint --threads works
            // under, and the two chosen are exactly the two questions worth
            // asking.
            uint32_t self_trap = 0, sleep_trap = 0;
            for (const auto& imp : loader.imports()) {
                if (imp.symbol == "_pthread_self") self_trap = imp.trap_addr;
                if (imp.symbol == "_usleep") sleep_trap = imp.trap_addr;
            }
            constexpr int kThreads = 4;
            // Long enough that four of them cannot be mistaken for one after
            // another on any machine, short enough to be a test.
            constexpr uint32_t kSleepUs = 300000;

            // Waits for a set of threads without pumping and without joining
            // through the guest -- pthread_join pumps, which is precisely the
            // thing this probe may not do. Bounded: a run that hangs the suite
            // is worse than one that fails it.
            auto wait_for = [&](const std::vector<uint32_t>& ids,
                                double seconds) -> std::pair<int, double> {
                const auto t0 = std::chrono::steady_clock::now();
                for (;;) {
                    int done = 0;
                    for (uint32_t id : ids)
                        if (bridge.threadFinished(id)) ++done;
                    const double ms = std::chrono::duration<double, std::milli>(
                                          std::chrono::steady_clock::now() - t0)
                                          .count();
                    if (done == (int)ids.size() || ms >= seconds * 1000.0)
                        return {done, ms};
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
            };

            // ---- who each thread thinks it is
            //
            // Body: the _pthread_self trap. The thread's exit value is r0 when
            // it returned, so it is the answer pthread_self gave *on that
            // thread*, and the K threads have to come back with the K distinct
            // identities pthread_create handed out. A host thread that did not
            // bind its context answers with the main context's identity
            // instead -- every one of them the same, and the guest's own
            // per-thread bookkeeping then writes through one block from four
            // threads. That is the identity aliasing already known from
            // offerGuestTurn, and this is the shape it takes here.
            if (!self_trap) {
                printf("  this app does not import pthread_self\n");
            } else {
                // One at a time, and read before the next is made. A body this
                // short is over in microseconds, so a batch of four would have
                // its first slot recycled into its fourth thread -- two of the
                // four then share one identity and the question stops being
                // askable. Sequential costs nothing here: what is being
                // checked is that a host thread binds *its own* context, and
                // that is a fact about one thread.
                int finished = 0, own = 0;
                for (int i = 0; i < kThreads; ++i) {
                    uint32_t id = bridge.createThread(self_trap, 0);
                    if (!id) continue;
                    auto [d, ms] = wait_for({id}, 0.5);
                    (void)ms;
                    if (!d) continue;
                    ++finished;
                    if (bridge.threadExitValue(id) == id) ++own;
                }
                printf("  %d threads on the pthread_self trap, one at a time: "
                       "%d finished without a pump\n", kThreads, finished);
                printf("  ...and %d of %d answered pthread_self with their own "
                       "identity\n", own, kThreads);
            }

            // ---- a body that parks, and the wall clock that says they
            //      overlapped
            //
            // Body: the _usleep trap. It parks the thread -- the shim asks for
            // a yield and leaves the pc on the trap -- so this runs the whole
            // mechanism end to end: bind, run, park, wake, retry, exit. And it
            // is what makes concurrency readable from the outside without
            // trusting a counter the code under test keeps: four threads each
            // sleeping kSleepUs take about one sleep between them if they are
            // really on four cores, and four sleeps if anything is running
            // them one at a time. Sleeping rather than computing, so a loaded
            // machine does not blur the two.
            if (!sleep_trap) {
                printf("  this app does not import usleep\n");
            } else {
                const uint64_t parks_before = bridge.hostedParks();
                std::vector<uint32_t> ids;
                for (int i = 0; i < kThreads; ++i) {
                    uint32_t id = bridge.createThread(sleep_trap, kSleepUs);
                    if (id) ids.push_back(id);
                }
                // These are alive together, so their identities are the ones
                // that have to differ: a slot is only handed out again once
                // its thread is finished, and four live threads sharing an
                // identity would be four contexts the guest's own per-thread
                // bookkeeping writes through one block.
                std::set<uint32_t> distinct(ids.begin(), ids.end());
                auto [done, ms] = wait_for(ids, 1.5);
                printf("  %d threads sleeping %u us each: %d finished without "
                       "a pump, in %.0f ms (one sleep is %.0f ms)\n",
                       (int)ids.size(), kSleepUs, done, ms, kSleepUs / 1000.0);
                printf("  ...%d of %d had identities of their own\n",
                       (int)distinct.size(), (int)ids.size());
                printf("  %llu parks answered, peak %u with host threads of "
                       "their own at once\n",
                       (unsigned long long)(bridge.hostedParks() - parks_before),
                       bridge.hostedPeak());
            }
            // ---- the key destructors a thread owes on its way out
            //
            // A key made with free() as its destructor, and a block put under
            // it in the thread's own TSD slot while the thread sleeps: when
            // the thread ends, free has to have been run on the block and the
            // slot left null. Mono takes each thread it started out of its
            // list in such a destructor; never run, the next thread a recycled
            // slot started had the same pthread_self, was found listed already,
            // and the worker asserted "result" in mono-threads.c.
            {
                const uint32_t free_trap = loader.trapForSymbol("_free");
                const uint32_t key_at = bridge.libc().heap().alloc(4);
                if (!sleep_trap || !free_trap || !key_at) {
                    printf("  this app imports no usleep or free\n");
                } else {
                    // Through the shim, as the guest's own call would be,
                    // so the destructor is recorded where an exit looks.
                    Interpreter maker(img, memory, loader);
                    maker.cpu().r[0] = key_at;
                    maker.cpu().r[1] = free_trap;
                    std::string kerr;
                    bridge.libc().call("_pthread_key_create", maker, bridge, &kerr);
                    const uint32_t key = memory.read<uint32_t>(key_at);
                    const uint32_t block = bridge.libc().heap().alloc(64);
                    const uint32_t id = bridge.createThread(sleep_trap, kSleepUs);
                    const uint32_t slot = id + ObjCBridge::kThreadTsdOffset + key * 4;
                    if (id && key < ObjCBridge::kThreadTsdSlots) memory.write<uint32_t>(slot, block);
                    auto [done, ms] = wait_for({id}, 1.5);
                    (void)ms;
                    printf("  a key destructor on the way out: finished %s, block freed %s, "
                           "slot left %#x\n",
                           done ? "yes" : "no",
                           bridge.libc().heap().blockSize(block) == 0 ? "yes" : "no",
                           id ? memory.read<uint32_t>(slot) : 0xffffffffu);
                }
            }
            // And sleep(3), in whole seconds, on the same footing: a guest can
            // pace a cache-eviction thread with a sleep of its period,
            // and answered at once it respawned four million threads.
            if (const uint32_t whole = loader.trapForSymbol("_sleep")) {
                uint32_t id = bridge.createThread(whole, 1);
                auto [done, ms] = wait_for({id}, 3.0);
                printf("  a thread sleeping 1 s with sleep(): %s after %.0f ms\n",
                       done ? "finished" : "still asleep", ms);
            }
            // ---- what ends a park on a semaphore
            //
            // Body: the _semaphore_wait trap, on a semaphore nobody has
            // posted. The thread parks, and a park is a wait of one slice
            // -- two milliseconds -- that something may end early. A mutex
            // being let go of used to end every park there was, whatever it
            // was a park on: a managed runtime's pool threads, parked on
            // their semaphores, went round their traps once for each of the
            // main thread's ten thousand unlocks a second. And a post, the
            // one thing such a park waits for, ended it only at the slice's
            // end.
            //
            // So this context locks and unlocks a mutex a hundred thousand
            // times with the thread parked, and the parks made meanwhile are
            // counted: one a slice is what the clock allows. Then the
            // semaphore is posted and the thread, whose body returns as soon
            // as its wait does, is timed to its end -- twenty-one times, on
            // a thread and a semaphore each, the post made at a different
            // point of the slice each time. The median says whether the post
            // woke the park or the slice's end did: a park left to its slice
            // ends a millisecond after the post, on average.
            // IOS32_PARK_WAKE=0 is the arm that has to lose both.
            {
                const uint32_t wait_trap = loader.trapForSymbol("_semaphore_wait");
                const uint32_t lock_idx =
                    loader.importIndexForTrap(loader.trapForSymbol("_pthread_mutex_lock"));
                const uint32_t unlock_idx =
                    loader.importIndexForTrap(loader.trapForSymbol("_pthread_mutex_unlock"));
                const uint32_t post_idx =
                    loader.importIndexForTrap(loader.trapForSymbol("_semaphore_signal"));
                const uint32_t room = bridge.libc().heap().alloc(0x2000);
                if (!wait_trap || lock_idx == UINT32_MAX || unlock_idx == UINT32_MAX ||
                    post_idx == UINT32_MAX || !room) {
                    printf("  no room for the traps the semaphore park needs\n");
                } else {
                    memset(memory.host(room), 0, 0x2000);
                    const uint32_t mtx = room;
                    Interpreter caller(img, memory, loader);
                    // Through dispatch, as the guest's own calls arrive.
                    auto call = [&](uint32_t idx, uint32_t r0) {
                        for (uint32_t& r : caller.cpu().r) r = 0;
                        caller.cpu().r[0] = r0;
                        caller.cpu().sp() = room + 0x1f00;
                        caller.cpu().lr() = 0;
                        bridge.dispatch(caller, idx);
                    };
                    auto since = [](std::chrono::steady_clock::time_point from) {
                        return std::chrono::duration<double, std::milli>(
                                   std::chrono::steady_clock::now() - from).count();
                    };
                    // A thread on the wait, once it has parked for the first
                    // time; 0 if it never did.
                    auto parked_thread = [&](uint32_t port) -> uint32_t {
                        const uint64_t before = bridge.hostedParks();
                        const uint32_t id = bridge.createThread(wait_trap, port);
                        const auto from = std::chrono::steady_clock::now();
                        while (id && bridge.hostedParks() == before && since(from) < 1000.0)
                            usleep(200);
                        return bridge.hostedParks() == before ? 0 : id;
                    };
                    constexpr int kUnlocks = 100000;
                    const uint32_t port = bridge.libc().semaphoreCreate(0);
                    const uint32_t waiter = parked_thread(port);
                    usleep(5000);
                    const uint64_t parks_before = bridge.hostedParks();
                    const auto began = std::chrono::steady_clock::now();
                    for (int i = 0; i < kUnlocks; ++i) {
                        call(lock_idx, mtx);
                        call(unlock_idx, mtx);
                    }
                    const double took = since(began);
                    const uint64_t parks = bridge.hostedParks() - parks_before;
                    const uint64_t slices = static_cast<uint64_t>(took / 2.0) + 1;
                    printf("  a thread parked on a semaphore while a mutex is let go %d "
                           "times: %llu parks in %.0f ms (%llu slices), %s\n",
                           kUnlocks, (unsigned long long)parks, took,
                           (unsigned long long)slices,
                           !waiter ? "and it never parked"
                           : bridge.threadFinished(waiter) ? "and it ended unposted"
                                                           : "still waiting");
                    std::vector<double> woke;
                    int ended = 0;
                    for (int i = 0; i < 21; ++i) {
                        const uint32_t p = i ? bridge.libc().semaphoreCreate(0) : port;
                        const uint32_t id = i ? parked_thread(p) : waiter;
                        if (!id) continue;
                        // Somewhere in a slice, and not the same place twice.
                        usleep(3000 + i * 370);
                        const auto posted = std::chrono::steady_clock::now();
                        call(post_idx, p);
                        while (!bridge.threadFinished(id) && since(posted) < 500.0)
                            std::this_thread::yield();
                        const double ms = since(posted);
                        if (bridge.threadFinished(id)) {
                            ++ended;
                            woke.push_back(ms);
                        }
                    }
                    std::sort(woke.begin(), woke.end());
                    printf("  a post to the semaphore a thread is parked on: %d of 21 "
                           "ended, the median %.0f us after the post (the slowest %.0f)\n",
                           ended, woke.empty() ? 0.0 : woke[woke.size() / 2] * 1000.0,
                           woke.empty() ? 0.0 : woke.back() * 1000.0);
                }
            }
            // ---- a fault on a thread of its own goes to the guest's handler
            //
            // Mono checks for null by loading through the pointer and turns the
            // fault into a NullReferenceException in its SIGSEGV handler, on
            // whichever thread took it. A hosted thread reported the fault and
            // ended instead: a worker died at `ldr r0, [r1]` and its
            // collector then spun stopping a thread still in its list.
            //
            // The body is a load through r0 out of the image's own code -- a
            // getter's `ldr r0, [r0, ...]; bx lr`, entered at the load with r0
            // nil -- and Mono's pair of handlers is installed so that a
            // null-page load faults (see setNullPageFaults). Code is lowered
            // where the guest arrives, so the two halfwords mean what they say
            // whatever they sit inside. The handler is the pthread_self trap:
            // it returns without moving the pc, so the thread ends either way
            // and the delivery count is what tells the two apart.
            {
                const ImageSection* text = img.findSection("__TEXT", "__text");
                uint32_t getter = 0;
                for (uint32_t a = text ? text->addr : 0; text && !getter &&
                                                         a + 4 <= text->addr + text->size;
                     a += 2) {
                    const uint16_t hw = memory.read<uint16_t>(a);
                    // ldr r0, [r0, #imm5*4] or ldr r0, [r0, r1], then bx lr
                    if (((hw & 0xF83F) == 0x6800 || hw == 0x5840) &&
                        memory.read<uint16_t>(a + 2) == 0x4770)
                        getter = a | 1u;
                }
                if (!getter || !self_trap) {
                    printf("  this app has no load through r0 followed by bx lr\n");
                } else {
                    Interpreter maker(img, memory, loader);
                    const uint32_t act = bridge.libc().heap().alloc(16);
                    std::string serr;
                    for (uint32_t sig : {11u, 3u}) {
                        memory.write<uint32_t>(act + 0, self_trap);
                        memory.write<uint32_t>(act + 4, 0);
                        memory.write<uint32_t>(act + 8, 0x40);  // SA_SIGINFO
                        maker.cpu().r[0] = sig;
                        maker.cpu().r[1] = act;
                        maker.cpu().r[2] = 0;
                        bridge.libc().call("_sigaction", maker, bridge, &serr);
                    }
                    const uint64_t before = bridge.signalsDelivered();
                    const uint32_t id = bridge.createThread(getter, 0);
                    auto [done, ms] = wait_for({id}, 1.5);
                    (void)ms;
                    printf("  a null load on a thread of its own (%#x): finished %s, "
                           "handed to the guest's handler %s\n",
                           getter, done ? "yes" : "no",
                           bridge.signalsDelivered() > before ? "yes" : "no");
                }
            }
            return 0;
        }

        if (do_tstacks) {
            hdr("guest thread stacks");
            // Where a guest thread's stack is, asked the two ways a guest's
            // runtime asks: pthread_get_stackaddr_np on the thread itself,
            // and another thread's registers while it is stopped. Both have
            // to answer inside the region under the main context's stacks,
            // and a thread made later has to be *lower* than one made
            // earlier and still alive -- the order a device lays them out
            // in, which a collector that pairs the main thread's sp with a
            // worker's stack base depends on. See kGuestThreadStackTop.
            //
            // The bodies are import traps, as in --hthreads: the exit value
            // of a thread whose body is pthread_get_stackaddr_np is what that
            // shim answered on that thread.
            const uint32_t addr_trap = loader.trapForSymbol("_pthread_get_stackaddr_np");
            const uint32_t size_trap = loader.trapForSymbol("_pthread_get_stacksize_np");
            const uint32_t sleep_trap = loader.trapForSymbol("_usleep");
            printf("  the region is %#x..%#x, %u stacks of %#x; the main context's "
                   "stacks are %#x..%#x\n",
                   ios32::kGuestThreadStackBase, ios32::kGuestThreadStackTop,
                   ios32::kGuestThreadStackSlots, ios32::kGuestThreadStackSize,
                   ios32::kCallStackBase, ios32::kGuestStackTop);
            // One run from the lowest stack to the top of the main one: a
            // range with one bound in each has no hole in it.
            printf("  mapped from its base up to %#x\n",
                   memory.regionEnd(ios32::kGuestThreadStackBase));
            if (!addr_trap || !size_trap || !sleep_trap) {
                printf("  no trap for the stack questions\n");
                return 0;
            }
            auto wait_for = [&](uint32_t id, double seconds) {
                const auto t0 = std::chrono::steady_clock::now();
                while (!bridge.threadFinished(id) &&
                       std::chrono::duration<double>(
                           std::chrono::steady_clock::now() - t0).count() < seconds) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
                return bridge.threadFinished(id);
            };
            // Three that stay alive, so that the slots they stand in cannot
            // be handed to the one that asks: in a process that has made no
            // thread yet they are slots 0, 1 and 2, and the asker is slot 3.
            constexpr uint32_t kSleepUs = 400000;
            constexpr int kSleepers = 3;
            std::vector<uint32_t> sleepers;
            for (int i = 0; i < kSleepers; ++i) {
                const uint32_t id = bridge.createThread(sleep_trap, kSleepUs);
                if (id) sleepers.push_back(id);
            }
            const uint32_t asker = bridge.createThread(addr_trap, 0);
            const bool asked = asker && wait_for(asker, 1.0);
            const uint32_t top = asked ? bridge.threadExitValue(asker) : 0;
            printf("  with %d threads alive, the next thread's "
                   "pthread_get_stackaddr_np: %#x (%s)\n",
                   (int)sleepers.size(), top, asked ? "finished" : "did not finish");
            const uint32_t sizer = bridge.createThread(size_trap, 0);
            const bool sized = sizer && wait_for(sizer, 1.0);
            printf("  ...and a thread's pthread_get_stacksize_np: %#x\n",
                   sized ? bridge.threadExitValue(sizer) : 0);
            // The sleepers' own, read as a collector reads another thread:
            // by its registers, while it is parked in its sleep.
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
            int idx = 0;
            for (uint32_t id : sleepers) {
                const CpuState* regs = bridge.machThreadRegisters(id);
                printf("  sleeper %d is parked with sp %#x\n", idx++,
                       regs ? regs->r[13] : 0);
            }
            for (uint32_t id : sleepers) wait_for(id, 2.0);
            // And once a thread is over: the registers of a thread that holds
            // nothing are the top of its own stack, so a scan from them to
            // the bound it registered is empty.
            idx = 0;
            for (uint32_t id : sleepers) {
                const CpuState* regs = bridge.machThreadRegisters(id);
                printf("  sleeper %d ended with sp %#x\n", idx++,
                       regs ? regs->r[13] : 0);
            }
            return 0;
        }

        if (do_faultstacks) {
            hdr("alternate signal stacks");
            // Half a megabyte per host thread that runs guest code, and for a
            // long time one per thread that ever did. That is invisible while
            // threads are made at launch and kept; it is 15 MB a second when a
            // queue of the guest's own is handed a block per camera frame and
            // each of those blocks gets a host thread (see
            // ObjCBridge::handQueueBlockToThread). A guest reached 4 GB in six
            // minutes that way and died in std::bad_alloc with the guest arena
            // a quarter used.
            //
            // So this makes many threads one after another and asks how many
            // alternate stacks the process ever allocated. The question is not
            // whether memory grew -- the host's footprint moves for a dozen
            // reasons -- but whether the *count* tracks threads-ever or
            // threads-at-once. Those two differ by two orders of magnitude
            // here, so no threshold is needed to tell them apart.
            uint32_t self_trap = 0;
            for (const auto& imp : loader.imports())
                if (imp.symbol == "_pthread_self") self_trap = imp.trap_addr;
            if (!self_trap) {
                printf("  this app does not import pthread_self\n");
                return 0;
            }
            const uint64_t made_before = ios32::faultStacksMade();
            // One at a time, each waited for: that is what a queue does, and
            // it is also what makes the answer unambiguous -- with threads
            // finishing before the next is made, a pool can serve all of them
            // with one stack and a per-thread allocator cannot serve any two
            // with the same one.
            constexpr int kRounds = 64;
            int finished = 0;
            for (int i = 0; i < kRounds; ++i) {
                uint32_t id = bridge.createThread(self_trap, 0);
                if (!id) continue;
                const auto t0 = std::chrono::steady_clock::now();
                while (!bridge.threadFinished(id) &&
                       std::chrono::duration<double>(
                           std::chrono::steady_clock::now() - t0).count() < 0.5) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
                if (bridge.threadFinished(id)) ++finished;
            }
            const uint64_t made_after = ios32::faultStacksMade();
            printf("  %d threads one after another: %d finished\n", kRounds,
                   finished);
            printf("  alternate stacks allocated: %llu before, %llu after "
                   "(%llu new, %llu KB)\n",
                   (unsigned long long)made_before,
                   (unsigned long long)made_after,
                   (unsigned long long)(made_after - made_before),
                   (unsigned long long)((made_after - made_before) *
                                        (uint64_t)SIGSTKSZ * 4 / 1024));
            return 0;
        }

        if (do_bridge) {
            hdr("the bridge section");
            // The boundary itself, and the only question about it that matters:
            // **while the main context is inside a callback, can a guest
            // context on a host thread of its own reach the bridge?**
            //
            // It could not. `callGuest` took the section for the whole length
            // of a callback -- and the turn a callback takes on the way in was
            // the same mutex -- so a guest that polls inside one callback,
            // which is what a loading screen is, held the bridge for as long
            // as the poll lasted. Measured in a guest before this: five hosted
            // threads blocked in enterBridge for thirty-six seconds while the
            // main context made forty million bridge calls without returning.
            //
            // Two host threads, doing the two things such a guest does:
            //
            //   A is the callback. It takes the turn exactly as trampolineCall
            //     does and enters guest code through callGuest, over and over,
            //     for a fixed window. This is the real path and not a stand-in:
            //     the turn, the call slot, the nested interpreter, the slices.
            //   B is the guest thread. It adopts a guest context of its own --
            //     the same own_host_thread_ branch a hosted thread takes -- and
            //     interprets guest code on its own host thread, servicing its
            //     own traps through the bridge, counting what it finishes.
            //
            // B is measured alone first and then against A, and what is
            // asserted is what B keeps. The falsification is the same binary
            // with IOS32_BRIDGE_WIDE=1, which puts the old boundary back, and
            // it is judged by content rather than by a threshold on a rate:
            // with the section wide B has to be *starved*, and with it shrunk
            // it has to keep most of what it had alone.
            constexpr uint32_t kScratchBase = 0xB0000000u;
            constexpr uint32_t kScratchSize = 0x10000u;
            auto scratch_for = [](int id) {
                return kScratchBase + (uint32_t)id * kScratchSize;
            };
            // Mapped here and not in the threads: mapRange appends to
            // GuestMemory's region list and rebuilds its span table, and two
            // threads doing that at once is a race whatever else is going on.
            {
                std::string err;
                for (int id = 0; id < 2; ++id) {
                    if (!memory.mapRange(scratch_for(id), kScratchSize,
                                      kProtRead | kProtWrite, &err) ||
                        !memory.commit(&err)) {
                        printf("  could not map scratch: %s\n", err.c_str());
                        return 1;
                    }
                }
            }
            printf("  the bridge is held %s\n",
                   getenv("IOS32_BRIDGE_WIDE") &&
                           strcmp(getenv("IOS32_BRIDGE_WIDE"), "0")
                       ? "for the length of a callback (IOS32_BRIDGE_WIDE)"
                       : "across bridge calls only");

            // callGuest declines until the session has run guest code, which
            // it decides on the first *locked* trap; see session_live_. One
            // trap through the ordinary door is what makes that true, and it
            // is the same door B will be using.
            {
                Interpreter warm(img, memory, loader);
                warm.cpu().sp() = scratch_for(0) + kScratchSize - 4096;
                StopReason r = warm.call(mixOf(kMixTrapDense)[0], {scratch_for(0)}, budget);
                while (r == StopReason::ImportTrap) {
                    if (!bridge.dispatch(warm, warm.stopImport()).handled) break;
                    r = warm.run(budget);
                }
            }

            // A window rather than a call count, because what is being
            // measured is a share of wall clock: how much of it B gets while A
            // is inside the guest. Short, and bounded whatever happens -- both
            // sides stop on the same flag and neither can outlive it.
            constexpr int kWindowMs = 250;
            std::atomic<bool> stop{false};
            std::atomic<int> ready{0};

            // What A runs, and the two of them are the two shapes of the
            // problem rather than two samples of it, as the mix (--mix) marks
            // its functions.
            //
            //   The compute-only function is hundreds of instructions and
            //     **not one bridge call**. It is the case this whole programme
            //     was started for: a texture load can hold the guest for most
            //     of a second without a single trap, and a movie decode for
            //     seconds of it. With the section wide, a callback like this
            //     holds the bridge for the whole computation while needing
            //     none of it.
            //   The trap-dense ones are the other shape: a callback that traps
            //     constantly, which is what a loading screen's poll loop is
            //     and what actually wedged.
            struct Shape { const char* what; std::vector<uint32_t> fns; };
            const Shape kShapes[] = {
                {"a callback that computes and never traps", mixOf(kMixComputeOnly)},
                {"a callback that polls", mixOf(kMixTrapDense)},
            };
            const Shape* shape = &kShapes[0];

            // B: a guest context on a host thread of its own, interpreting the
            // app's own mix and servicing its own traps. Identical in every way
            // the bridge can see to a hosted guest thread; adoptGuestContext is
            // the call hostedThreadMain makes.
            std::atomic<uint64_t> b_calls{0}, b_traps{0};
            auto guest_thread = [&](int width) {
                armFaultStack();
                bridge.adoptGuestContext();
                Interpreter probe(img, memory, loader);
                const uint32_t scratch = scratch_for(1);
                memset(memory.host(scratch), 0, kScratchSize);
                ++ready;
                while (ready.load() < width) std::this_thread::yield();
                uint64_t calls = 0, traps = 0;
                for (int n = 0; !stop.load(std::memory_order_relaxed); ++n) {
                    // The trap-dense end of the app, always, whatever A is
                    // doing: what B is standing in for is a guest thread that
                    // needs the bridge, and one that never entered it would
                    // measure nothing about the section at all.
                    const std::vector<uint32_t>& dense = kShapes[1].fns;
                    probe.cpu().sp() = scratch + kScratchSize - 4096;
                    StopReason r = probe.call(dense[n % dense.size()], {scratch}, budget);
                    while (r == StopReason::ImportTrap) {
                        ++traps;
                        if (!bridge.dispatch(probe, probe.stopImport()).handled) break;
                        r = probe.run(budget);
                    }
                    ++calls;
                }
                b_calls = calls;
                b_traps = traps;
                bridge.releaseGuestContext();
            };

            // A: the callback. The turn first, exactly where trampolineCall
            // takes it, and then guest code through the door native code comes
            // in by. Nothing here is a stand-in for a callback; it is one.
            std::atomic<uint64_t> a_calls{0}, a_failed{0};
            auto callback = [&](int width) {
                armFaultStack();
                GuestTurn turn(bridge, -1.0);
                ++ready;
                while (ready.load() < width) std::this_thread::yield();
                uint64_t calls = 0, failed = 0;
                while (!stop.load(std::memory_order_relaxed)) {
                    for (const uint32_t fn : shape->fns) {
                        uint64_t result = 0;
                        std::string why;
                        if (!bridge.callGuest(fn, {scratch_for(0)}, {}, &result, &why))
                            ++failed;
                        ++calls;
                    }
                }
                a_calls = calls;
                a_failed = failed;
            };

            // What a third thread sees of the two while they run, which is
            // the question every "may I run guest code now" guard in the
            // bridge is really asking. The main thread here stands for the run
            // loop's idle pump: it is not A and it is not B, and what it needs
            // to know is whether *it* is inside a guest call -- not whether
            // anybody is.
            //
            // The two answers come apart exactly when an app puts its main
            // loop on a thread of its own. That thread's body is then a
            // callGuest that does not return while the app is open, so from
            // its start the session's depth is never zero again. Both
            // audio pumps were gated on that count, so both stopped running
            // the moment that thread started, the finished AudioQueue buffers
            // were never handed back, and every track played what it had
            // primed and went silent. A is that thread here.
            std::atomic<int> session_depth_seen{0}, own_depth_seen{0};
            auto window = [&](bool with_callback) {
                stop = false;
                ready = 0;
                const int width = with_callback ? 2 : 1;
                std::thread b([&] { guest_thread(width); });
                std::thread a;
                if (with_callback) a = std::thread([&] { callback(width); });
                // Sampled rather than slept through, so the two counts are
                // read while a call really is in flight somewhere else.
                const auto until = std::chrono::steady_clock::now() +
                                   std::chrono::milliseconds(kWindowMs);
                while (std::chrono::steady_clock::now() < until) {
                    const int session = bridge.callDepth();
                    const int own = bridge.callDepthHere();
                    if (session > session_depth_seen) session_depth_seen = session;
                    if (own > own_depth_seen) own_depth_seen = own;
                    std::this_thread::sleep_for(std::chrono::microseconds(200));
                }
                stop = true;
                b.join();
                if (a.joinable()) a.join();
            };

            // Alone, so that what B keeps below is measured against B and not
            // against a number from somewhere else. Its own rate is the only
            // honest denominator: what it does is guest code, and how fast
            // that runs is this machine's business rather than the bridge's.
            window(false);
            const uint64_t solo = b_calls.load();
            printf("  the guest thread alone: %llu calls, %llu traps in %d ms\n",
                   (unsigned long long)solo,
                   (unsigned long long)b_traps.load(), kWindowMs);
            if (!solo) {
                printf("  the guest thread ran nothing; nothing else here means"
                       " anything\n");
                return 1;
            }

            for (const Shape& sh : kShapes) {
                shape = &sh;
                const uint64_t before = bridge.bridgeCollisions();
                window(true);
                const uint64_t collisions = bridge.bridgeCollisions() - before;
                printf("  %s: the guest thread kept %llu of %llu calls,"
                       " %.1f%% of alone\n", sh.what,
                       (unsigned long long)b_calls.load(),
                       (unsigned long long)solo, 100.0 * b_calls.load() / solo);
                printf("    (the callback made %llu calls into the guest,"
                       " %llu did not return; %llu entries found the bridge"
                       " held)\n",
                       (unsigned long long)a_calls.load(),
                       (unsigned long long)a_failed.load(),
                       (unsigned long long)collisions);
            }
            printf("  while a callback was in flight the session was %d calls"
                   " deep and this thread %d\n",
                   session_depth_seen.load(), own_depth_seen.load());
            return 0;
        }

        if (do_signals) {
            hdr("a fault the guest asked to be told about");
            // sigaction and signal used to answer success and remember
            // nothing, which is the same to the guest as "installed" and not
            // the same at all: a fault it meant to catch ended the app.
            //
            // Two things do this and both matter. A crash reporter catches
            // every fatal signal so it can write a report and chain to
            // whoever was there before it, and a runtime turns a null
            // dereference into an exception by catching SIGSEGV. A guest can have
            // both, from two different places, and died in RepaintDisplayLink
            // having drawn nothing -- of a fault it never should have had, for
            // which see the second half of this probe.
            //
            // Driven through the guest's own import, so the shim is what is
            // under test and not a copy of it.
            uint32_t sa = UINT32_MAX;
            for (size_t i = 0; i < loader.imports().size(); ++i) {
                if (loader.imports()[i].symbol == "_sigaction") sa = (uint32_t)i;
            }
            if (sa == UINT32_MAX) {
                printf("  this app does not import sigaction\n");
                return 0;
            }
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xB6000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            probe.cpu().sp() = scratch + 0x10000 - 4096;
            // struct sigaction: the handler, the mask, the flags. 0x40 is
            // SA_SIGINFO, which decides whether the handler is given the
            // siginfo and the context at all.
            const uint32_t act = scratch + 0x100, old = scratch + 0x200;
            auto install = [&](uint32_t fn, uint32_t flags, uint32_t out) {
                memory.write<uint32_t>(act + 0, fn);
                memory.write<uint32_t>(act + 4, 0);
                memory.write<uint32_t>(act + 8, flags);
                probe.cpu().r[0] = 11;   // SIGSEGV
                probe.cpu().r[1] = act;
                probe.cpu().r[2] = out;
                probe.cpu().lr() = 0;
                bridge.dispatch(probe, sa);
            };
            memset(memory.host(old), 0xEE, 16);
            install(0xAAAA1, 0x40, old);
            printf("  the first install found %#x there\n",
                   memory.read<uint32_t>(old));
            // A crash reporter installs itself over whatever is already
            // handling the signal and chains: it keeps what it found here and
            // calls it when the fault is not its own. This used to be sixteen
            // bytes of zeros, so there was nothing to chain to.
            install(0xBBBB1, 0x40, old);
            printf("  the second install found %#x with flags %#x\n",
                   memory.read<uint32_t>(old), memory.read<uint32_t>(old + 8));

            // And the delivery. The interpreter has not faulted, so the
            // address is nought -- what is under test is the shape handed
            // over, not where it came from.
            probe.cpu().r[0] = 0x1111;
            probe.cpu().r[1] = 0x2222;
            probe.cpu().r[2] = 0x3333;
            probe.cpu().r[4] = 0x4444;
            probe.cpu().sp() = scratch + 0x8000;
            probe.cpu().lr() = 0x5555;
            const bool went = bridge.deliverGuestSignal(probe, 11);
            const uint32_t info = probe.cpu().r[1], uc = probe.cpu().r[2];
            printf("  delivered %s to %#x with r0=%u lr=%#x\n",
                   went ? "yes" : "no", probe.cpu().pc(), probe.cpu().r[0],
                   probe.cpu().lr());
            printf("  ...returning to the sigreturn trap: %s\n",
                   probe.cpu().lr() == loader.trapForSymbol("__ios32_sigreturn") ? "yes" : "no");
            printf("  siginfo: signo %u code %u addr %#x\n",
                   memory.read<uint32_t>(info), memory.read<uint32_t>(info + 8),
                   memory.read<uint32_t>(info + 24));
            const uint32_t mc = memory.read<uint32_t>(uc + 28);
            printf("  ucontext: mcsize %u, mcontext %s, exception %u, fsr %#x\n",
                   memory.read<uint32_t>(uc + 24), mc ? "set" : "null",
                   mc ? memory.read<uint32_t>(mc) : 0, mc ? memory.read<uint32_t>(mc + 4) : 0);
            printf("  the register file it carries: r0=%#x r4=%#x sp=%#x "
                   "lr=%#x\n",
                   memory.read<uint32_t>(mc + 12), memory.read<uint32_t>(mc + 12 + 16),
                   memory.read<uint32_t>(mc + 12 + 52),
                   memory.read<uint32_t>(mc + 12 + 56));
            // And not twice. The handler is what was meant to deal with the
            // first fault; a second delivery would be a loop with the app's
            // own reporter at the bottom of it.
            printf("  a second delivery without leaving the first: %s\n",
                   bridge.deliverGuestSignal(probe, 11) ? "DELIVERED" : "refused");
            ios32::ObjCBridge::leaveGuestSignalHandler();
            printf("  ...and after the longjmp out: %s\n",
                   bridge.deliverGuestSignal(probe, 11) ? "delivered" : "REFUSED");
            // And the other way out: a handler that returns having written
            // where to resume into its context, which is Mono's. sigreturn
            // puts the registers back from the context and answers its pc; a
            // handler that left the pc where the fault was is refused, since
            // resuming there would be the same fault again.
            {
                const uint32_t mc2 = memory.read<uint32_t>(probe.cpu().r[2] + 28);
                memory.write<uint32_t>(mc2 + 12 + 4 * 4, 0x7777);
                memory.write<uint32_t>(mc2 + 12 + 15 * 4, 0x9998);
                probe.cpu().r[4] = 0;
                const uint32_t to =
                    ios32::ObjCBridge::returnFromGuestSignal(probe.cpu(), memory);
                printf("  sigreturn resumes at %#x with r4=%#x\n", to, probe.cpu().r[4]);
                bridge.deliverGuestSignal(probe, 11);
                printf("  a handler that returns where it faulted: %s\n",
                       ios32::ObjCBridge::returnFromGuestSignal(probe.cpu(), memory) ? "RESUMED"
                                                                                  : "refused");
                ios32::ObjCBridge::leaveGuestSignalHandler();
            }

            // And where the fault that guest died of actually came from: the
            // extent this side gives a collector for the stack it is standing
            // on. It is asked once and remembered, and the sp it was asked
            // from is one slice of the callback area while the sp it is later
            // subtracted from is another. An answer that moves with the slice
            // is therefore an answer that goes *below* a later sp, and the
            // subtraction underflows into a four-billion-byte range which the
            // collector then walks until it leaves mapped memory.
            //
            // So the property under test is not a number but an agreement:
            // every slice must be told the same top, and that top must be at
            // or above the highest sp any slice can have. Driven through the
            // guest's own import, so the shim is what is under test.
            uint32_t ga = UINT32_MAX, gs = UINT32_MAX;
            for (size_t i = 0; i < loader.imports().size(); ++i) {
                const std::string& s = loader.imports()[i].symbol;
                if (s == "_pthread_get_stackaddr_np") ga = (uint32_t)i;
                if (s == "_pthread_get_stacksize_np") gs = (uint32_t)i;
            }
            if (ga == UINT32_MAX) {
                printf("  this app does not import pthread_get_stackaddr_np\n");
                return 0;
            }
            hdr("the stack a collector is told it is on");
            auto askFrom = [&](uint32_t sp, uint32_t idx) -> uint32_t {
                probe.cpu().sp() = sp;
                probe.cpu().r[0] = 0;
                probe.cpu().lr() = 0;
                bridge.dispatch(probe, idx);
                return probe.cpu().r[0];
            };
            // The outermost slice and the deepest, which is the whole span a
            // callback's sp can be in. A guest can ask from the outermost and
            // collect from three deeper. As they are once UIApplicationMain
            // has been called, with the outermost directly under main()'s
            // frames.
            ios32::setMainFrameFloor(kStackTop - 0x200);
            const uint32_t first = ios32::callSlotTopLive(0) - 0x100;
            const uint32_t last =
                ios32::callSlotTop(ios32::kCallStackDepth - 1) - 0x100;
            const uint32_t top_first = askFrom(first, ga);
            const uint32_t top_last = askFrom(last, ga);
            printf("  from the outermost slice the top is %#x, from the"
                   " deepest %#x\n", top_first, top_last);
            printf("  the two agree: %s\n", top_first == top_last ? "yes" : "NO");
            printf("  and the top is above every slice's sp: %s\n",
                   top_first >= first ? "yes" : "NO");
            // What the answer costs, which is the other half of being right:
            // the bound is what a conservative collector scans up to, so the
            // span from the outermost sp is what it reads every collection.
            printf("  the outermost frame scans %u bytes up to it\n",
                   top_first - first);
            // And from the main stack, which is the same thread before
            // UIApplicationMain. A guest's collector can ask from there --
            // GC_init runs during main() -- and keeps the answer for every
            // collection it later makes from a slice. Told the main stack's
            // own top, which was below every slice, it pushed (sp, top) low
            // above high from then on and never again scanned the main
            // thread's frames above its own. The answer has to be the slices'
            // answer, and the memory between has to be mapped, which is what
            // the main stack sitting directly under the slices makes true.
            const uint32_t on_main = kStackTop - 0x100;
            printf("  the outermost slice starts under main()'s frames: %s\n",
                   first < on_main && on_main - first < 0x1000 ? "yes" : "NO");
            const uint32_t top_main = askFrom(on_main, ga);
            printf("  from the main stack the top is %#x\n", top_main);
            printf("  the main stack and the slices are told one top: %s\n",
                   top_main == top_first ? "yes" : "NO");
            bool run_mapped = true;
            for (uint32_t a = on_main & ~0xFFFu; a < top_main; a += 0x1000) {
                if (!memory.isMapped(a)) {
                    run_mapped = false;
                    printf("  ...but %#x between them is not mapped\n", a);
                    break;
                }
            }
            printf("  and everything from the main stack up to it is mapped: %s\n",
                   run_mapped ? "yes" : "NO");
            if (gs != UINT32_MAX) {
                printf("  the size answers %#x from the outermost slice and %#x"
                       " from the deepest\n", askFrom(first, gs), askFrom(last, gs));
                printf("  ...and %#x from the main stack\n", askFrom(on_main, gs));
            }
            return 0;
        }

        if (do_tokens) {
            hdr("tokens this side never gave out");
            // A generated bridge takes an opaque token -- a CFStringRef, a
            // SecKeyRef, an AudioFileID -- and resolves it to a host address.
            // objectFor used to answer *any* mapped guest address with the
            // window base plus it, which is right for an `@` argument and
            // wrong for a token: the guest can only have one of these because
            // this side handed it over.
            //
            // A guest can end the process on that. One that imports Security's
            // functions where only some are answered -- SecKeyGetBlockSize, and
            // not SecItemCopyMatching, which is where a key comes from -- asks
            // for a key, gets a trap, and hands what it got to
            // the one call that would take it -- `fatal signal 11 in
            // SecKeyGetBlockSize`, above this bridge's boundary, launcher and
            // all.
            //
            // Answering the consumer of a family whose producer traps is worse
            // than answering neither. The call is refused instead, which
            // leaves the guest with the zero an unbridged symbol would have
            // left it.
            uint32_t idx = UINT32_MAX;
            for (size_t i = 0; i < loader.imports().size(); ++i) {
                if (loader.imports()[i].symbol == "_SecKeyGetBlockSize")
                    idx = (uint32_t)i;
            }
            if (idx == UINT32_MAX) {
                printf("  this app does not import SecKeyGetBlockSize\n");
                return 0;
            }
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xB4000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            auto ask = [&](uint32_t word) -> uint32_t {
                probe.cpu().r[0] = word;
                probe.cpu().sp() = scratch + 0x10000 - 4096;
                probe.cpu().lr() = 0;
                bridge.dispatch(probe, idx);
                return probe.cpu().r[0];
            };
            // Three words the guest could have. Nil is a legal argument and
            // has always been; a mapped guest address and an import trap are
            // the two shapes a missing producer leaves behind, and both used
            // to become host addresses.
            // Nil is probed too, and it is the case a guest actually hits:
            // SecKeyGetBlockSize(NULL) faults inside Security, and what the
            // guest has where a key belongs is nil because
            // SecItemCopyMatching -- which is where a key comes from -- is not
            // bridged. Which token arguments tolerate a null is not something
            // this side decides: the SDK says, and this one is inside
            // CF_ASSUME_NONNULL_BEGIN. See the 'N' tag in generated_marshal.h.
            printf("  SecKeyGetBlockSize(nil) = %u\n", ask(0));
            printf("  ...of a mapped guest address = %u\n", ask(scratch + 0x40));
            printf("  ...of an import trap = %u\n",
                   ask(loader.trapForSymbol("_SecItemCopyMatching")));
            // And the shape that is a token and is the wrong one, which is
            // what a guest actually hands over: it builds a keychain query
            // dictionary, asks SecItemCopyMatching for a key, gets a trap
            // because that one is not bridged, and passes the dictionary it
            // still had. `-> a __NSDictionaryM`, and Security dereferences it
            // as a key. CoreFoundation says what each kind of token is --
            // SecKeyGetTypeID and a hundred and thirty more -- so this is not
            // a judgement about what the guest meant.
            //
            // Messaged through a cast: this file is C++ and not Objective-C++,
            // where `[x y]` is a lambda capture list.
            using IdFn = void* (*)(void*, SEL);
            void* dict = ((IdFn)(void*)objc_msgSend)(
                (void*)objc_getClass("NSMutableDictionary"),
                sel_registerName("dictionary"));
            const uint32_t wrong = bridge.handleFor(dict);
            printf("  ...of a handle for the wrong kind of object (%#x) = %u\n",
                   wrong, ask(wrong));
            printf("  the process is still here\n");
            return 0;
        }

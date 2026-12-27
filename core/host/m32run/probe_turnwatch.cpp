// Part of core/host/m32run.cpp: the --turnwatch probe: who the stall watch may take the turn from.
        if (do_turnwatch) {
            hdr("turn watch");
            // The stall watch is a thread of the launcher's and is not built
            // here, so what is driven is the two things it decides with: what
            // it calls a guest from the counts it reads, and the call it makes
            // to take the turn back.
            //
            // What the watch calls a guest is judged by the traps of the main
            // context -- a context that is not a thread the guest started --
            // since the line is about a main thread that has not come back.
            //
            // The holder below is a main thread going round a guest loop that
            // sends a message every few instructions. Each run of the
            // interpreter stops at the trap and goes back in, so no slice ever
            // ends and no call returns, and the step counts the watch read
            // stood still for as long as the loop ran: it said "blocked", and
            // at twenty seconds took the turn out of the hand of the thread
            // that was running the guest. Here the thread takes the trap
            // straight through dispatch, which is that loop with the
            // instructions between the traps left out.
            uint32_t self_idx = UINT32_MAX;
            for (size_t i = 0; i < loader.imports().size(); ++i) {
                if (loader.imports()[i].symbol == "_pthread_self") self_idx = (uint32_t)i;
            }
            if (self_idx == UINT32_MAX) {
                printf("  this app does not import pthread_self\n");
                return 0;
            }
            // The import the loop below traps on has to stop every time, as a
            // message to a framework does: getpid, which the bridge answers
            // through dispatch. (pthread_self did, until the loop came to
            // answer it without a stop; see ObjCBridge::answerInLoop. The
            // calls of it further down go through dispatch, as they always
            // did.) Asked of the loader by name, as dlsym's answer is.
            const uint32_t stopping = loader.trapForSymbol("_getpid");
            if (!stopping) {
                printf("  no trap to be had for getpid\n");
                return 0;
            }
            // And the count itself, which is the watch's "has run N steps":
            // a call that traps every few hundred instructions is counted
            // while it runs. The interpreter's slice is measured from its
            // last stop, so such a call never ends one, and the count the
            // watch reads heard of none of its steps until it returned --
            // thirty-six seconds of loading read as a few thousand steps.
            // The call below is two thousand turns of four hundred
            // instructions and a trap, in ARM:
            //
            //   push {r4-r6, lr}; mov r4, #2000; ldr r6, =trap
            //   loop:  mov r5, #200
            //   inner: subs r5, #1; bne inner
            //          blx r6; subs r4, #1; bne loop
            //   pop {r4-r6, pc}
            {
                static const uint32_t kLoop[] = {
                    0xe92d4070, 0xe3a04e7d, 0xe59f6020, 0xe3a050c8,
                    0xe2555001, 0x1afffffd, 0xe12fff36, 0xe2544001,
                    0x1afffff9, 0xe8bd8070, 0xe320f000, 0xe320f000,
                };
                const uint32_t scratch = 0xC0F40000u, span = 0x8000u;
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
                memcpy(memory.host(scratch), kLoop, sizeof kLoop);
                memory.write<uint32_t>(scratch + sizeof kLoop, stopping);
                // The one way code outside an image is run at all; see
                // noteCodeCopiedOutOfAnImage.
                noteCodeCopiedOutOfAnImage(scratch, sizeof kLoop + 4);
                // A callback is refused until the session has a guest
                // running, which is its first trap that takes the bridge:
                // time(NULL), for want of any other.
                Interpreter first(img, memory, loader);
                {
                    const uint32_t trap = loader.trapForSymbol("_time");
                    const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                    for (uint32_t& r : first.cpu().r) r = 0;
                    first.cpu().sp() = scratch + 0x7000;
                    if (idx == UINT32_MAX || !bridge.dispatch(first, idx).handled) {
                        printf("  this app has no time() to start the session with\n");
                        return 0;
                    }
                }
                const uint64_t told0 = bridge.stepsToldInFlight();
                const uint64_t steps0 = bridge.guestSteps();
                const uint64_t traps0 = bridge.trapsTaken();
                std::string why;
                const bool ran = bridge.callGuestPointer(scratch, {0}, {}, nullptr, &why);
                const uint64_t told = bridge.stepsToldInFlight() - told0;
                const uint64_t traps = bridge.trapsTaken() - traps0;
                // Told a slice's worth at a time: all but the last part
                // slice of what the call is found to have run on its return.
                const uint64_t all = bridge.guestSteps() - steps0;
                printf("  a call of %llu steps that traps every 404 %s; %s traps taken; "
                       "counted while it ran: %s\n",
                       (unsigned long long)all, ran ? "returned" : why.c_str(),
                       traps >= 2000 ? "2000" : "fewer",
                       told == 0                                  ? "none of it"
                       : told + kGuestSlice >= all && told <= all ? "all but the last slice"
                                                                  : "some other number");
            }
            // The callback budget, and what restarts it. It is steps run
            // with no trap served, and a trap the interpreter answers inside
            // its loop is served: a callback that spins ten million steps
            // and calls memcpy, eight times over, is not stuck under a
            // budget of twenty million, whichever road the memcpy takes. One
            // that calls nothing is, and so is one whose memcpy comes every
            // thirty million. Only under IOS32_CALLBACK_BUDGET, since the
            // budget itself is four thousand million steps, and nothing
            // else of this probe is run then. In ARM, with the rounds, the
            // trap, the turns of the spin and a buffer in r0-r3:
            //
            //   push {r4-r8, lr}; mov r4, r0; mov r6, r1; mov r7, r2; mov r8, r3
            //   loop:  mov r5, r7
            //   inner: subs r5, #1; bne inner
            //          cmp r6, #0; beq skip
            //          mov r0, r8; add r1, r8, #64; mov r2, #16; blx r6
            //   skip:  subs r4, #1; bne loop
            //          mov r0, #42; pop {r4-r8, pc}
            if (getenv("IOS32_CALLBACK_BUDGET")) {
                static const uint32_t kSpin[] = {
                    0xe92d41f0, 0xe1a04000, 0xe1a06001, 0xe1a07002,
                    0xe1a08003, 0xe1a05007, 0xe2555001, 0x1afffffd,
                    0xe3560000, 0x0a000003, 0xe1a00008, 0xe2881040,
                    0xe3a02010, 0xe12fff36, 0xe2544001, 0x1afffff4,
                    0xe3a0002a, 0xe8bd81f0,
                };
                const uint32_t code = 0xC0F50000u, span = 0x2000u, buf = code + 0x1000;
                std::string perr;
                if (!memory.mapRange(code, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(code), 0, span);
                memcpy(memory.host(code), kSpin, sizeof kSpin);
                noteCodeCopiedOutOfAnImage(code, sizeof kSpin);
                const uint32_t copy = loader.trapForSymbol("_memcpy");
                if (!copy) {
                    printf("  this app does not import memcpy\n");
                    return 0;
                }
                struct { const char* what; uint32_t rounds, trap, turns; } const kCalls[] = {
                    {"spins 10M steps and calls memcpy, 8 times", 8, copy, 5000000},
                    {"spins 10M steps 8 times and calls nothing", 8, 0, 5000000},
                    {"spins 30M steps and calls memcpy, 3 times", 3, copy, 15000000},
                };
                for (const auto& c : kCalls) {
                    std::string why;
                    uint64_t out = 0;
                    const bool ran =
                        bridge.callGuestPointer(code, {c.rounds, c.trap, c.turns, buf}, {}, &out,
                                                &why);
                    printf("  a callback that %s: %s\n", c.what,
                           ran ? ("returned " + std::to_string((unsigned)out)).c_str()
                           : why.compare(0, 10, "step limit") == 0 ? "step limit"
                                                                   : why.c_str());
                }
                // The launch runs main() and what comes before it by a loop
                // of its own, to the same rule: see runServingTraps.
                for (const auto& c : kCalls) {
                    Interpreter launch(img, memory, loader);
                    launch.cpu().sp() = code + 0xF00;
                    const StopReason r = runServingTraps(
                        launch, code, {c.rounds, c.trap, c.turns, buf}, 20000000,
                        [&](uint32_t import) { return bridge.dispatch(launch, import).handled; });
                    printf("  a launch that %s: %s\n", c.what,
                           r == StopReason::Returned ? ("returned " + std::to_string(launch.cpu().r[0])).c_str()
                                                     : stopReasonName(r));
                }
                // And the same spin with nothing called, as the body of a
                // thread the guest started and as a callback on a thread
                // somebody lent: each on a host thread of its own with a
                // context of its own, the first marked the way trampolineCall
                // marks a body. Nobody waits for a body's return, so the
                // budget does not end it, as it ends no thread made with
                // pthread_create; the callback is cut as the ones above are.
                for (const bool body : {true, false}) {
                    std::string why;
                    uint64_t out = 0;
                    bool ran = false, slot = false;
                    std::thread th([&] {
                        armFaultStack();
                        GuestTurn turn(bridge, -1.0);
                        if (!bridge.adoptCallbackContext()) return;
                        slot = true;
                        if (body) bridge.markThreadBody();
                        ran = bridge.callGuestPointer(code, {8, 0, 5000000, buf}, {}, &out, &why);
                        bridge.releaseGuestContext();
                    });
                    th.join();
                    printf("  %s that spins 10M steps 8 times and calls nothing: %s\n",
                           body ? "a thread's body" : "a lent thread's callback",
                           !slot ? "no context"
                           : ran ? ("returned " + std::to_string((unsigned)out)).c_str()
                           : why.compare(0, 10, "step limit") == 0 ? "step limit"
                                                                   : why.c_str());
                }
                return 0;
            }
            {
                std::atomic<int> stage{0};
                std::atomic<bool> done{false};
                // With no context of its own, so that it is the main context,
                // as the thread the watch is about is.
                std::thread holder([&] {
                    armFaultStack();
                    {
                        GuestTurn turn(bridge, -1.0);
                        Interpreter mine(img, memory, loader);
                        stage = 1;
                        while (!done.load()) {
                            mine.cpu().lr() = 0;
                            bridge.dispatch(mine, self_idx);
                        }
                    }
                });
                while (stage.load() < 1) usleep(1000);
                const uint64_t steps0 = bridge.guestSteps(), traps0 = bridge.mainTrapsTaken();
                usleep(50000);
                const uint64_t steps = bridge.guestSteps() - steps0;
                const uint64_t traps = bridge.mainTrapsTaken() - traps0;
                printf("  a holder that only takes traps ran %llu steps and took %s traps "
                       "in 50 ms: the watch calls it %s\n",
                       (unsigned long long)steps, traps ? "some" : "no",
                       ObjCBridge::stallVerdict(steps, traps));
                printf("  (%llu traps; by the steps alone it would be %s)\n",
                       (unsigned long long)traps, ObjCBridge::stallVerdict(steps, 0));
                // The worst the watch can bring: a minute held, and the guest
                // said not to be moving.
                const bool taken = bridge.reclaimTurnFromGoneThread(60.0, false);
                bool in = false;
                {
                    GuestTurn t(bridge, 0.0);
                    in = t.held();
                }
                printf("  its turn, held a minute by the watch's count, was taken from "
                       "the living thread: %s; somebody else got in beside it: %s\n",
                       taken ? "yes" : "no", in ? "yes" : "no");
                done = true;
                holder.join();
            }
            // And the other way round: a thread of the guest's own that
            // polls -- a streaming thread asking its source for processed
            // buffers two hundred thousand times a second -- while the main
            // context takes no trap at all, as a main thread standing in a
            // framework's wait takes none. By every thread's traps that read
            // "so it is looping". The poller has a context of its own, as a
            // thread the guest started has.
            {
                std::atomic<int> stage{0};
                std::atomic<bool> done{false};
                std::thread poller([&] {
                    armFaultStack();
                    if (!bridge.adoptGuestContext()) {
                        stage = 2;
                        return;
                    }
                    Interpreter mine(img, memory, loader);
                    stage = 1;
                    while (!done.load()) {
                        mine.cpu().lr() = 0;
                        bridge.dispatch(mine, self_idx);
                    }
                    bridge.releaseGuestContext();
                });
                while (stage.load() < 1) usleep(1000);
                const uint64_t steps0 = bridge.guestSteps(), traps0 = bridge.trapsTaken(),
                               main0 = bridge.mainTrapsTaken();
                usleep(50000);
                const uint64_t steps = bridge.guestSteps() - steps0;
                const uint64_t traps = bridge.trapsTaken() - traps0;
                const uint64_t mine = bridge.mainTrapsTaken() - main0;
                printf("  a thread of the guest's own that only takes traps took %s in 50 ms, "
                       "%s of them the main context's: the watch calls it %s\n",
                       stage.load() == 2 ? "no context" : traps ? "some" : "none",
                       mine ? "some" : "none", ObjCBridge::stallVerdict(steps, mine));
                printf("  (by every thread's traps it would be %s)\n",
                       ObjCBridge::stallVerdict(steps, traps));
                done = true;
                poller.join();
            }
            // And a thread that has gone with the turn in its hand, in a way
            // no destructor sees: it ends by the system call a thread ends
            // with, and skips everything that comes before it. This is the
            // one the taking back is for.
            {
                struct Gone {
                    ObjCBridge* bridge;
                    std::atomic<uint64_t> tid{0};
                } gone{&bridge};
                pthread_attr_t attr;
                pthread_attr_init(&attr);
                pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
                pthread_t th;
                pthread_create(&th, &attr, [](void* p) -> void* {
                    Gone* g = static_cast<Gone*>(p);
                    g->bridge->takeGuestTurn(-1.0);
                    uint64_t tid = 0;
                    pthread_threadid_np(nullptr, &tid);
                    g->tid.store(tid);
                    // What libpthread itself calls last, after the destructors
                    // this thread is not going to run.
                    __bsdthread_terminate(nullptr, 0, 0, 0);
                    return nullptr;
                }, &gone);
                pthread_attr_destroy(&attr);
                while (!gone.tid.load()) usleep(1000);
                bool there = true;
                for (int i = 0; i < 2000 && there; ++i) {
                    usleep(1000);
                    there = ObjCBridge::threadStillExists(gone.tid.load());
                }
                bool before = false, after = false;
                {
                    GuestTurn t(bridge, 0.0);
                    before = t.held();
                }
                // Nothing held for long and the guest said to be moving: the
                // kernel's list is the whole of the question.
                const bool taken = bridge.reclaimTurnFromGoneThread(0.0, true);
                {
                    GuestTurn t(bridge, 0.0);
                    after = t.held();
                }
                printf("  a thread that ended with the turn in its hand and ran no destructor is %s; "
                       "the turn was free before the watch asked: %s; taken back from "
                       "the gone thread: %s; free after: %s\n",
                       there ? "still listed" : "gone", before ? "yes" : "no",
                       taken ? "yes" : "no", after ? "yes" : "no");
                // With nobody holding it there is nothing to take.
                printf("  and with the turn free the watch takes nothing: %s\n",
                       bridge.reclaimTurnFromGoneThread(60.0, false) ? "no, it took one"
                                                                     : "yes");
            }
            return 0;
        }

// Part of core/host/m32run.cpp: main's probe --ownmain.
        if (do_ownmain) {
            hdr("a -main on a thread made for it");
            // A guest class that descends from NSThread and overrides -main,
            // sent -start; and one that descends from NSOperation and
            // overrides -main, handed to a queue. Foundation sends each -main
            // on a thread it made for the object, and no send of the guest's
            // named it as a thread's body, so it used to wait a callback's
            // two seconds for the turn and be declined: the thread ended
            // having run nothing. See ownThreadCall.
            //
            // The interpreter runs the image's own lowered code and nothing
            // written here at run time, so each -main is one import trap, as
            // a thread's body is in --rtsched: pthread_mutex_lock, which the
            // trampoline calls with the receiver where the mutex goes. A
            // guest mutex is its address and nothing else to the bridge, so
            // the object's own handle serves as one -- and afterwards the
            // table says whether the body ran, and as whom, by who holds it.
            //
            // The main context holds the turn for longer than a callback
            // waits, with both mutexes in hand, then lets the turn go and
            // keeps the mutexes for longer than a callback's wait for one
            // (kMainLockSeconds). A body that was declined never asks; a
            // callback's context takes the mutex over at its bound; a thread
            // body's waits for the unlock.
            //
            // The third object is the state a queue reads. Its -isFinished is
            // the guest's -- CFGetRetainCount, which answers a small number
            // that is never zero -- and it is asked from a thread that is
            // neither the main one nor the guest's while the turn is held,
            // which is where a queue asks from. Declined, it reads NO.
            // IOS32_OWN_THREAD_MAIN=0 is the arm that has to lose all of it.
            const uint32_t lock_trap = loader.trapForSymbol("_pthread_mutex_lock");
            const uint32_t count_trap = loader.trapForSymbol("_CFGetRetainCount");
            const uint32_t lock_idx = loader.importIndexForTrap(lock_trap);
            const uint32_t unlock_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_pthread_mutex_unlock"));
            if (!lock_trap || !count_trap || lock_idx == UINT32_MAX ||
                unlock_idx == UINT32_MAX) {
                printf("  no room for the traps this needs\n");
                return 1;
            }
            const uint32_t scratch = 0xC0700000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            Interpreter probe(img, memory, loader);
            // Through dispatch, as the guest's own calls arrive.
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0;
                return probe.cpu().r[0];
            };
            auto send = [&](uint32_t receiver, const char* sel, uint32_t arg = 0) {
                return call("_objc_msgSend", {receiver, bridge.guestSelector(sel), arg});
            };
            auto text = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            // A class of the guest's with one method of its own, which is a
            // trap.
            auto make_class = [&](const char* name, const char* super, const char* sel,
                                  uint32_t imp, const char* types) {
                const uint32_t cls =
                    call("_objc_allocateClassPair",
                         {bridge.handleFor((void*)objc_getClass(super)),
                          text(scratch + 0x100, name), 0});
                call("_class_addMethod",
                     {cls, bridge.guestSelector(sel), imp, text(scratch + 0x180, types)});
                call("_objc_registerClassPair", {cls});
                return cls;
            };
            auto make = [&](uint32_t cls) { return send(send(cls, "alloc"), "init"); };
            auto say = [](const char* what, const std::string& value) {
                printf("  %-26s  %s\n", what, value.c_str());
            };
            auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };
            using Asks = signed char (*)(void*, SEL);
            using Counts = unsigned long (*)(void*, SEL);

            const uint32_t thread =
                make(make_class("Ios32OwnMainThread", "NSThread", "main", lock_trap, "v@:"));
            const uint32_t op = make(
                make_class("Ios32OwnMainOperation", "NSOperation", "main", lock_trap, "v@:"));
            const uint32_t state = make(make_class("Ios32OwnMainState", "NSOperation",
                                                   "isFinished", count_trap, "c@:"));
            const uint32_t queue =
                make(bridge.handleFor((void*)objc_getClass("NSOperationQueue")));
            void* thread_obj = bridge.objectFor(thread);
            void* state_obj = bridge.objectFor(state);
            void* queue_obj = bridge.objectFor(queue);
            if (!thread_obj || !bridge.objectFor(op) || !state_obj || !queue_obj) {
                printf("  the classes could not be made\n");
                return 1;
            }
            {
                const char* v = getenv("IOS32_OWN_THREAD_MAIN");
                say("such a -main is a body", yes(!(v && v[0] == '0')));
            }
            const uint32_t main_id = bridge.guestContextId();
            const uint64_t declined0 = bridge.offMainDeclinedCalls();
            const uint64_t seized0 = bridge.callbackMutexSeized();
            auto with_mutex = [&](uint32_t idx, uint32_t m) {
                probe.cpu().r[0] = m;
                probe.cpu().lr() = 0;
                bridge.dispatch(probe, idx);
            };
            with_mutex(lock_idx, thread);
            with_mutex(lock_idx, op);
            // Asked by the guest itself first, which is what a right answer
            // from anywhere else has to equal.
            const bool own_answer = (send(state, "isFinished") & 0xFF) != 0;
            std::atomic<int> asked{-1};
            std::thread asker;
            {
                GuestTurn turn(bridge, -1.0);
                send(thread, "start");
                send(queue, "addOperation:", op);
                asker = std::thread([&] {
                    asked.store(reinterpret_cast<Asks>(objc_msgSend)(
                                    state_obj, sel_registerName("isFinished"))
                                    ? 1 : 0);
                });
                // Past kCallbackTurnWait, with something to spare.
                std::this_thread::sleep_for(std::chrono::milliseconds(2400));
            }
            // And past a callback's wait for a mutex, from the moment the
            // turn was free to ask for one with.
            std::this_thread::sleep_for(std::chrono::milliseconds(1400));
            with_mutex(unlock_idx, thread);
            with_mutex(unlock_idx, op);
            asker.join();
            // Both ends are Foundation's to say, and neither is a guest
            // method here: the thread's own -isFinished, and the queue's
            // count of what it still holds.
            bool thread_done = false, queue_empty = false;
            for (int i = 0; i < 300 && !(thread_done && queue_empty); ++i) {
                thread_done = reinterpret_cast<Asks>(objc_msgSend)(
                                  thread_obj, sel_registerName("isFinished")) != 0;
                queue_empty = reinterpret_cast<Counts>(objc_msgSend)(
                                  queue_obj, sel_registerName("operationCount")) == 0;
                if (!(thread_done && queue_empty))
                    std::this_thread::sleep_for(std::chrono::milliseconds(10));
            }
            const uint64_t seized = bridge.callbackMutexSeized() - seized0;
            auto ran = [&](uint32_t m) {
                const uint32_t owner = bridge.guestMutexOwnerForProbe(m);
                if (!owner) return std::string("no");
                return std::string(owner != main_id ? "yes, as a context of its own"
                                                    : "yes, as the main context");
            };
            auto waited = [&](uint32_t m) {
                if (!bridge.guestMutexOwnerForProbe(m)) return std::string("never asked for");
                return std::string(seized ? "taken over" : "after the unlock");
            };
            say("thread: ended", yes(thread_done));
            say("thread: -main ran", ran(thread));
            say("thread: its mutex", waited(thread));
            say("operation: left the queue", yes(queue_empty));
            say("operation: -main ran", ran(op));
            say("operation: its mutex", waited(op));
            say("isFinished, by the guest", own_answer ? "YES" : "NO");
            say("isFinished, off its thread",
                asked.load() < 0 ? "not asked" : asked.load() ? "YES" : "NO");
            say("declined",
                std::to_string(bridge.offMainDeclinedCalls() - declined0));
            return 0;
        }

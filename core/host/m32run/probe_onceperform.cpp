// Part of core/host/m32run.cpp: main's probe --onceperform.
        if (do_onceperform) {
            hdr("a perform the guest asked for once");
            // -performSelector:withObject:afterDelay: and
            // -performSelectorOnMainThread:withObject:waitUntilDone: queue one
            // delivery, which the run loop makes on the main thread through
            // the method's trampoline -- a callback like any other to this
            // side, so it waited two seconds for the turn and was dropped,
            // and after it every other was refused at once for as long as the
            // same holder went on. A launch that asks for the rest of itself
            // that way while a worker has the guest never finished. See
            // noteOncePerform.
            //
            // Each method is one import trap, as a thread's body is in
            // --ownmain: pthread_mutex_lock, which the trampoline calls with
            // the receiver where the mutex goes, so the table says afterwards
            // whether the method ran by whether the object is held.
            //
            // Another thread holds the turn for longer than a callback waits,
            // twice. The first time the main run loop has three things due: a
            // perform nothing of the guest's asked for (the host queues it,
            // as a framework's timer is), which waits its two seconds and is
            // declined; then one the guest sent, which used to be refused at
            // once behind it; and the guest's selector again from a thread
            // that is not the main one, where it is a callback still. The
            // second time there is only a perform onto the main thread.
            // IOS32_ONCE_PERFORM_WAITS=0 is the arm that has to lose both.
            const uint32_t lock_trap = loader.trapForSymbol("_pthread_mutex_lock");
            if (!lock_trap) {
                printf("  no room for the trap this needs\n");
                return 1;
            }
            const uint32_t scratch = 0xC0780000u, span = 0x8000u;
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
            const uint32_t sp = scratch + 0x7000;
            // Through dispatch, as the guest's own calls arrive; a fifth
            // argument and on are the words at the stack pointer.
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4, args[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0;
                return probe.cpu().r[0];
            };
            auto text = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            auto say = [](const char* what, const std::string& value) {
                printf("  %-34s  %s\n", what, value.c_str());
            };
            auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };

            const uint32_t cls = call(
                "_objc_allocateClassPair",
                {bridge.handleFor((void*)objc_getClass("NSObject")),
                 text(scratch + 0x100, "Ios32OncePerformProbe"), 0});
            for (const char* sel : {"ios32Performed:", "ios32Plain:", "ios32OnMain:"}) {
                call("_class_addMethod",
                     {cls, bridge.guestSelector(sel), lock_trap, text(scratch + 0x180, "v@:@")});
            }
            call("_objc_registerClassPair", {cls});
            auto make = [&] {
                return call("_objc_msgSend",
                            {call("_objc_msgSend", {cls, bridge.guestSelector("alloc")}),
                             bridge.guestSelector("init")});
            };
            const uint32_t later = make(), plain = make(), off_main = make(), on_main = make();
            void* plain_obj = bridge.objectFor(plain);
            void* off_main_obj = bridge.objectFor(off_main);
            if (!bridge.objectFor(later) || !plain_obj || !off_main_obj ||
                !bridge.objectFor(on_main)) {
                printf("  the class could not be made\n");
                return 1;
            }
            {
                const char* v = getenv("IOS32_ONCE_PERFORM_WAITS");
                say("such a perform waits", yes(!(v && v[0] == '0')));
            }
            auto ran = [&](uint32_t obj) { return yes(bridge.guestMutexOwnerForProbe(obj) != 0); };
            // Another thread with the turn for `ms`, and the main run loop
            // turning under it for a second longer.
            auto held_for = [&](int ms, const std::function<void()>& meanwhile) {
                std::atomic<bool> has_it{false};
                std::thread holder([&] {
                    GuestTurn turn(bridge, -1.0);
                    has_it.store(true);
                    std::this_thread::sleep_for(std::chrono::milliseconds(ms));
                });
                while (!has_it.load()) std::this_thread::sleep_for(std::chrono::milliseconds(1));
                std::thread other;
                if (meanwhile) other = std::thread(meanwhile);
                const CFAbsoluteTime until = CFAbsoluteTimeGetCurrent() + ms / 1000.0 + 1.0;
                while (CFAbsoluteTimeGetCurrent() < until)
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
                holder.join();
                if (other.joinable()) other.join();
            };
            using Later = void (*)(void*, SEL, SEL, void*, double);
            using Sent = void (*)(void*, SEL, void*);

            // The framework's first, due at once; the guest's a moment after
            // it, the delay a double in the two words past the registers.
            const uint64_t main0 = bridge.mainDeclinedCalls();
            const uint64_t off0 = bridge.offMainDeclinedCalls();
            reinterpret_cast<Later>(objc_msgSend)(
                plain_obj, sel_registerName("performSelector:withObject:afterDelay:"),
                sel_registerName("ios32Plain:"), nullptr, 0.0);
            {
                const double delay = 0.3;
                uint32_t words[2];
                memcpy(words, &delay, sizeof delay);
                call("_objc_msgSend",
                     {later, bridge.guestSelector("performSelector:withObject:afterDelay:"),
                      bridge.guestSelector("ios32Performed:"), 0, words[0], words[1]});
            }
            // Past kCallbackTurnWait, with something to spare.
            held_for(2500, [&] {
                reinterpret_cast<Sent>(objc_msgSend)(off_main_obj,
                                                     sel_registerName("ios32Performed:"), nullptr);
            });
            say("a callback nobody asked for ran", ran(plain));
            say("the perform behind it ran", ran(later));
            say("declined on the main thread",
                std::to_string(bridge.mainDeclinedCalls() - main0));
            say("the same selector off the main ran", ran(off_main));
            say("declined off the main thread",
                std::to_string(bridge.offMainDeclinedCalls() - off0));

            // And one onto the main thread, not waited for, alone.
            const uint64_t main1 = bridge.mainDeclinedCalls();
            call("_objc_msgSend",
                 {on_main,
                  bridge.guestSelector("performSelectorOnMainThread:withObject:waitUntilDone:"),
                  bridge.guestSelector("ios32OnMain:"), 0, 0});
            held_for(2500, nullptr);
            say("a perform onto the main thread ran", ran(on_main));
            say("declined on the main thread then",
                std::to_string(bridge.mainDeclinedCalls() - main1));
            return 0;
        }

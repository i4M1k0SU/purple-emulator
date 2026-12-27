// Part of core/host/m32run.cpp: main's probes --streamwait, --streamfamily, --aliasblocks and --lockblocks.
        if (do_streamwait) {
            hdr("a framework call that waits, made from the guest");
            // A generated forward makes its SDK call inside the bridge's
            // section, with whatever turn its thread has. For a call that
            // returns at once that is the cheapest way to make it. For one
            // that waits for another thread it is a deadlock as soon as that
            // thread needs the section: a stream write waits for its stream
            // to open or for room, and the threads that bring either about
            // call framework methods a guest may have replaced, and so have
            // to get into the bridge first. So a call the generator lists as
            // one that waits is made outside, with the turn lent.
            //
            // Nothing of the guest's runs here. The stream is one end of a
            // bound pair with sixteen bytes of room, filled through the
            // bridge so that the next write has to wait for a reader. The
            // writer is a thread with a context of its own that holds the
            // turn, as the body of a thread the guest started does, and
            // makes that write through dispatch, as the guest's import
            // arrives. The other thread is the framework's: it asks for the
            // turn the way a replaced method's trampoline does, and only
            // once it has been let in does it read the other end -- which is
            // what the write is waiting for. A watchdog reads it instead at
            // three seconds, without the bridge, which is how the losing arm
            // gets out at all. IOS32_GEN_SECTION=1 is that arm.
            auto say = [](const char* what, const std::string& value) {
                printf("  %-26s  %s\n", what, value.c_str());
            };
            auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };
            say("the SDK call is made", callsInsideTheSection() ? "inside the section"
                                                                : "outside the section");
            const uint32_t scratch = 0xC0E00000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            // Through dispatch, as the guest's own calls arrive.
            auto call = [&](Interpreter& on, uint32_t sp, const char* sym,
                            const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : on.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) on.cpu().r[i] = args[i];
                on.cpu().sp() = sp;
                on.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(on, idx).handled) return 0xDEADBEEFu;
                return on.cpu().r[0];
            };
            Interpreter probe(img, memory, loader);
            const uint32_t main_sp = scratch + 0x7000, writer_sp = scratch + 0x5000;
            const uint32_t slots = scratch + 0x100, bytes = scratch + 0x200;
            call(probe, main_sp, "_CFStreamCreateBoundPair", {0, slots, slots + 4, 16});
            const uint32_t rd = memory.read<uint32_t>(slots), wr = memory.read<uint32_t>(slots + 4);
            if (!rd || !wr) {
                printf("  no bound pair was made\n");
                return 1;
            }
            call(probe, main_sp, "_CFReadStreamOpen", {rd});
            call(probe, main_sp, "_CFWriteStreamOpen", {wr});
            const uint32_t filled = call(probe, main_sp, "_CFWriteStreamWrite", {wr, bytes, 64});
            CFReadStreamRef host_rd = (CFReadStreamRef)bridge.objectFor(rd);
            CFWriteStreamRef host_wr = (CFWriteStreamRef)bridge.objectFor(wr);
            say("the pair's buffer was full", yes(filled == 16 && host_wr &&
                                                  !CFWriteStreamCanAcceptBytes(host_wr)));

            std::atomic<int> stage{0};
            std::atomic<bool> written{false};
            uint32_t answered = 0;
            std::thread writer([&] {
                armFaultStack();
                bridge.adoptCallbackContext();
                {
                    GuestTurn turn(bridge, -1.0);
                    Interpreter mine(img, memory, loader);
                    stage = 1;
                    answered = call(mine, writer_sp, "_CFWriteStreamWrite", {wr, bytes, 64});
                    written = true;
                }
                bridge.releaseGuestContext();
            });
            while (stage.load() < 1) usleep(1000);
            // Long enough for the writer to be inside its wait.
            usleep(50000);
            bool in_time = false, held = false;
            double entered_ms = 0.0;
            std::thread framework([&] {
                armFaultStack();
                const auto asked = std::chrono::steady_clock::now();
                {
                    // The turn, which is asked for inside the section: what a
                    // trampoline does first. Two seconds, a callback's wait.
                    GuestTurn turn(bridge, 2.0);
                    held = turn.held();
                    in_time = !written.load();
                    entered_ms = std::chrono::duration<double, std::milli>(
                                     std::chrono::steady_clock::now() - asked).count();
                }
                // And then what the write was waiting for.
                if (in_time && host_rd) {
                    UInt8 sink[64];
                    CFReadStreamRead(host_rd, sink, sizeof sink);
                }
            });
            bool watchdog = false;
            for (int i = 0; i < 3000 && !written.load(); ++i) usleep(1000);
            if (!written.load() && host_rd) {
                watchdog = true;
                UInt8 sink[64];
                CFReadStreamRead(host_rd, sink, sizeof sink);
            }
            writer.join();
            framework.join();
            say("a framework thread got in", !held ? "not at all"
                                             : in_time ? "while the write waited"
                                                       : "only after the write");
            say("...after", std::to_string((long long)entered_ms) + " ms");
            say("...in a tenth of a second", yes(held && in_time && entered_ms < 100.0));
            say("the write answered", std::to_string((int32_t)answered));
            say("drained by the watchdog", yes(watchdog));
            return 0;
        }
        if (do_streamfamily) {
            hdr("a stream's and a socket's calls, made from the guest");
            // The write above waits for the network. The rest of what can be
            // asked of a stream, a socket, a host or a net service waits for
            // a lock: the object's own, which the framework's connection
            // queue takes, or the socket manager's, which a close asks for
            // when it takes the socket off its run loop. Those threads call
            // framework methods a guest may have replaced while they hold
            // it, so a close made holding the bridge's section waited for
            // the socket manager and the socket manager waited to
            // enter the bridge. The family is made outside the section by
            // rule, the hand-written read side as the generated write side,
            // and with the turn lent wherever the call is handed an object
            // that already exists.
            //
            // Nothing of the guest's runs here, and nothing goes out on a
            // network. Each stream is an object of a class made here below
            // NSInputStream or NSOutputStream, which CoreFoundation answers
            // by sending the method the function stands for; every such
            // method stops at a gate, as the real one stops at a lock, until
            // it is opened or half a second has gone. The socket is a
            // datagram socket that is never bound, whose context has a
            // release callback that stops at the same gate: invalidating it
            // calls that. The caller is a thread with a context of its own
            // that holds the turn and makes the call through dispatch. The
            // other thread is the framework's: it asks for the turn the way
            // a replaced method's trampoline does, and opens the gate only
            // once it has it. IOS32_GEN_SECTION=1 is the arm in which it is
            // shut out, and the half second is how that arm gets out.
            struct Gate {
                std::atomic<bool> reached{false};
                std::atomic<bool> open{false};
                void wait() {
                    reached = true;
                    for (int i = 0; i < 500 && !open.load(); ++i) usleep(1000);
                }
            };
            static Gate gate;
            auto say = [](const char* what, const std::string& value) {
                printf("  %-36s  %s\n", what, value.c_str());
            };
            say("the SDK call is made", callsInsideTheSection() ? "inside the section"
                                                                : "outside the section");
            // The two classes. Every method a stream function is answered
            // with, and the three a subclass has to have for CoreFoundation
            // to take it as a stream at all.
            using V0 = void (*)(void*, SEL);
            using B0 = signed char (*)(void*, SEL);
            using U0 = unsigned long (*)(void*, SEL);
            using O0 = void* (*)(void*, SEL);
            using O1 = void* (*)(void*, SEL, void*);
            using B2 = signed char (*)(void*, SEL, void*, void*);
            using V2 = void (*)(void*, SEL, void*, void*);
            using L2 = long (*)(void*, SEL, void*, unsigned long);
            using B3 = signed char (*)(void*, SEL, unsigned long, void*, void*);
            auto streamClass = [&](const char* name, const char* super, bool reads) -> Class {
                Class cls = objc_allocateClassPair(objc_getClass(super), name, 0);
                if (!cls) return nullptr;
                auto add = [&](const char* sel, IMP imp, const char* types) {
                    class_addMethod(cls, sel_registerName(sel), imp, types);
                };
                add("open", (IMP)(V0)[](void*, SEL) { gate.wait(); }, "v@:");
                add("close", (IMP)(V0)[](void*, SEL) { gate.wait(); }, "v@:");
                add("streamStatus", (IMP)(U0)[](void*, SEL) -> unsigned long {
                        gate.wait();
                        return kCFStreamStatusOpen;
                    }, "Q@:");
                add("streamError", (IMP)(O0)[](void*, SEL) -> void* {
                        gate.wait();
                        return nullptr;
                    }, "@@:");
                add(reads ? "hasBytesAvailable" : "hasSpaceAvailable",
                    (IMP)(B0)[](void*, SEL) -> signed char {
                        gate.wait();
                        return 0;
                    }, "c@:");
                add(reads ? "read:maxLength:" : "write:maxLength:",
                    (IMP)(L2)[](void*, SEL, void*, unsigned long) -> long {
                        gate.wait();
                        return 0;
                    }, "q@:^vQ");
                add("propertyForKey:", (IMP)(O1)[](void*, SEL, void*) -> void* {
                        gate.wait();
                        return nullptr;
                    }, "@@:@");
                add("setProperty:forKey:", (IMP)(B2)[](void*, SEL, void*, void*) -> signed char {
                        gate.wait();
                        return 1;
                    }, "c@:@@");
                for (const char* sel : {"_scheduleInCFRunLoop:forMode:",
                                        "_unscheduleFromCFRunLoop:forMode:",
                                        "scheduleInRunLoop:forMode:",
                                        "removeFromRunLoop:forMode:"}) {
                    add(sel, (IMP)(V2)[](void*, SEL, void*, void*) { gate.wait(); }, "v@:^v@");
                }
                add("_setCFClientFlags:callback:context:",
                    (IMP)(B3)[](void*, SEL, unsigned long, void*, void*) -> signed char {
                        return 1;
                    }, "c@:Q^?^v");
                add("_cfTypeID",
                    reads ? (IMP)(U0)[](void*, SEL) -> unsigned long { return CFReadStreamGetTypeID(); }
                          : (IMP)(U0)[](void*, SEL) -> unsigned long { return CFWriteStreamGetTypeID(); },
                    "Q@:");
                objc_registerClassPair(cls);
                return cls;
            };
            auto make = [](Class cls) -> void* {
                if (!cls) return nullptr;
                void* raw = reinterpret_cast<O0>(objc_msgSend)((void*)cls, sel_registerName("alloc"));
                return reinterpret_cast<O0>(objc_msgSend)(raw, sel_registerName("init"));
            };
            void* input = make(streamClass("Ios32GatedInput", "NSInputStream", true));
            void* output = make(streamClass("Ios32GatedOutput", "NSOutputStream", false));
            CFSocketContext context{};
            context.info = &gate;
            context.release = [](const void* info) { static_cast<Gate*>(const_cast<void*>(info))->wait(); };
            CFSocketRef socket = CFSocketCreate(nullptr, PF_INET, SOCK_DGRAM, 0, 0,
                                                nullptr, &context);
            if (!input || !output || !socket) {
                printf("  the gated objects could not be made\n");
                return 1;
            }
            const uint32_t scratch = 0xC0E00000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t caller_sp = scratch + 0x5000, bytes = scratch + 0x200;
            const uint32_t rd = bridge.handleFor(input), wr = bridge.handleFor(output);
            const uint32_t so = bridge.handleFor((void*)socket);
            const uint32_t loop = bridge.handleFor((void*)CFRunLoopGetMain());
            const uint32_t mode = bridge.handleFor((void*)kCFRunLoopDefaultMode);
            const uint32_t key = bridge.handleFor((void*)kCFStreamPropertyDataWritten);
            int let_in = 0, asked = 0;
            auto arm = [&](const char* sym, const std::vector<uint32_t>& args) {
                gate.reached = false;
                gate.open = false;
                std::atomic<bool> returned{false};
                std::thread caller([&] {
                    armFaultStack();
                    bridge.adoptCallbackContext();
                    {
                        GuestTurn turn(bridge, -1.0);
                        Interpreter mine(img, memory, loader);
                        for (uint32_t& r : mine.cpu().r) r = 0;
                        for (size_t i = 0; i < args.size() && i < 4; ++i) mine.cpu().r[i] = args[i];
                        mine.cpu().sp() = caller_sp;
                        mine.cpu().lr() = 0;
                        const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                        if (idx != UINT32_MAX) bridge.dispatch(mine, idx);
                        returned = true;
                    }
                    bridge.releaseGuestContext();
                });
                // Until the framework call is at its gate, or has come back
                // without ever getting there.
                while (!gate.reached.load() && !returned.load()) usleep(1000);
                const bool reached = gate.reached.load();
                bool in_time = false;
                std::thread framework([&] {
                    armFaultStack();
                    {
                        GuestTurn turn(bridge, 2.0);
                        in_time = turn.held() && !returned.load();
                    }
                    if (in_time) gate.open = true;
                });
                caller.join();
                framework.join();
                ++asked;
                if (reached && in_time) ++let_in;
                say(sym + 1, !reached ? "never got to the framework"
                             : in_time ? "let a framework thread in"
                                       : "shut it out");
            };
            // The read side, which is written by hand.
            arm("_CFReadStreamOpen", {rd});
            arm("_CFReadStreamGetStatus", {rd});
            arm("_CFReadStreamHasBytesAvailable", {rd});
            arm("_CFReadStreamRead", {rd, bytes, 64});
            arm("_CFReadStreamCopyProperty", {rd, key});
            arm("_CFReadStreamSetProperty", {rd, key, key});
            arm("_CFReadStreamScheduleWithRunLoop", {rd, loop, mode});
            arm("_CFReadStreamUnscheduleFromRunLoop", {rd, loop, mode});
            arm("_CFReadStreamCopyError", {rd});
            arm("_CFReadStreamClose", {rd});
            // The write side and the socket, which are generated.
            arm("_CFWriteStreamOpen", {wr});
            arm("_CFWriteStreamGetStatus", {wr});
            arm("_CFWriteStreamCanAcceptBytes", {wr});
            arm("_CFWriteStreamWrite", {wr, bytes, 64});
            arm("_CFWriteStreamCopyProperty", {wr, key});
            arm("_CFWriteStreamSetProperty", {wr, key, key});
            arm("_CFWriteStreamScheduleWithRunLoop", {wr, loop, mode});
            arm("_CFWriteStreamUnscheduleFromRunLoop", {wr, loop, mode});
            arm("_CFWriteStreamCopyError", {wr});
            arm("_CFWriteStreamClose", {wr});
            arm("_CFSocketInvalidate", {so});
            say("calls that let it in", std::to_string(let_in) + " of " + std::to_string(asked));
            return 0;
        }
        if (do_aliasblocks) {
            hdr("a displaced perform, sent under its alias");
            // A guest that replaces a framework method and calls through to
            // the original is answered with a send of the alias the original
            // was given. Whether a send waits for another thread -- and so
            // lends the turn -- is read off its selector's name, and the
            // alias's name is not the selector's:
            // -performSelector:onThread:withObject:waitUntilDone:modes:
            // sent to the main thread from another one, waiting, kept the
            // turn under its alias, and the main thread's perform was
            // declined against it.
            //
            // Asked of the classifier itself, on the thread the send would
            // be made from: under the selector's own name and under the
            // alias, from a thread that is not the main one, and under the
            // alias from the main thread, where the perform is called inline
            // and waits for nothing. IOS32_ALIAS_BLOCKS=0 is the arm that
            // reads the alias's own name.
            auto say = [](const char* what, int answer) {
                printf("  %-26s  %s\n", what,
                       answer < 0 ? "no alias" : answer ? "waits" : "does not wait");
            };
            int own = -1, alias = -1;
            std::thread other([&] {
                own = bridge.performBlocksForProbe(false);
                alias = bridge.performBlocksForProbe(true);
            });
            other.join();
            say("under its own selector", own);
            say("under the alias", alias);
            say("...on the main thread", bridge.performBlocksForProbe(true));
            return 0;
        }
        if (do_lockblocks) {
            hdr("a lock taken on a Core Data object");
            // Code written before a managed object context had a queue of
            // its own shares one context between threads and wraps every use
            // in [context lock] ... [context unlock], or in the
            // coordinator's. That -lock is a wait for whichever thread holds
            // it, with no guest code running meanwhile -- and the holder may
            // be queued on the turn, having lent it inside a fetch. One
            // guest's stop sat there: its operation thread held the
            // context's lock and waited for the turn, its main thread held
            // the turn and waited for the lock.
            //
            // Asked of the classifier itself: -lock to a context, to a
            // coordinator, to an NSLock, which always waited, and to a plain
            // object, which never does. IOS32_CONTEXT_LOCK=0 is the arm in
            // which only the listed lock classes wait.
            for (const char* name : {"NSManagedObjectContext", "NSPersistentStoreCoordinator",
                                     "NSLock", "NSObject"}) {
                const int answer = bridge.lockBlocksForProbe(name);
                printf("  %-30s  %s\n", name,
                       answer < 0 ? "no such class" : answer ? "waits" : "does not wait");
            }
            hdr("work handed to other threads and waited for");
            // -[NSOperationQueue addOperations:waitUntilFinished:] is an add
            // and a wait in one, and a concurrent enumeration or sort calls
            // the guest's block on several threads and comes back after all
            // of them. Each waits by its flag: the same send asked not to
            // wait, or for the elements in order, stays on this thread. And
            // a class that is not Foundation's own may use any of the names.
            const struct {
                const char* what;
                const char* cls;
                const char* selector;
                uint64_t first, second;
            } sends[] = {
                {"operations, waited for", "NSOperationQueue",
                 "addOperations:waitUntilFinished:", 0, 1},
                {"operations, not waited for", "NSOperationQueue",
                 "addOperations:waitUntilFinished:", 0, 0},
                {"operations, another class", "NSObject", "addOperations:waitUntilFinished:", 0,
                 1},
                {"objects, concurrent", "NSArray", "enumerateObjectsWithOptions:usingBlock:", 1,
                 0},
                {"objects, in order", "NSArray", "enumerateObjectsWithOptions:usingBlock:", 0, 0},
                {"objects, reversed", "NSArray", "enumerateObjectsWithOptions:usingBlock:", 2, 0},
                {"objects at indexes, concurrent", "NSArray",
                 "enumerateObjectsAtIndexes:options:usingBlock:", 0, 1},
                {"objects at indexes, in order", "NSArray",
                 "enumerateObjectsAtIndexes:options:usingBlock:", 1, 0},
                {"entries, concurrent", "NSDictionary",
                 "enumerateKeysAndObjectsWithOptions:usingBlock:", 1, 0},
                {"a sort, concurrent", "NSMutableArray", "sortWithOptions:usingComparator:", 1,
                 0},
                {"a sort, stable", "NSMutableArray", "sortWithOptions:usingComparator:", 16, 0},
                {"another class, concurrent", "NSObject",
                 "enumerateObjectsWithOptions:usingBlock:", 1, 0},
            };
            for (const auto& s : sends) {
                const int answer =
                    bridge.sendBlocksForProbe(s.cls, s.selector, s.first, s.second);
                printf("  %-30s  %s\n", s.what,
                       answer < 0 ? "no such class" : answer ? "waits" : "does not wait");
            }
            return 0;
        }

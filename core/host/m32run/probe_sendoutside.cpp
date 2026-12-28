// Part of core/host/m32run.cpp: main's probe --sendoutside.
        if (do_sendoutside) {
            hdr("a stop while a send waits in a framework");
            // A thread of the guest's sends a connection a synchronous request
            // and the session is ended before the answer comes. The stop gives
            // back what the guest holds and what the handle table does, and
            // nothing else holds the request: what is read is whether it is still an object when
            // the framework, back from its wait, asks it something, and whether
            // it goes once the send is over.
            const uint32_t send_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            const uint32_t scratch = 0xC0800000u, span = 0x4000u;
            std::string perr;
            if (send_idx == UINT32_MAX ||
                !memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: no room for what this needs: %s\n", perr.c_str());
                return 1;
            }
            struct Seen {
                std::atomic<int> ended{0};          // the ones the send uses
                std::atomic<int> unused_ended{0};   // one it does not
                std::atomic<bool> waiting{false}, answer{false}, alive{false}, back{false};
            };
            static Seen seen;
            static const char kUnused = 0;
            using Plain = void* (*)(void*, SEL);
            auto host_send = [](void* to, const char* sel) {
                return reinterpret_cast<Plain>(objc_msgSend)(to, sel_registerName(sel));
            };
            // The connection, whose wait is this probe's, and an object that
            // counts its end; each class under the framework's own.
            auto counted = [](const char* name, const char* over) {
                Class made = objc_allocateClassPair(objc_getClass(over), name, 0);
                class_addMethod(made, sel_registerName("dealloc"),
                                reinterpret_cast<IMP>(+[](void* self, SEL cmd) {
                                    ++(objc_getAssociatedObject((id)self, &kUnused) ? seen.unused_ended
                                                                                    : seen.ended);
                                    static const IMP up = class_getMethodImplementation(
                                        objc_getClass("NSObject"), sel_registerName("dealloc"));
                                    reinterpret_cast<void (*)(void*, SEL)>(up)(self, cmd);
                                }),
                                "v16@0:8");
                return made;
            };
            Class request_class = counted("Ios32ProbeAsked", "NSObject");
            objc_registerClassPair(request_class);
            Class connection_class = objc_allocateClassPair(objc_getClass("NSURLConnection"),
                                                            "Ios32ProbeSlowConnection", 0);
            class_addMethod(connection_class,
                            sel_registerName("sendSynchronousRequest:returningResponse:error:"),
                            reinterpret_cast<IMP>(+[](void*, SEL, void* request, void*, void*) -> void* {
                                seen.waiting = true;
                                while (!seen.answer) usleep(1000);
                                seen.alive = seen.ended == 0 &&
                                             object_getClass((id)request) ==
                                                 objc_getClass("Ios32ProbeAsked");
                                return nullptr;
                            }),
                            "@40@0:8@16^@24^@32");
            objc_registerClassPair(connection_class);
            // Each made, handed to the guest and the guest's own from there.
            auto handed = [&](Class cls, bool unused) {
                void* obj = host_send(host_send((void*)cls, "alloc"),
                                      cls == connection_class ? "self" : "init");
                if (unused) {
                    objc_setAssociatedObject((id)obj, &kUnused, (id)objc_getClass("NSObject"),
                                             OBJC_ASSOCIATION_ASSIGN);
                }
                const uint32_t word = bridge.handleFor(obj);
                bridge.guestOwnsCreated(word);
                return word;
            };
            const uint32_t connection = handed(connection_class, false);
            const uint32_t request = handed(request_class, false);
            handed(request_class, true);
            std::thread guest([&] {
                armFaultStack();
                Interpreter mine(img, memory, loader);
                mine.cpu().sp() = scratch + 0x3000;
                if (!bridge.adoptGuestContext()) return;
                mine.cpu().r[0] = connection;
                mine.cpu().r[1] =
                    bridge.guestSelector("sendSynchronousRequest:returningResponse:error:");
                mine.cpu().r[2] = request;
                mine.cpu().r[3] = 0;
                mine.cpu().lr() = 0;
                bridge.dispatch(mine, send_idx);
                seen.back = true;
                bridge.releaseGuestContext();
            });
            const auto began = std::chrono::steady_clock::now();
            while (!seen.waiting &&
                   std::chrono::steady_clock::now() - began < std::chrono::seconds(10))
                bridge.pumpDuringGuestWait(), usleep(1000);
            auto say = [](const char* what, const std::string& value) {
                printf("  %-52s  %s\n", what, value.c_str());
            };
            auto yes = [](bool v) { return std::string(v ? "yes" : "no"); };
            say("the send waits in the framework", yes(seen.waiting));
            bridge.shutdown();
            say("the session was stood down", yes(bridge.releaseGuestCode()));
            bridge.tearDownGuestInstances();
            bridge.releaseHandles();
            say("the stop let go of what no send uses", yes(seen.unused_ended == 1));
            say("...and not of the request that is out", yes(seen.ended == 0));
            seen.answer = true;
            guest.join();
            say("the framework finds it an object after its wait", yes(seen.alive));
            say("the send is back, and the request has gone", yes(seen.back && seen.ended == 1));
            return 0;
        }

// Part of core/host/m32run.cpp: main's probe --threadshell.
        if (do_threadshell) {
            hdr("a word kept in a thread the guest did not make");
            // A guest with a thread class of its own reads that class's
            // ivars off whatever +[NSThread currentThread] answers -- on the
            // main thread, the framework's own NSThread, which is no
            // instance of it. On a device the word lands in the slack of
            // the object's allocation and is read back. A handle has four
            // bytes behind it, and the next handle's word after those. See
            // the thread arm of ObjCBridge::handleFor.
            //
            // The class here is made as a guest makes one at run time, with
            // one ivar the size of a pointer, and its offset is asked of the
            // runtime as the guest's own code is told it. The word is
            // written at that offset from the main thread's object, some
            // dozens of objects are made so that the handle table moves on
            // past where it was, and the word is read again.
            //
            // Two threads that are not the main one say where the line is:
            // one asks for its thread object before the guest has any thread
            // class, and is given a handle as it always was; one asks
            // afterwards, and reads zero where the main thread wrote.
            //
            // IOS32_THREAD_SHELL=0 is the arm that has to lose the word.
            const uint32_t send_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            if (send_idx == UINT32_MAX) {
                printf("  no room for the traps this needs\n");
                return 1;
            }
            const uint32_t scratch = 0xC0A00000u, span = 0x8000u;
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
            // Through dispatch, as the guest's own calls arrive. `on_stack`
            // is the fifth argument, for the one call here that has one.
            auto call_on = [&](Interpreter& p, uint32_t stack, const char* sym,
                               const std::vector<uint32_t>& args, uint32_t on_stack = 0) -> uint32_t {
                for (uint32_t& r : p.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) p.cpu().r[i] = args[i];
                p.cpu().sp() = stack;
                memory.write<uint32_t>(stack, on_stack);
                p.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(p, idx).handled) return 0;
                return p.cpu().r[0];
            };
            auto call = [&](const char* sym, const std::vector<uint32_t>& args,
                            uint32_t on_stack = 0) {
                return call_on(probe, scratch + 0x7000, sym, args, on_stack);
            };
            auto send = [&](uint32_t receiver, const char* sel, uint32_t arg = 0) {
                return call("_objc_msgSend", {receiver, bridge.guestSelector(sel), arg});
            };
            auto text = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            auto say = [](const char* what, const std::string& value) {
                printf("  %-27s  %s\n", what, value.c_str());
            };
            auto kind = [&](uint32_t object) {
                return std::string(!object                          ? "nothing"
                                   : ObjCBridge::isHandle(object) ? "a handle"
                                                                  : "a block of the guest's");
            };
            const uint32_t thread_class = bridge.handleFor((void*)objc_getClass("NSThread"));
            // Where a guest's load or store lands. The handle table is open
            // to the guest without being listed as a mapping of its own, so
            // it is named here: that is where the losing arm writes.
            auto reachable = [&](uint32_t at) {
                return ObjCBridge::isHandle(at) || memory.isMapped(at);
            };
            auto peek = [&](uint32_t at) {
                uint32_t v;
                memcpy(&v, memory.host(at), sizeof v);
                return v;
            };
            // The current thread's object as another host thread is given
            // it, and the word at `off` from it -- UINT32_MAX where there is
            // no such address to read.
            struct Seen { uint32_t object = 0, word = UINT32_MAX; bool slot = false; };
            auto elsewhere = [&](uint32_t off) {
                Seen s;
                std::thread t([&] {
                    armFaultStack();
                    Interpreter p(img, memory, loader);
                    if (!bridge.adoptGuestContext()) return;
                    s.slot = true;
                    s.object = call_on(p, scratch + 0x6000, "_objc_msgSend",
                                       {thread_class, bridge.guestSelector("currentThread"), 0});
                    if (off != UINT32_MAX && s.object && reachable(s.object + off))
                        s.word = peek(s.object + off);
                    bridge.releaseGuestContext();
                });
                t.join();
                return s;
            };
            {
                const char* v = getenv("IOS32_THREAD_SHELL");
                say("such a thread has room", !(v && v[0] == '0') ? "yes" : "no");
            }

            // ---- before the guest has a thread class of its own
            const Seen before = elsewhere(UINT32_MAX);
            say("with no thread class yet", before.slot ? kind(before.object)
                                                        : "not asked (no slot)");

            // ---- the class, and where its one ivar is
            const uint32_t cls = call("_objc_allocateClassPair",
                                      {thread_class, text(scratch + 0x100, "Ios32ShellThread"), 0});
            const uint32_t name = text(scratch + 0x140, "context");
            const uint32_t added =
                call("_class_addIvar", {cls, name, 4, 2}, text(scratch + 0x160, "^v"));
            call("_objc_registerClassPair", {cls});
            const uint32_t ivar = call("_class_getInstanceVariable", {cls, name});
            const uint32_t off = ivar ? call("_ivar_getOffset", {ivar}) : 0;
            if (!cls || !added || !ivar || !off) {
                printf("  the class could not be made\n");
                return 1;
            }
            // Past everything NSThread declares, which is where a class's
            // own ivars start -- inside the padding NSThread ends with, on
            // this host, so not past its size.
            say("the class has an ivar", off >= 2 * sizeof(void*) ? "yes" : "no");

            // ---- the main thread's object, written and read back
            const uint32_t word = 0x5EEDC0DEu;
            const uint32_t mine = send(thread_class, "currentThread");
            say("the main thread's object", kind(mine));
            if (!mine || !reachable(mine + off)) {
                say("the word, read back", "nowhere to write it");
                return 0;
            }
            memcpy(memory.host(mine + off), &word, sizeof word);
            const uint32_t plain = bridge.handleFor((void*)objc_getClass("NSObject"));
            for (int i = 0; i < 64; ++i) send(send(plain, "alloc"), "init");
            const uint32_t again = send(thread_class, "currentThread");
            say("asked again", again == mine ? "the same" : "another");
            say("the word, read back",
                reachable(again + off) && peek(again + off) == word
                    ? "as written"
                    : "something else");
            using Asks = void* (*)(void*, SEL);
            void* const host_thread = reinterpret_cast<Asks>(objc_msgSend)(
                (void*)objc_getClass("NSThread"), sel_registerName("currentThread"));
            say("it is still the thread",
                bridge.objectFor(mine) == host_thread &&
                        (send(mine, "isMainThread") & 0xFF) != 0
                    ? "yes"
                    : "no");

            // ---- an instance of the guest's own class is the guest's
            const uint32_t own = send(send(cls, "alloc"), "init");
            say("an instance of the class", kind(own));

            // ---- and another thread the guest did not make reads nothing
            const Seen after = elsewhere(off);
            if (!after.slot) {
                say("another such thread's", "not asked (no slot)");
            } else {
                say("another such thread's", after.object == mine ? "the main thread's own"
                                                                  : kind(after.object));
                say("...and its word",
                    after.word == UINT32_MAX ? "nowhere to read it"
                    : after.word == 0        ? "zero"
                    : after.word == word     ? "the main thread's"
                                             : "something else");
            }
            return 0;
        }

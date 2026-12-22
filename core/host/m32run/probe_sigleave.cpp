// Part of core/host/m32run.cpp: main's probe --sigleave.
        if (do_sigleave) {
            hdr("a signal handler left by a raise, an exception or a fault");
            // A fault inside a guest's own handler is not handed to it again
            // (ObjCBridge::deliverGuestSignal), and what says a handler is
            // running is a mark of the host thread's. A handler that returns
            // to the sigreturn trap or leaves by longjmp takes it off; one that
            // leaves another way -- it raises its signal again, raises an
            // Objective-C exception nothing in the guest catches, or faults
            // itself -- ends the call it was entered in instead, and left the
            // mark standing: every later fault on the thread went to nobody,
            // and the main thread is the same thread in the next session.
            //
            // Here a callback faults (`ldr r0, [r1, #0xc]` with r1 nought),
            // with a SIGSEGV handler of the guest's own that counts itself and
            // keeps the siginfo and the context it was handed, and then
            //
            //   raises SIGSEGV at itself;
            //   sends +[NSException raise:format:];
            //   loads from the null page, which is a fault inside it.
            //
            // Each callback is run twice on this thread, the second time to
            // see that the handler is entered again. Then this session is left
            // with a handler still running in it (a delivery that is never
            // left), it is shut down, and a second session, a bridge made over
            // the same memory as a relaunch makes one, has its own handler
            // installed and its own callback fault on the same thread: the
            // fault goes to that handler, which is handed a siginfo and a
            // context of the second session's.
            constexpr uint32_t scratch = 0xB6000000u;
            constexpr uint32_t fault_at = scratch, raising = scratch + 0x40,
                               throwing = scratch + 0xC0, faulting = scratch + 0x140;
            constexpr uint32_t table = scratch + 0xF00;
            // The table the handlers read and write: the two traps, the
            // send's four arguments, and what the handler saw.
            constexpr uint32_t kRaise = 0x00, kSend = 0x04, kClass = 0x08, kSel = 0x0C,
                               kName = 0x10, kFormat = 0x14, kRan = 0x18, kInfo = 0x1C,
                               kContext = 0x20;
            // mov r1, #0 ; ldr r0, [r1, #0xc] ; bx lr
            static const uint32_t kFault[] = {0xE3A01000, 0xE591000C, 0xE12FFF1E};
            // What every handler does first: push {r4, lr} ; r12 = the table
            // (movw, movt) ; one more run counted ; the siginfo, the context
            // and the number kept.
            static const uint32_t kCounts[] = {
                0xE92D4010, 0xE300CF00, 0xE34BC600, 0xE59C3018, 0xE2833001,
                0xE58C3018, 0xE58C101C, 0xE58C2020, 0xE58C0024,
            };
            // ...then mov r0, #11 ; ldr r12, [r12] ; blx r12 (raise) ; pop {r4, pc}
            static const uint32_t kRaising[] = {0xE3A0000B, 0xE59CC000, 0xE12FFF3C, 0xE8BD8010};
            // ...then r0-r3 the class, the selector, the name and the format ;
            // ldr r12, [r12, #4] ; blx r12 (objc_msgSend) ; pop {r4, pc}
            static const uint32_t kThrowing[] = {0xE59C0008, 0xE59C100C, 0xE59C2010, 0xE59C3014,
                                                 0xE59CC004, 0xE12FFF3C, 0xE8BD8010};
            // ...then mov r0, #0 ; ldr r0, [r0, #0x10] ; pop {r4, pc}
            static const uint32_t kFaulting[] = {0xE3A00000, 0xE5900010, 0xE8BD8010};
            {
                std::string perr;
                if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
            }
            memset(memory.host(scratch), 0, 0x10000);
            memcpy(memory.host(fault_at), kFault, sizeof kFault);
            auto handler = [&](uint32_t at, const uint32_t* tail, size_t words) {
                memcpy(memory.host(at), kCounts, sizeof kCounts);
                memcpy(memory.host(at + sizeof kCounts), tail, words * 4);
            };
            handler(raising, kRaising, sizeof kRaising / 4);
            handler(throwing, kThrowing, sizeof kThrowing / 4);
            handler(faulting, kFaulting, sizeof kFaulting / 4);
            noteCodeCopiedOutOfAnImage(scratch, 0x200);

            // A session as the probe begins one: the bridge's first trap,
            // the death the log would say, and the image's traps for the two
            // calls the handlers make.
            auto begin = [&](ObjCBridge& b, Interpreter& maker) -> bool {
                b.setDeathHandler([](ObjCBridge::Death, const char* detail) {
                    printf("  died: %.160s\n", detail);
                });
                const uint32_t trap = loader.trapForSymbol("_time");
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                for (uint32_t& r : maker.cpu().r) r = 0;
                maker.cpu().sp() = scratch + 0x10000 - 256;
                if (idx == UINT32_MAX || !b.dispatch(maker, idx).handled) return false;
                memory.write<uint32_t>(table + kRaise, loader.trapForSymbol("_raise"));
                memory.write<uint32_t>(table + kSend, loader.trapForSymbol("_objc_msgSend"));
                memory.write<uint32_t>(table + kClass,
                                       b.handleFor((void*)objc_getClass("NSException")));
                memory.write<uint32_t>(table + kSel, b.guestSelector("raise:format:"));
                memory.write<uint32_t>(table + kName,
                                       b.handleFor((void*)CFSTR("Ios32ProbeSignalRaise")));
                memory.write<uint32_t>(table + kFormat,
                                       b.handleFor((void*)CFSTR("raised in its handler")));
                return true;
            };
            // The guest's sigaction for SIGSEGV, with SA_SIGINFO.
            auto install = [&](ObjCBridge& b, Interpreter& maker, uint32_t fn) {
                const uint32_t act = b.libc().heap().alloc(16);
                memory.write<uint32_t>(act + 0, fn);
                memory.write<uint32_t>(act + 4, 0);
                memory.write<uint32_t>(act + 8, 0x40);
                maker.cpu().r[0] = 11;
                maker.cpu().r[1] = act;
                maker.cpu().r[2] = 0;
                std::string serr;
                b.libc().call("_sigaction", maker, b, &serr);
            };
            // The faulting routine as a callback, and what came of it.
            auto run = [&](ObjCBridge& b, const char* what) {
                memory.write<uint32_t>(table + kRan, 0);
                memory.write<uint32_t>(table + kInfo, 0);
                memory.write<uint32_t>(table + kContext, 0);
                uint64_t res = 0;
                std::string why;
                const uint64_t before = b.signalsDelivered();
                const bool ran = b.callGuestPointer(fault_at, {}, {}, &res, &why);
                const uint64_t delivered = b.signalsDelivered() - before;
                const uint32_t times = memory.read<uint32_t>(table + kRan);
                char how[320];
                snprintf(how, sizeof how,
                         "%s, %llu signal%s delivered, the handler ran %u time%s: %.160s",
                         ran ? "returned" : "stopped", (unsigned long long)delivered,
                         delivered == 1 ? "" : "s", times, times == 1 ? "" : "s",
                         ran ? "" : why.c_str());
                printf("  %s: %s\n", what, how);
            };

            Interpreter maker(img, memory, loader);
            if (!begin(bridge, maker)) {
                printf("  this app has no time() to start the session with\n");
                return 0;
            }
            install(bridge, maker, raising);
            run(bridge, "session 1, a handler that raises its signal again");
            run(bridge, "session 1, the same fault again");
            install(bridge, maker, throwing);
            run(bridge, "session 1, a handler that raises an exception");
            run(bridge, "session 1, the same fault again after the exception");
            install(bridge, maker, faulting);
            run(bridge, "session 1, a handler that faults itself");
            {
                // And a handler still running as the session ends: delivered
                // here and never left, as a session that ended inside one
                // leaves it.
                Interpreter inside(img, memory, loader);
                inside.cpu().sp() = scratch + 0x8000;
                printf("  session 1, a handler left running as the session ends: %s\n",
                       bridge.deliverGuestSignal(inside, 11) ? "delivered" : "refused");
            }
            bridge.shutdown();
            {
                ObjCBridge second(memory, loader);
                second.registerGuestClasses(img);
                Interpreter maker2(img, memory, loader);
                if (!begin(second, maker2)) {
                    printf("  the second session could not begin\n");
                    return 0;
                }
                install(second, maker2, raising);
                run(second, "session 2, a handler that raises its signal again");
                run(second, "session 2, the same fault again");
                // Blocks the second session's allocator handed out, which a
                // siginfo or a context kept from the first is not.
                const uint32_t info = memory.read<uint32_t>(table + kInfo);
                const uint32_t context = memory.read<uint32_t>(table + kContext);
                printf("  session 2, the siginfo and the context its handler is handed: %s\n",
                       !info || !context ? "none"
                       : second.allocGuestBlockSize(info) && second.allocGuestBlockSize(context)
                           ? "the session's own"
                           : "NOT THE SESSION'S");
            }
            return 0;
        }

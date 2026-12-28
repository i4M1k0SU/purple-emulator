// Part of core/host/m32run.cpp: main's probe --mainqueue.
        if (do_mainqueue) {
            hdr("the main queue's place in the run loop");
            // Where a block the guest gives its main queue runs: at the main
            // thread's run loop and nowhere else, in its order among what a
            // framework runs for the guest from the main queue. Asked through the guest's
            // imports, with blocks of guest code that take the next number of
            // one count; what this side does takes numbers from the same. The
            // image is the check's own and has the code:
            //
            //   _record: n = ++*lit->count (ldrex/strex); *lit->slot = n
            //   _turns:  _record(lit); CFRunLoopRunInMode(lit->mode, lit->seconds, 0);
            //            _record(lit + 0x40) -- a block's invoke
            uint32_t record_fn = 0, turns_fn = 0;
            for (uint32_t i = 0; i < img.exportCount(); ++i) {
                const std::string_view name = img.str(img.exports()[i].sym_off);
                if (name == "_record") record_fn = img.exports()[i].addr;
                if (name == "_turns") turns_fn = img.exports()[i].addr;
            }
            if (!record_fn || !turns_fn) {
                printf("  the image has no _record and _turns\n");
                return 1;
            }
            const uint32_t scratch = 0xB6200000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            const uint32_t count = scratch + 0x200, main_q = scratch + 0x210;
            const uint32_t timer_type = scratch + 0x214, label = scratch + 0x220;
            memcpy(memory.host(label), "aimed", 6);
            const uint32_t stack_top = scratch + 0x10000 - 256;
            bridge.noteDispatchVariable("__dispatch_main_q", main_q);
            bridge.noteDispatchVariable("__dispatch_source_type_timer", timer_type);

            Interpreter probe(img, memory, loader);
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs,
                            std::initializer_list<uint32_t> stack = {}) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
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
            uint32_t next = scratch + 0x400;
            // A block that records itself, its slot 0x3c past its literal.
            auto fill = [&](uint32_t lit, uint32_t invoke) {
                memory.write<uint32_t>(lit + 12, invoke);
                memory.write<uint32_t>(lit + 20, count);
                memory.write<uint32_t>(lit + 24, lit + 0x3c);
            };
            auto block = [&]() -> uint32_t {
                const uint32_t lit = next;
                next += 0x80;
                fill(lit, record_fn);
                return lit;
            };
            auto ran = [&](uint32_t lit) { return memory.read<uint32_t>(lit + 0x3c); };
            auto mark = [&] {
                return __atomic_add_fetch(reinterpret_cast<uint32_t*>(memory.host(count)), 1u,
                                          __ATOMIC_SEQ_CST);
            };
            auto turn = [](double seconds) {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
            };
            auto yes = [](bool b) { return b ? "yes" : "no"; };

            // ---- not in a wait, at a trap or at a callback's end
            {
                const uint32_t a = block(), other = block();
                call("_dispatch_async", {main_q, a});
                call("_usleep", {3000});
                printf("  run in the main thread's sleep: %s\n", yes(ran(a)));
                bridge.pumpThreads(false);
                printf("  run by the pump: %s\n", yes(ran(a)));
                std::string why;
                uint64_t answer = 0;
                bridge.callGuest(record_fn, {other}, {}, &answer, &why);
                printf("  run at the end of a callback: %s, which ran: %s\n", yes(ran(a)),
                       yes(ran(other)));
                turn(0.05);
                printf("  run in a turn of the run loop: %s\n", yes(ran(a) > ran(other)));
            }
            // ---- in order among what a framework has there for the guest
            {
                const uint32_t a = block(), op = block(), b = block();
                const uint32_t about = scratch + 0x240;  // the block's descriptor: its size
                memory.write<uint32_t>(about + 4, 0x40);
                memory.write<uint32_t>(op, bridge.stackBlockIsa());
                memory.write<uint32_t>(op + 16, about);
                id queue = ((id (*)(Class, SEL))objc_msgSend)(objc_getClass("NSOperationQueue"),
                                                              sel_registerName("mainQueue"));
                call("_dispatch_async", {main_q, a});
                call("_objc_msgSend",
                     {bridge.handleFor((void*)queue), bridge.guestSelector("addOperationWithBlock:"), op});
                call("_dispatch_async", {main_q, b});
                turn(0.05);
                printf("  a block, an operation's and another ran in the order they came: %s\n",
                       yes(ran(a) && ran(a) < ran(op) && ran(op) < ran(b)));
            }
            // ---- one aimed at the main queue, a dispatch_after and a timer source
            {
                const uint32_t q = call("_dispatch_queue_create", {label, 0});
                call("_dispatch_set_target_queue", {q, main_q});
                const uint32_t a = block(), later = block(), tick = block();
                call("_dispatch_async", {q, a});
                const uint32_t lo = call("_dispatch_time", {0, 0, 20000000u, 0});
                const uint32_t hi = probe.cpu().r[1];
                call("_dispatch_after", {lo, hi, main_q, later});
                const uint32_t src = call("_dispatch_source_create", {timer_type, 0, 0, main_q});
                call("_dispatch_source_set_event_handler", {src, tick});
                call("_dispatch_source_set_timer", {src, lo, hi, 0xffffffffu}, {0xffffffffu, 0, 0});
                call("_dispatch_resume", {src});
                call("_usleep", {40000});
                printf("  an aimed queue's, a dispatch_after's and a timer's run in a sleep: %s %s %s\n",
                       yes(ran(a)), yes(ran(later)), yes(ran(tick)));
                turn(0.01);
                // The clock's own work is the pump's, which the launcher turns
                // from its run loop.
                bridge.pumpThreads(false);
                turn(0.05);
                printf("  ...and in a turn after it: %s %s %s\n", yes(ran(a)), yes(ran(later)),
                       yes(ran(tick)));
            }
            // ---- a block that turns the loop itself is not run into
            {
                const uint32_t outer = next;
                next += 0x80;
                fill(outer, turns_fn);
                fill(outer + 0x40, record_fn);
                memory.write<uint32_t>(outer + 0x20, bridge.handleFor((void*)kCFRunLoopDefaultMode));
                const double seconds = 0.03;
                memcpy(memory.host(outer + 0x24), &seconds, 8);
                memory.write<uint32_t>(outer + 0x2c, record_fn);
                memory.write<uint32_t>(outer + 0x30, loader.trapForSymbol("_CFRunLoopRunInMode"));
                const uint32_t b = block();
                __block uint32_t host = 0;
                call("_dispatch_async", {main_q, outer});
                call("_dispatch_async", {main_q, b});
                __block int entered = 0;  // the turn below, and then the block's own
                CFRunLoopObserverRef entry = CFRunLoopObserverCreateWithHandler(
                    nullptr, kCFRunLoopEntry, true, 0, ^(CFRunLoopObserverRef, CFRunLoopActivity) {
                        if (++entered == 2) dispatch_async(dispatch_get_main_queue(), ^{ host = mark(); });
                    });
                CFRunLoopAddObserver(CFRunLoopGetMain(), entry, kCFRunLoopDefaultMode);
                turn(0.2);
                CFRunLoopObserverInvalidate(entry);
                CFRelease(entry);
                printf("  a block that turned the loop ended before the next began: %s\n",
                       yes(ran(outer) && ran(outer + 0x40) > ran(outer) && ran(b) > ran(outer + 0x40)));
                printf("  the host's main queue was served inside it: %s\n",
                       yes(host > ran(outer) && host < ran(outer + 0x40)));
            }
            // ---- one the loop's pump has left to run, that sleeps
            {
                const uint32_t outer = next;
                next += 0x80;
                fill(outer, turns_fn);
                fill(outer + 0x40, record_fn);
                memory.write<uint32_t>(outer + 0x20, 50000);
                memory.write<uint32_t>(outer + 0x2c, record_fn);
                memory.write<uint32_t>(outer + 0x30, loader.trapForSymbol("_usleep"));
                const uint32_t lo = call("_dispatch_time", {0, 0, 1000000u, 0});
                const uint32_t hi = probe.cpu().r[1];
                call("_dispatch_after", {lo, hi, main_q, outer});
                usleep(5000);
                const double began = CFAbsoluteTimeGetCurrent();
                bridge.pumpThreads(false, true);
                const double took = CFAbsoluteTimeGetCurrent() - began;
                printf("  a block that sleeps, run at the run loop, slept: %s\n",
                       yes(ran(outer + 0x40) > ran(outer) && ran(outer) && took >= 0.05));
            }
            // ---- the loop the guest turns outside one serves the main queue
            {
                const uint32_t a = block();
                call("_dispatch_async", {main_q, a});
                const uint32_t mode = bridge.handleFor((void*)kCFRunLoopDefaultMode);
                const double seconds = 0.05;
                uint32_t w[2];
                memcpy(w, &seconds, 8);
                call("_CFRunLoopRunInMode", {mode, w[0], w[1], 0});
                printf("  run in a turn the guest asked for: %s\n", yes(ran(a)));
            }
            // ---- a worker's send, made on the main thread, that turns the
            //      loop itself: the main queue is served inside it
            {
                struct Seen {
                    std::atomic<bool> host{false}, inside{false}, over{false};
                } seen;
                Seen* s = &seen;
                std::thread worker([&bridge, s] {
                    armFaultStack();
                    if (bridge.adoptGuestContext()) {
                        bridge.runOnMainThread(^{
                            dispatch_async(dispatch_get_main_queue(), ^{ s->host = true; });
                            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
                            s->inside = s->host.load();
                        });
                        bridge.releaseGuestContext();
                    }
                    s->over = true;
                });
                while (!seen.over) turn(0.01);
                worker.join();
                printf("  served inside a worker's send that turned the loop: %s\n", yes(seen.inside));
            }
            return 0;
        }

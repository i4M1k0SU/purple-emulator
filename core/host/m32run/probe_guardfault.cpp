// Part of core/host/m32run.cpp: main's probe --guardfault.
        if (do_guardfault) {
            hdr("a fault in a page the guest closed");
            // A runtime that binds lazily maps a page with no access, points
            // what is unbound into it, sets a Mach exception port for
            // EXC_BAD_ACCESS and has a thread of its own receive on it. The
            // first touch faults; the thread reads where, moves the faulted
            // thread's registers and replies, and the touch is made again or
            // somewhere else entirely.
            //
            // All of it is run here as the guest runs it. The access is a
            // guest `ldr` and the handler is a guest thread, both assembled
            // below and lowered where the interpreter arrives in them, and
            // every Mach call either of them makes goes through its trap. The
            // host's part is what the guest's main thread would do: map the
            // page, set the port, start the thread and make the call that
            // faults.
            //
            //   fault:   ldr r0, [r0] ; bx lr
            //   store:   str r1, [r0] ; bx lr
            //   tramp:   ldr r0, [r0, #16] ; add r0, r0, #1 ; bx lr
            //   handler: for (;;) {
            //                if (mach_msg(msg, MACH_RCV_MSG, 0, 0x54, port, 0, 0)) return;
            //                thread = msg.thread.name;
            //                thread_get_state(thread, ARM_EXCEPTION_STATE, exc, &three);
            //                far = exc.far;
            //                thread_get_state(thread, ARM_THREAD_STATE, state, &seventeen);
            //                was_pc = state.pc;
            //                if (new_r0) state.r0 = new_r0;
            //                if (new_pc) state.pc = new_pc;
            //                thread_set_state(thread, ARM_THREAD_STATE, state, 17);
            //                reply = {bits & 0xff, 0x24, msg.remote, 0, id + 100, ret};
            //                mach_msg(reply, MACH_SEND_MSG, 0x24, 0, 0, 0, 0);
            //                ++served;
            //            }
            static const uint32_t kCode[] = {
                0xe5900000, 0xe12fff1e, 0xe5801000, 0xe12fff1e,
                0xe5900010, 0xe2800001, 0xe12fff1e, 0xe320f000,
                0xe320f000, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe320f000, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe92d40f0, 0xe24dd00c, 0xe1a04000, 0xe5940000,
                0xe58d0000, 0xe3a00000, 0xe58d0004, 0xe58d0008,
                0xe2840040, 0xe3a01002, 0xe3a02000, 0xe3a03054,
                0xe594c004, 0xe12fff3c, 0xe3500000, 0x1a00003d,
                0xe594505c, 0xe3a00003, 0xe584001c, 0xe1a00005,
                0xe3a01003, 0xe28420a0, 0xe284301c, 0xe594c008,
                0xe12fff3c, 0xe5840028, 0xe59400a8, 0xe5840018,
                0xe3a00011, 0xe584001c, 0xe1a00005, 0xe3a01001,
                0xe28420b0, 0xe284301c, 0xe594c008, 0xe12fff3c,
                0xe59400ec, 0xe584002c, 0xe5940010, 0xe3500000,
                0x158400b0, 0xe5940014, 0xe3500000, 0x158400ec,
                0xe1a00005, 0xe3a01001, 0xe28420b0, 0xe3a03011,
                0xe594c00c, 0xe12fff3c, 0xe5940040, 0xe20000ff,
                0xe5840100, 0xe3a00024, 0xe5840104, 0xe5940048,
                0xe5840108, 0xe3a00000, 0xe584010c, 0xe5940054,
                0xe2800064, 0xe5840114, 0xe5940024, 0xe5840120,
                0xe3a00000, 0xe58d0000, 0xe58d0004, 0xe58d0008,
                0xe2840c01, 0xe3a01001, 0xe3a02024, 0xe3a03000,
                0xe594c004, 0xe12fff3c, 0xe5940020, 0xe2800001,
                0xe5840020, 0xeaffffb4, 0xe28dd00c, 0xe8bd80f0,
            };
            const uint32_t scratch = 0xB6000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            memcpy(memory.host(scratch), kCode, sizeof kCode);
            // The one way code outside an image is run at all; see
            // noteCodeCopiedOutOfAnImage.
            noteCodeCopiedOutOfAnImage(scratch, sizeof kCode);
            const uint32_t fault_fn = scratch + 0x00, store_fn = scratch + 0x08;
            const uint32_t tramp_fn = scratch + 0x10, handler_fn = scratch + 0x40;
            // What the handler reads and leaves; the offsets are the ones
            // assembled into it.
            const uint32_t ctx = scratch + 0x800;
            enum : uint32_t {
                kPort = 0, kMsgTrap = 4, kGetTrap = 8, kSetTrap = 12, kNewR0 = 16,
                kNewPc = 20, kFar = 24, kServed = 32, kRet = 36, kGot = 40, kWasPc = 44,
                kMsg = 0x40, kReply = 0x100,
            };
            const uint32_t good = scratch + 0xA00;
            memory.write<uint32_t>(good, 0x600DF00Du);
            const uint32_t stack_top = scratch + 0x10000 - 256;

            Interpreter probe(img, memory, loader);
#if IOS32_JIT
            // In the binary that has a JIT (build/m32run-jit) the routines the
            // main thread calls run in it: the load that faults is a word of
            // a compiled block, and what the handler is told and what it
            // moves are the interpreter's all the same -- the fault is put
            // back to its record and taken again there. Every line this
            // prints is the line build/m32run prints, with one more at the
            // end to say the faults did come out of blocks. The JIT is one
            // made here, whatever IOS32_ENGINE gave the run.
            Jit jit(probe);
            if (!jit.available()) {
                printf("  jit unavailable: %s\n", jit.whyNot());
                return 1;
            }
#endif
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs,
                            std::initializer_list<uint32_t> stack = {}) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (!trap || idx == UINT32_MAX) {
                    printf("  no trap for %s\n", sym);
                    return ~0u;
                }
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                uint32_t at = 0;
                for (uint32_t v : stack) memory.write<uint32_t>(stack_top + (at++) * 4, v);
                at = 0;
                for (uint32_t v : regs) probe.cpu().r[at++] = v;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %s: \033[33m%s\033[0m\n", sym, br.error.c_str());
                    return ~0u;
                }
                return probe.cpu().r[0];
            };
            // The guest's own call: into the assembled routine and out by its
            // `bx lr`, or stopped where it faulted.
            auto run = [&](uint32_t fn, uint32_t r0, uint32_t r1 = 0) -> StopReason {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                return probe.callPointer(fn, {r0, r1}, 100000);
            };
            // The handler counts an exception served after it has replied,
            // and the reply is what lets this side go on: the count is waited
            // for rather than read at once.
            auto served = [&](uint32_t n) {
                const auto t0 = std::chrono::steady_clock::now();
                while (memory.read<uint32_t>(ctx + kServed) < n &&
                       std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                               .count() < 2.0)
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                return memory.read<uint32_t>(ctx + kServed);
            };
            auto wait_for = [&](auto done, double seconds) {
                const auto t0 = std::chrono::steady_clock::now();
                while (!done()) {
                    if (std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                            .count() >= seconds)
                        return false;
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
                return true;
            };

            // ---- the page
            //
            // As the runtime asks for it: a table's worth of bytes, no
            // access, anonymous and shared, wherever the system likes.
            constexpr uint32_t kTable = 1052;
            const uint32_t guard =
                call("_mmap", {0, kTable, 0, 0x1001}, {0xFFFFFFFFu, 0, 0, 0});
            const uint32_t host_page = static_cast<uint32_t>(memory.hostPageSize());
            printf("  the page is on a host page boundary: %s\n",
                   guard && guard != ~0u && guard % host_page == 0 ? "yes" : "NO");
            const uint32_t slot = guard + 0x40;

            // ---- with no port, nothing is different
            //
            // The protection is recorded and nothing is closed, so the load
            // reads the zero it always read.
            StopReason r = run(fault_fn, slot);
            printf("  with no port set the load %s, reading %#x; %zu host page(s) closed\n",
                   r == StopReason::Returned ? "returns" : stopReasonName(r),
                   probe.cpu().r[0], memory.closedPages());

            // ---- the port
            uint32_t port = 0;
            const uint32_t port_at = scratch + 0xB00, old = scratch + 0xB40;
            call("_mach_port_allocate", {1, 1, port_at});
            port = memory.read<uint32_t>(port_at);
            const uint32_t self = call("_mach_thread_self", {});
            // The ports that were there, asked first as a caller that means
            // to put them back asks: masks, a count, ports, behaviours,
            // flavours.
            memory.write<uint32_t>(old + 4, 0xEEEEEEEEu);
            uint32_t kr = call("_thread_get_exception_ports", {self, 2, old + 0, old + 4},
                               {old + 8, old + 12, old + 16});
            printf("  before any is set there are %u old port(s) (%s)\n",
                   memory.read<uint32_t>(old + 4), kr == 0 ? "KERN_SUCCESS" : "refused");
            // EXC_MASK_BAD_ACCESS, EXCEPTION_DEFAULT, ARM_THREAD_STATE.
            kr = call("_thread_set_exception_ports", {self, 2, port, 1}, {1});
            printf("  the port is set (%s) and the page is closed: %zu host page(s), "
                   "the slot %s\n",
                   kr == 0 ? "KERN_SUCCESS" : "refused", memory.closedPages(),
                   bridge.libc().closedByGuest(slot) ? "in one" : "NOT in one");
            call("_thread_get_exception_ports", {self, 2, old + 0, old + 4},
                 {old + 8, old + 12, old + 16});
            printf("  ...and read back: %u port(s), %s, mask %#x behaviour %u flavour %u\n",
                   memory.read<uint32_t>(old + 4),
                   memory.read<uint32_t>(old + 8) == port ? "the one set" : "ANOTHER",
                   memory.read<uint32_t>(old + 0), memory.read<uint32_t>(old + 12),
                   memory.read<uint32_t>(old + 16));

            // ---- the handler
            memory.write<uint32_t>(ctx + kPort, port);
            memory.write<uint32_t>(ctx + kMsgTrap, loader.trapForSymbol("_mach_msg"));
            memory.write<uint32_t>(ctx + kGetTrap, loader.trapForSymbol("_thread_get_state"));
            memory.write<uint32_t>(ctx + kSetTrap, loader.trapForSymbol("_thread_set_state"));
            const uint32_t handler = bridge.createThread(handler_fn, ctx);
            printf("  the handler thread %s\n", handler ? "started" : "DID NOT START");

            // ---- a load the handler points somewhere else
            //
            // The handler leaves the pc and moves r0, the load's base, to a
            // word that can be read. The load is made again and completes.
            memory.write<uint32_t>(ctx + kNewR0, good);
            r = run(fault_fn, slot);
            printf("  the load through the closed page %s with %#x\n",
                   r == StopReason::Returned ? "returns" : stopReasonName(r),
                   probe.cpu().r[0]);
            printf("  the handler served %u exception(s): id %u, %u bytes, thread %s, "
                   "task %#x, exception %u, %u codes %#x and %s\n",
                   served(1), memory.read<uint32_t>(ctx + kMsg + 20),
                   memory.read<uint32_t>(ctx + kMsg + 4),
                   memory.read<uint32_t>(ctx + kMsg + 28) == self ? "as mach_thread_self names it"
                                                               : "UNDER ANOTHER NAME",
                   memory.read<uint32_t>(ctx + kMsg + 40), memory.read<uint32_t>(ctx + kMsg + 60),
                   memory.read<uint32_t>(ctx + kMsg + 64), memory.read<uint32_t>(ctx + kMsg + 68),
                   memory.read<uint32_t>(ctx + kMsg + 72) == slot ? "the address touched"
                                                               : "ANOTHER ADDRESS");
            printf("  ...the exception state gave the fault address: %s (%s)\n",
                   memory.read<uint32_t>(ctx + kFar) == slot ? "yes" : "NO",
                   memory.read<uint32_t>(ctx + kGot) == 0 ? "KERN_SUCCESS" : "refused");
            printf("  ...the thread state gave the pc of the load: %s\n",
                   memory.read<uint32_t>(ctx + kWasPc) == fault_fn ? "yes" : "NO");
            printf("  ...and it replied id %u, %u bytes, to the port the message named: %s\n",
                   memory.read<uint32_t>(ctx + kReply + 20), memory.read<uint32_t>(ctx + kReply + 4),
                   memory.read<uint32_t>(ctx + kReply + 8) == memory.read<uint32_t>(ctx + kMsg + 8)
                       ? "yes" : "NO");

            // ---- a pc the handler moves
            //
            // The thread goes on in another routine as if it had called it,
            // with the r0 it was given, and returns to the load's caller.
            memory.write<uint32_t>(ctx + kNewR0, ctx);
            memory.write<uint32_t>(ctx + kNewPc, tramp_fn);
            r = run(fault_fn, slot + 4);
            printf("  sent to another routine the thread %s with %s\n",
                   r == StopReason::Returned ? "returns" : stopReasonName(r),
                   probe.cpu().r[0] == ctx + 1 ? "what it computed" : "SOMETHING ELSE");
            memory.write<uint32_t>(ctx + kNewPc, 0);

            // ---- a store, which is a fault of the same kind
            memory.write<uint32_t>(ctx + kNewR0, good + 4);
            r = run(store_fn, slot + 8, 0x57025702u);
            printf("  a store through the closed page %s and lands %s\n",
                   r == StopReason::Returned ? "returns" : stopReasonName(r),
                   memory.read<uint32_t>(good + 4) == 0x57025702u ? "where the handler said"
                                                                : "NOWHERE");

            // ---- the task's port alone
            //
            // A port set for the whole task is kept and read back, and is not
            // raised on: that is how a crash reporter installs itself, and its
            // handler would write up and refuse every load that has always read
            // zero here. So with the thread's port taken away and only the
            // task's set, nothing is closed, and a load on a thread of its own
            // -- whose body is the load and whose exit value what it read --
            // reads the zero it always read.
            call("_thread_set_exception_ports", {self, 2, 0, 0}, {0});
            kr = call("_task_set_exception_ports", {1, 2, port, 1}, {1});
            memory.write<uint32_t>(old + 4, 0xEEEEEEEEu);
            call("_task_get_exception_ports", {1, 2, old + 0, old + 4},
                 {old + 8, old + 12, old + 16});
            const uint32_t before_thread = memory.read<uint32_t>(ctx + kServed);
            const size_t closed_by_task = memory.closedPages();
            const uint32_t worker = bridge.createThread(fault_fn, slot + 12);
            const bool worker_done =
                worker && wait_for([&] { return bridge.threadFinished(worker); }, 5.0);
            printf("  with only the task's port (%s, read back %s) %zu host page(s) are "
                   "closed and a load on a thread of its own %s with %#x, %u served\n",
                   kr == 0 ? "KERN_SUCCESS" : "refused",
                   memory.read<uint32_t>(old + 4) == 1 && memory.read<uint32_t>(old + 8) == port
                       ? "as set" : "OTHERWISE",
                   closed_by_task, worker_done ? "finished" : "DID NOT FINISH",
                   worker_done ? bridge.threadExitValue(worker) : 0xFFFFFFFFu,
                   memory.read<uint32_t>(ctx + kServed) - before_thread);
            call("_task_set_exception_ports", {1, 2, 0, 0}, {0});
            call("_thread_set_exception_ports", {self, 2, port, 1}, {1});

            // ---- a fault the guest did not arrange
            //
            // Nowhere near the page: not raised, and the stop it always was.
            const uint32_t served_before = memory.read<uint32_t>(ctx + kServed);
            uint32_t wild = 0;
            for (uint32_t at : {0x7FFF0000u, 0x0F000000u, 0xC8000000u, 0xA8000000u}) {
                if (!wild && !memory.isMapped(at)) wild = at;
            }
            r = run(fault_fn, wild);
            printf("  a wild load is a %s touching %s, and %u were raised for it\n",
                   stopReasonName(r),
                   probe.faultAddr() == wild ? "what it touched" : "SOMETHING ELSE",
                   memory.read<uint32_t>(ctx + kServed) - served_before);

            // ---- a handler that refuses
            //
            // Any reply but success is a handler that did not deal with it,
            // and the fault stands.
            memory.write<uint32_t>(ctx + kRet, 5);  // KERN_FAILURE
            r = run(fault_fn, slot);
            printf("  refused by the handler the load is a %s at the load touching %s\n",
                   stopReasonName(r),
                   probe.faultAddr() == slot && probe.stopPc() == fault_fn ? "the slot"
                                                                          : "SOMETHING ELSE");
            memory.write<uint32_t>(ctx + kRet, 0);

            // ---- mprotect, both ways
            //
            // A span the guest mapped open and closes is a guard as much as
            // one mapped closed, and opened again it is memory.
            const uint32_t span = call("_mmap", {0, 0x8000, 3, 0x1002}, {0xFFFFFFFFu, 0, 0, 0});
            const size_t closed_before = memory.closedPages();
            call("_mprotect", {span, 0x8000, 0});
            const size_t closed_shut = memory.closedPages();
            call("_mprotect", {span, 0x8000, 3});
            printf("  mprotect to none closes %zu host page(s) of an open span and "
                   "mprotect back opens %zu\n",
                   closed_shut - closed_before, closed_shut - memory.closedPages());
            memory.write<uint32_t>(span, 0x0BADC0DEu);
            r = run(fault_fn, span);
            printf("  ...which reads as memory again: %s\n",
                   r == StopReason::Returned && probe.cpu().r[0] == 0x0BADC0DEu ? "yes" : "NO");

            // ---- write access to an image's text
            //
            // Refused, as the device refused it: the segment's maximum
            // protection never had it. A guest that asks before it patches
            // itself is told no and leaves itself alone; told yes it stores
            // into pages the host keeps read-only. Read and execute, which
            // text has, is granted, a span the guest mapped itself still
            // opens for writing, and vm_protect says the same two things --
            // but for VM_PROT_COPY, which the kernel answered with a copy.
            if (const ImageSection* text = img.findSection("__TEXT", "__text")) {
                const uint32_t page = text->addr & ~0xFFFu;
                const uint32_t cell = call("___error", {});
                memory.write<int32_t>(cell, 0);
                const int32_t rwx = static_cast<int32_t>(call("_mprotect", {page, 0x1000, 7}));
                const int32_t rwx_errno = memory.read<int32_t>(cell);
                memory.write<int32_t>(cell, 0);
                const int32_t rx = static_cast<int32_t>(call("_mprotect", {page, 0x1000, 5}));
                const int32_t rx_errno = memory.read<int32_t>(cell);
                printf("  mprotect of a text page to rwx answers %d, errno %d; to r-x %d, "
                       "errno %d\n", rwx, rwx_errno, rx, rx_errno);
                memory.write<int32_t>(cell, 0);
                const int32_t own = static_cast<int32_t>(call("_mprotect", {span, 0x8000, 3}));
                printf("  ...of a span the guest mapped to rw- %d, errno %d\n", own,
                       memory.read<int32_t>(cell));
                // The task is a name nothing here reads.
                const uint32_t task = 1;
                printf("  vm_protect of the text page to rw- answers %u, with VM_PROT_COPY "
                       "%u, to r-x %u, and of the mapped span to rw- %u\n",
                       call("_vm_protect", {task, page, 0x1000, 0}, {3}),
                       call("_vm_protect", {task, page, 0x1000, 0}, {0x13}),
                       call("_vm_protect", {task, page, 0x1000, 0}, {5}),
                       call("_vm_protect", {task, span, 0x8000, 0}, {3}));
                printf("  ...and the text page is still not writable: %s\n",
                       memory.isMapped(page) && !memory.isWritable(page) ? "yes" : "NO");
            } else {
                printf("  the image has no __text to ask about\n");
            }

            // ---- the port taken away
            //
            // With nowhere to send the fault the page is open again and the
            // load reads what it read before any of this.
            call("_thread_set_exception_ports", {self, 2, 0, 0}, {0});
            r = run(fault_fn, slot);
            printf("  with the port taken away the load %s, reading %#x; %zu host "
                   "page(s) closed\n",
                   r == StopReason::Returned ? "returns" : stopReasonName(r),
                   probe.cpu().r[0], memory.closedPages());

            // ---- and the page given back while it is closed
            call("_thread_set_exception_ports", {self, 2, port, 1}, {1});
            const size_t closed_again = memory.closedPages();
            call("_munmap", {guard, kTable});
            printf("  unmapped while closed: %zu host page(s) closed before, %zu after\n",
                   closed_again, memory.closedPages());
            const uint32_t again = call("_mmap", {0, 4096, 3, 0x1002}, {0xFFFFFFFFu, 0, 0, 0});
            memory.write<uint32_t>(again, 1);
            printf("  ...and the next mapping is memory: %s\n",
                   again && again != ~0u && memory.read<uint32_t>(again) == 1 ? "yes" : "NO");
            printf("  %llu fault(s) answered by the guest's handler in all\n",
                   (unsigned long long)bridge.guardFaultsAnswered());
#if IOS32_JIT
            {
                const Jit::Stats st = jit.stats();
                printf("  the jit compiled %llu instruction(s), left %llu to the interpreter, and put %llu fault(s) "
                       "inside a block back to the record that faulted\n",
                       (unsigned long long)st.run_records, (unsigned long long)st.interpreted,
                       (unsigned long long)st.faults);
            }
#endif
            return 0;
        }

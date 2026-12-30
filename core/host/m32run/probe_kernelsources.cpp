// Part of core/host/m32run.cpp: main's probe --kernelsources.
        if (!kernel_sources_dir.empty()) {
            hdr("dispatch sources the kernel feeds");
            const uint32_t scratch = 0xC0800000u, span = 0x8000u;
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
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0xdeadbeef;
                return probe.cpu().r[0];
            };
            uint32_t next = scratch + 0x200;
            // The type is the address of its variable, bound here as binding does.
            auto type = [&](const char* named) {
                const std::string symbol = std::string("__dispatch_source_type_") + named;
                next += 16;
                bridge.noteDispatchVariable(symbol, next);
                return next;
            };
            // A handler that says it ran: a block literal that is a semaphore too,
            // whose invoke is the semaphore's post. See --sources.
            const uint32_t post = loader.trapForSymbol("_dispatch_semaphore_signal");
            auto handler = [&]() -> uint32_t {
                next += 32;
                memory.write<uint32_t>(next + 12, post);
                bridge.libc().semaphoreCreateAt(next, 0);
                return next;
            };
            auto taken = [&](uint32_t token) {
                uint32_t n = 0;
                while (bridge.libc().semaphoreTake(token)) ++n;
                return n;
            };
            auto pump = [&](double seconds) {
                using clock = std::chrono::steady_clock;
                const auto until = clock::now() + std::chrono::duration_cast<clock::duration>(
                                                      std::chrono::duration<double>(seconds));
                do {
                    bridge.pumpThreads(false, true);
                    usleep(2000);
                } while (clock::now() < until);
            };

            const uint32_t vnode = type("vnode"), proc = type("proc"), signal_ = type("signal"),
                           memory_type = type("memorypressure"), mach_send = type("mach_send"),
                           mach_recv = type("mach_recv"), read_ = type("read"), timer = type("timer"),
                           add = type("data_add"), either = type("data_or");
            memcpy(memory.host(scratch), "probe", 6);
            const uint32_t q = call("_dispatch_queue_create", {scratch, 0});

            // What is made and what is not.
            const struct {
                const char* what;
                uint32_t type, handle, mask;
            } asked[] = {
                {"vnode.noDescriptor", vnode, 0xffffffffu, 0x2},
                {"vnode.closedDescriptor", vnode, 200, 0x2},
                {"vnode.noMask", vnode, 200, 0},
                {"vnode.everyMask", vnode, 200, 0x7f},
                {"vnode.funlock", vnode, 200, 0x100},
                {"vnode.unknownMask", vnode, 200, 0x10000},
                {"proc.none", proc, 0, 0x80000000u},
                {"proc.every", proc, 99999, 0xe8000000u},
                {"proc.noMask", proc, 99999, 0},
                {"proc.unknownMask", proc, 99999, 0x1},
                {"signal.none", signal_, 0, 0},
                {"signal.user", signal_, 30, 0},
                {"signal.kill", signal_, 9, 0},
                {"signal.31", signal_, 31, 0},
                {"signal.32", signal_, 32, 0},
                {"signal.mask", signal_, 30, 1},
                {"memory.every", memory_type, 0, 0x7},
                {"memory.noMask", memory_type, 0, 0},
                {"memory.handle", memory_type, 1, 0x7},
                {"machSend.none", mach_send, 0, 0x1},
                {"machSend.noMask", mach_send, 0x1234, 0},
                {"machRecv.none", mach_recv, 0, 0},
                {"machRecv.mask", mach_recv, 0x1234, 1},
                {"read.noDescriptor", read_, 0xffffffffu, 0},
                {"read.mask", read_, 200, 1},
                {"timer.handle", timer, 5, 0},
                {"timer.mask", timer, 0, 2},
                {"timer.everyMask", timer, 0, 7},
                {"timer.unknownMask", timer, 0, 8},
                {"add.handle", add, 5, 3},
                {"add.mask", add, 0, 3},
                {"or.plain", either, 0, 0},
            };
            for (const auto& a : asked) {
                const uint32_t s = call("_dispatch_source_create", {a.type, a.handle, a.mask, q});
                if (!s) printf("  source.made.%s  none\n", a.what);
                else
                    printf("  source.made.%s  made, handle %#x mask %#x data %#x\n", a.what,
                           call("_dispatch_source_get_handle", {s}),
                           call("_dispatch_source_get_mask", {s}),
                           call("_dispatch_source_get_data", {s}));
            }

            // Prints what a source's handler was told of each thing done.
            struct Heard {
                uint32_t source, ran, cancelled;
            };
            auto listen = [&](uint32_t of, uint32_t handle, uint32_t mask, uint32_t queue) {
                Heard h{call("_dispatch_source_create", {of, handle, mask, queue}), handler(), handler()};
                call("_dispatch_source_set_event_handler", {h.source, h.ran});
                call("_dispatch_source_set_cancel_handler", {h.source, h.cancelled});
                return h;
            };
            auto step = [&](const Heard& h, const char* what, const std::function<void()>& act) {
                act();
                pump(0.08);
                if (taken(h.ran))
                    printf("  %s  %#x\n", what, call("_dispatch_source_get_data", {h.source}));
                else
                    printf("  %s  nothing\n", what);
            };
            const std::string file = kernel_sources_dir + "/a", linked = kernel_sources_dir + "/b",
                              moved = kernel_sources_dir + "/c", dir = kernel_sources_dir + "/dir",
                              outside = kernel_sources_dir + "/outside";
            auto put = [&](const std::string& at, const char* text, int flags) {
                const int fd = open(at.c_str(), flags | O_WRONLY, 0644);
                if (fd >= 0) {
                    (void)!write(fd, text, strlen(text));
                    close(fd);
                }
            };
            put(file, "one", O_CREAT);
            const int fd = open(file.c_str(), O_EVTONLY);
            const Heard f = listen(vnode, static_cast<uint32_t>(fd), 0x7f, q);
            step(f, "source.file.00-not resumed", [&] { put(file, "two", O_APPEND); });
            step(f, "source.file.01-resumed", [&] { call("_dispatch_resume", {f.source}); });
            step(f, "source.file.02-left alone", [] {});
            step(f, "source.file.03-more written", [&] { put(file, "three", O_APPEND); });
            step(f, "source.file.04-written over", [&] { put(file, "ONE", 0); });
            step(f, "source.file.07-mode", [&] { chmod(file.c_str(), 0600); });
            step(f, "source.file.08-linked", [&] { link(file.c_str(), linked.c_str()); });
            step(f, "source.file.10-moved", [&] { rename(file.c_str(), moved.c_str()); });
            step(f, "source.file.11-suspended", [&] {
                call("_dispatch_suspend", {f.source});
                put(moved, "four", O_APPEND);
            });
            step(f, "source.file.12-two things meanwhile, then resumed", [&] {
                chmod(moved.c_str(), 0644);
                call("_dispatch_resume", {f.source});
            });
            step(f, "file closed", [&] {
                close(fd);
                put(moved, "five", O_APPEND);
            });
            step(f, "source.file.15-cancelled", [&] { call("_dispatch_source_cancel", {f.source}); });
            printf("  file's cancel handler ran  %u\n", taken(f.cancelled));

            // A directory's on a global queue, whose blocks run on threads.
            mkdir(dir.c_str(), 0755);
            const int dirfd = open(dir.c_str(), O_EVTONLY);
            const Heard d = listen(vnode, static_cast<uint32_t>(dirfd), 0x2,
                                   call("_dispatch_get_global_queue", {0, 0}));
            call("_dispatch_resume", {d.source});
            step(d, "source.directory.00-file made", [&] { put(dir + "/a", "one", O_CREAT); });
            step(d, "source.directory.01-file written", [&] { put(dir + "/a", "two", O_APPEND); });
            step(d, "source.directory.02-file renamed", [&] { rename((dir + "/a").c_str(), (dir + "/b").c_str()); });
            step(d, "source.directory.06-file moved in", [&] {
                put(outside, "one", O_CREAT);
                rename(outside.c_str(), (dir + "/c").c_str());
            });
            step(d, "source.directory.07-file removed", [&] {
                unlink((dir + "/b").c_str());
                unlink((dir + "/c").c_str());
            });
            call("_dispatch_source_cancel", {d.source});
            close(dirfd);

            const Heard gone = listen(proc, 99999, 0x80000000u, q),
                        own = listen(proc, static_cast<uint32_t>(getpid()), 0xe8000000u, q);
            step(gone, "source.process.notThere", [&] { call("_dispatch_resume", {gone.source}); });
            step(own, "source.process.own", [&] { call("_dispatch_resume", {own.source}); });

            // Signals, which the guest sends itself: SIGUSR1, ignored.
            call("_signal", {30, 1});
            const Heard s = listen(signal_, 30, 0, q);
            step(s, "source.signal.00-not resumed", [&] { call("_raise", {30}); });
            step(s, "source.signal.01-resumed", [&] { call("_dispatch_resume", {s.source}); });
            step(s, "source.signal.02-raised", [&] { call("_raise", {30}); });
            step(s, "source.signal.03-killed", [&] { call("_kill", {static_cast<uint32_t>(getpid()), 30}); });
            step(s, "source.signal.04-another", [&] { call("_raise", {16}); });
            step(s, "source.signal.05-suspended, raised three times", [&] {
                call("_dispatch_suspend", {s.source});
                for (int i = 0; i < 3; ++i) call("_raise", {30});
            });
            step(s, "source.signal.06-resumed again", [&] { call("_dispatch_resume", {s.source}); });
            step(s, "source.signal.08-cancelled, raised", [&] {
                call("_dispatch_source_cancel", {s.source});
                call("_raise", {30});
            });

            const Heard m = listen(memory_type, 0, 0x6, q);
            step(m, "source.quiet.memory", [&] { call("_dispatch_resume", {m.source}); });
            call("_dispatch_source_cancel", {m.source});

            // Two merges with the handler still out are the next run's together,
            // and do not change what this one is told.
            const uint32_t held = next += 32;
            memory.write<uint32_t>(held + 12, loader.trapForSymbol("_pthread_mutex_lock"));
            const uint32_t data = call("_dispatch_source_create", {add, 0, 0, q});
            call("_pthread_mutex_lock", {held});
            call("_dispatch_source_set_event_handler", {data, held});
            call("_dispatch_resume", {data});
            call("_dispatch_source_merge_data", {data, 1});
            pump(0.05);
            const uint32_t first = call("_dispatch_source_get_data", {data});
            call("_dispatch_source_merge_data", {data, 2});
            call("_dispatch_source_merge_data", {data, 4});
            pump(0.05);
            printf("  data while its handler is out  %u then %u\n", first,
                   call("_dispatch_source_get_data", {data}));
            call("_pthread_mutex_unlock", {held});
            pump(0.05);
            call("_pthread_mutex_unlock", {held});
            pump(0.05);
            printf("  data once it has returned  %u\n", call("_dispatch_source_get_data", {data}));
            return 0;
        }

// Part of core/host/m32run.cpp: main's probes --piperead and --pipeclose.
        if (do_piperead) {
            hdr("a read of a pipe nobody has written yet");
            // A read of a pipe waits for its writer, and a guest that reads a
            // pipe of its own is waiting for another thread of the guest's.
            // Made inside the bridge, the read holds the bridge while it
            // waits and the writer cannot get in to write: so it is made with
            // the turn lent (LibcBridge::call's readStreamLent and
            // waitsForAWriter).
            //
            // Each arm makes a pipe through the bridge. The reader is a
            // thread with a context of its own, as a thread the guest
            // started has, and makes one read through dispatch, as the
            // guest's import arrives. The main context writes "go" and a
            // line feed a tenth of a second later, through dispatch too,
            // which is the call that has to get into the bridge. A watchdog
            // writes "late" at two seconds without the bridge, which is how
            // the losing arm gets out. IOS32_PIPE_READS_LENT=0 is that arm.
            auto say = [](const char* what, const std::string& value) {
                printf("  %-26s  %s\n", what, value.c_str());
            };
            {
                const char* v = getenv("IOS32_PIPE_READS_LENT");
                say("such a read lends the turn", !(v && v[0] == '0') ? "yes" : "no");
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
            auto seconds_since = [](std::chrono::steady_clock::time_point t0) {
                return std::chrono::duration<double>(std::chrono::steady_clock::now() - t0)
                    .count();
            };
            Interpreter probe(img, memory, loader);
            const uint32_t main_sp = scratch + 0x7000, reader_sp = scratch + 0x5000;
            const uint32_t fds = scratch + 0x100, mode = scratch + 0x110, line = scratch + 0x200;
            const uint32_t words = scratch + 0x300, slots = scratch + 0x400;
            memcpy(memory.host(mode), "r", 2);
            memcpy(memory.host(words), "go\n", 4);
            // The text a read left at `at`, with its line feed spelt out.
            auto text = [&](uint32_t at, uint32_t n) {
                std::string s;
                for (uint32_t i = 0; i < n; ++i) {
                    const char c = static_cast<char>(memory.read<uint8_t>(at + i));
                    if (!c) break;
                    s += c == '\n' ? std::string("\\n") : std::string(1, c);
                }
                return s;
            };
            // One arm: `read` is the reader's call, given the read end's
            // descriptor and the stream made of it, and answers what it read.
            auto arm = [&](const char* name,
                           const std::function<std::string(Interpreter&, uint32_t, uint32_t)>&
                               read) {
                memory.write<uint32_t>(fds, 0);
                memory.write<uint32_t>(fds + 4, 0);
                if (call(probe, main_sp, "_pipe", {fds}) != 0) {
                    say(name, "no pipe was made");
                    return;
                }
                const uint32_t rd = memory.read<uint32_t>(fds), wr = memory.read<uint32_t>(fds + 4);
                const uint32_t stream = call(probe, main_sp, "_fdopen", {rd, mode});
                memset(memory.host(line), 0, 0x100);
                std::atomic<int> stage{0};
                std::string got;
                std::thread reader([&] {
                    armFaultStack();
                    Interpreter mine(img, memory, loader);
                    if (!bridge.adoptGuestContext()) {
                        stage = 2;
                        return;
                    }
                    stage = 1;
                    got = read(mine, rd, stream);
                    bridge.releaseGuestContext();
                    stage = 2;
                });
                std::thread watchdog([&] {
                    const auto t0 = std::chrono::steady_clock::now();
                    while (stage.load() < 2 && seconds_since(t0) < 2.0) usleep(5000);
                    if (stage.load() < 2) (void)::write(static_cast<int>(wr), "late\n", 5);
                });
                while (stage.load() < 1) usleep(1000);
                usleep(100000);
                const auto t0 = std::chrono::steady_clock::now();
                const uint32_t wrote = call(probe, main_sp, "_write", {wr, words, 3});
                const double took = seconds_since(t0);
                while (stage.load() < 2) {
                    bridge.pumpDuringGuestWait();
                    usleep(1000);
                }
                reader.join();
                watchdog.join();
                char buf[160];
                snprintf(buf, sizeof buf, "the writer got in %s, wrote %d; read \"%s\"",
                         took < 1.0 ? "inside a second" : "after seconds",
                         static_cast<int32_t>(wrote), got.c_str());
                say(name, buf);
                call(probe, main_sp, "_fclose", {stream});
                call(probe, main_sp, "_close", {wr});
            };
            arm("a: fgets", [&](Interpreter& me, uint32_t, uint32_t stream) {
                const uint32_t r = call(me, reader_sp, "_fgets", {line, 128, stream});
                return r == line ? text(line, 128) : std::string("(null)");
            });
            arm("b: fgetc", [&](Interpreter& me, uint32_t, uint32_t stream) {
                const uint32_t c = call(me, reader_sp, "_fgetc", {stream});
                return c < 0x80 ? std::string(1, static_cast<char>(c)) : std::string("(EOF)");
            });
            arm("c: fread of three", [&](Interpreter& me, uint32_t, uint32_t stream) {
                const uint32_t n = call(me, reader_sp, "_fread", {line, 1, 3, stream});
                return std::to_string(n) + " " + text(line, n <= 16 ? n : 0);
            });
            arm("d: getline", [&](Interpreter& me, uint32_t, uint32_t stream) {
                memory.write<uint32_t>(slots, 0);
                memory.write<uint32_t>(slots + 4, 0);
                const uint32_t n = call(me, reader_sp, "_getline", {slots, slots + 4, stream});
                const uint32_t at = memory.read<uint32_t>(slots);
                return n <= 16 && at ? std::to_string(n) + " " + text(at, n)
                                     : std::string("(none)");
            });
            arm("e: read", [&](Interpreter& me, uint32_t rd, uint32_t) {
                const uint32_t n = call(me, reader_sp, "_read", {rd, line, 16});
                return n <= 16 ? std::to_string(n) + " " + text(line, n) : std::string("(failed)");
            });

            // ---- what was not to change. A stream that holds two lines
            //      answers the second from what it read ahead; a descriptor
            //      the guest made non-blocking answers an empty pipe at once.
            {
                call(probe, main_sp, "_pipe", {fds});
                const uint32_t rd = memory.read<uint32_t>(fds), wr = memory.read<uint32_t>(fds + 4);
                const uint32_t stream = call(probe, main_sp, "_fdopen", {rd, mode});
                memcpy(memory.host(words + 0x10), "one\ntwo\n", 9);
                call(probe, main_sp, "_write", {wr, words + 0x10, 8});
                std::string both;
                for (int i = 0; i < 2; ++i) {
                    memset(memory.host(line), 0, 0x100);
                    const uint32_t r = call(probe, main_sp, "_fgets", {line, 128, stream});
                    both += (i ? ", " : "") + (r == line ? text(line, 128) : std::string("(null)"));
                }
                say("f: two lines written", both);
                call(probe, main_sp, "_fclose", {stream});
                call(probe, main_sp, "_close", {wr});
            }
            {
                call(probe, main_sp, "_pipe", {fds});
                const uint32_t rd = memory.read<uint32_t>(fds), wr = memory.read<uint32_t>(fds + 4);
                call(probe, main_sp, "_fcntl", {rd, F_SETFL, O_NONBLOCK});
                const auto t0 = std::chrono::steady_clock::now();
                const uint32_t n = call(probe, main_sp, "_read", {rd, line, 16});
                const double took = seconds_since(t0);
                const uint32_t cell = call(probe, main_sp, "___error", {});
                const int e = cell >= 0x1000 && cell != 0xDEADBEEFu
                                  ? memory.read<int32_t>(cell) : -1;
                char buf[96];
                snprintf(buf, sizeof buf, "%d, %s, %s", static_cast<int32_t>(n),
                         e == EAGAIN ? "EAGAIN" : "another errno",
                         took < 0.05 ? "at once" : "after a wait");
                say("g: an empty one, O_NONBLOCK", buf);
                call(probe, main_sp, "_close", {rd});
                call(probe, main_sp, "_close", {wr});
            }
            return 0;
        }
        if (do_pipeclose) {
            hdr("a close of a descriptor a stream sits on");
            // close(2) is the kernel's: it never wrote what stdio held for a
            // stream made over the descriptor with fdopen, so those bytes
            // went with the descriptor. The bridge keeps such a stream and
            // closes it with the descriptor (LibcBridge::call's _close), and
            // fclose alone writes the buffer: to a reader that was never sent
            // it, or into a pipe with no reader, where the write raises
            // SIGPIPE in this process. So each arm makes a pipe through the
            // bridge, makes a stream of its write end, leaves "abc" in the
            // stream's buffer and closes the descriptor; the last writes a
            // pipe with no reader directly.
            auto say = [](const char* what, const std::string& value) {
                printf("  %-26s  %s\n", what, value.c_str());
                fflush(stdout);
            };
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
            Interpreter probe(img, memory, loader);
            const uint32_t sp = scratch + 0x7000;
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0xDEADBEEFu;
                return probe.cpu().r[0];
            };
            const uint32_t fds = scratch + 0x100, mode = scratch + 0x110, words = scratch + 0x200;
            memcpy(memory.host(mode), "w", 2);
            memcpy(memory.host(words), "abc", 4);
            // The pipe, and the stream over its write end with "abc" held.
            auto buffered = [&](uint32_t* rd, uint32_t* wr) -> bool {
                memory.write<uint32_t>(fds, 0);
                memory.write<uint32_t>(fds + 4, 0);
                if (call("_pipe", {fds}) != 0) return false;
                *rd = memory.read<uint32_t>(fds);
                *wr = memory.read<uint32_t>(fds + 4);
                const uint32_t stream = call("_fdopen", {*wr, mode});
                if (stream < 0x1000 || stream == 0xDEADBEEFu) return false;
                return call("_fputs", {words, stream}) == 1;
            };
            {
                uint32_t rd = 0, wr = 0;
                if (!buffered(&rd, &wr)) {
                    say("a: its reader open", "no pipe was made");
                } else {
                    const uint32_t rc = call("_close", {wr});
                    // The write end is gone, so this read answers what was
                    // written or the end of the file, and does not wait.
                    char got[16] = {};
                    const ssize_t n = ::read(static_cast<int>(rd), got, sizeof got - 1);
                    char buf[96];
                    snprintf(buf, sizeof buf, "close answered %d; the reader got %zd bytes \"%s\"",
                             static_cast<int32_t>(rc), n, n > 0 ? got : "");
                    say("a: its reader open", buf);
                    call("_close", {rd});
                }
            }
            {
                uint32_t rd = 0, wr = 0;
                if (!buffered(&rd, &wr)) {
                    say("b: its reader closed first", "no pipe was made");
                } else {
                    call("_close", {rd});
                    const uint32_t rc = call("_close", {wr});
                    char buf[64];
                    snprintf(buf, sizeof buf, "close answered %d", static_cast<int32_t>(rc));
                    say("b: its reader closed first", buf);
                }
            }
            {
                memory.write<uint32_t>(fds, 0);
                memory.write<uint32_t>(fds + 4, 0);
                if (call("_pipe", {fds}) != 0) {
                    say("c: a write with no reader", "no pipe was made");
                } else {
                    const uint32_t rd = memory.read<uint32_t>(fds), wr = memory.read<uint32_t>(fds + 4);
                    call("_close", {rd});
                    const uint32_t n = call("_write", {wr, words, 3});
                    const uint32_t cell = call("___error", {});
                    const int e = cell >= 0x1000 && cell != 0xDEADBEEFu
                                      ? memory.read<int32_t>(cell) : -1;
                    char buf[64];
                    snprintf(buf, sizeof buf, "%d, %s", static_cast<int32_t>(n),
                             e == EPIPE ? "EPIPE" : "another errno");
                    say("c: a write with no reader", buf);
                    call("_close", {wr});
                }
            }
            say("and the process", "lived");
            return 0;
        }

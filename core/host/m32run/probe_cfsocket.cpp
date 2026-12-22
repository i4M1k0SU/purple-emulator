// Part of core/host/m32run.cpp: main's probe --cfsocket.
        if (do_cfsocket) {
            hdr("a CFSocket made with no callbacks");
            // CFSocketCreate with kCFSocketNoCallBack is a descriptor with an
            // object round it: its maker connects it with
            // CFSocketConnectToAddress, asks it for the descriptor and sends
            // and receives on that with the libc calls. The bridge answered
            // NULL to every CFSocketCreate, so such a guest never connected.
            // Now that one is made (ObjCBridge::dispatchBody's
            // _CFSocketCreate): the descriptor through the libc bridge's
            // socket(), the host's socket over it, and _CFSocketInvalidate
            // closing it through the libc bridge's close().
            //
            // The peer is a listener of this process's own on 127.0.0.1, and
            // every call of the guest's goes through dispatch, as its imports
            // arrive. IOS32_CFSOCKET_PLAIN=0 is the arm that answers NULL.
            auto say = [](const char* what, const std::string& value) {
                printf("  %-26s  %s\n", what, value.c_str());
                fflush(stdout);
            };
            {
                const char* v = getenv("IOS32_CFSOCKET_PLAIN");
                say("one with no callbacks is", !(v && v[0] == '0') ? "made" : "answered NULL");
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
            Interpreter probe(img, memory, loader);
            const uint32_t sp = scratch + 0x7000;
            // Through dispatch: four words in the registers and the rest
            // where the caller's stack has them.
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4, args[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0xDEADBEEFu;
                return probe.cpu().r[0];
            };
            auto guest_errno = [&]() -> int {
                const uint32_t cell = call("___error", {});
                return cell >= 0x1000 && cell != 0xDEADBEEFu ? memory.read<int32_t>(cell) : -1;
            };
            // The listener, and what it reads of a connection it accepted:
            // the bytes, "(the end)" for a peer that closed, "(nothing)" for
            // one that said nothing in two seconds.
            const int listener = ::socket(PF_INET, SOCK_STREAM, IPPROTO_TCP);
            struct sockaddr_in here {};
            here.sin_len = sizeof here;
            here.sin_family = AF_INET;
            here.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            socklen_t here_len = sizeof here;
            if (listener < 0 ||
                ::bind(listener, reinterpret_cast<struct sockaddr*>(&here), sizeof here) != 0 ||
                ::listen(listener, 4) != 0 ||
                ::getsockname(listener, reinterpret_cast<struct sockaddr*>(&here), &here_len) != 0) {
                say("the listener", "could not be made");
                return 1;
            }
            auto readable = [](int fd) {
                struct pollfd p {};
                p.fd = fd;
                p.events = POLLIN;
                return ::poll(&p, 1, 2000) > 0;
            };
            auto peer_reads = [&](int fd, size_t n) -> std::string {
                std::string got;
                while (got.size() < n) {
                    if (!readable(fd)) return got.empty() ? "(nothing)" : got;
                    char buf[32];
                    const ssize_t m = ::read(fd, buf, std::min(sizeof buf, n - got.size()));
                    if (m <= 0) return got.empty() ? "(the end)" : got;
                    got.append(buf, static_cast<size_t>(m));
                }
                return got;
            };
            const uint32_t addr = scratch + 0x100, words = scratch + 0x200, line = scratch + 0x300;
            memcpy(memory.host(addr), &here, sizeof here);
            memcpy(memory.host(words), "ping", 4);
            memcpy(memory.host(words + 0x10), "data", 4);

            // CFSocketCreate(NULL, PF_INET, SOCK_STREAM, IPPROTO_TCP,
            //                kCFSocketNoCallBack, NULL, NULL).
            const uint32_t so = call("_CFSocketCreate",
                                     {0, PF_INET, SOCK_STREAM, IPPROTO_TCP, 0, 0, 0});
            const bool made = so != 0 && so != 0xDEADBEEFu;
            say("a: created", made ? "a socket" : so == 0 ? "NULL" : "not answered");
            if (!made) {
                for (const char* name : {"b: connected, 3 s allowed", "c: its descriptor",
                                         "d: CFSocketSendData", "e: valid",
                                         "f: a send once invalidated", "g: the host's descriptor",
                                         "i: invalidated again"})
                    say(name, "no socket");
            } else {
                char buf[160];
                // The address as a CFData, and a timeout of 3.0 in r2 and r3.
                const uint32_t name = call("_CFDataCreate", {0, addr, sizeof here});
                const uint32_t rc = call("_CFSocketConnectToAddress", {so, name, 0, 0x40080000u});
                int peer = -1;
                if (rc == 0 && readable(listener)) peer = ::accept(listener, nullptr, nullptr);
                snprintf(buf, sizeof buf, "answered %d; the listener %s", static_cast<int32_t>(rc),
                         peer >= 0 ? "accepted" : "accepted nobody");
                say("b: connected, 3 s allowed", buf);

                const uint32_t fd = call("_CFSocketGetNative", {so});
                const uint32_t sent = call("_send", {fd, words, 4, 0});
                const std::string heard = peer >= 0 ? peer_reads(peer, 4) : "(no peer)";
                if (peer >= 0) (void)::write(peer, "pong", 4);
                memset(memory.host(line), 0, 0x40);
                const uint32_t got = call("_recv", {fd, line, 16, 0});
                snprintf(buf, sizeof buf, "send %d, the peer read \"%s\"; recv %d \"%.4s\"",
                         static_cast<int32_t>(sent), heard.c_str(), static_cast<int32_t>(got),
                         got <= 16 ? reinterpret_cast<const char*>(memory.host(line)) : "");
                say("c: its descriptor", static_cast<int32_t>(fd) > 2 ? buf : "none");

                // CFSocketSendData(s, NULL, data, 2.0): the double's low word
                // in r3 and its high word on the stack.
                const uint32_t data = call("_CFDataCreate", {0, words + 0x10, 4});
                const uint32_t sd = call("_CFSocketSendData", {so, 0, data, 0, 0x40000000u});
                snprintf(buf, sizeof buf, "answered %d; the peer read \"%s\"",
                         static_cast<int32_t>(sd),
                         peer >= 0 ? peer_reads(peer, 4).c_str() : "(no peer)");
                say("d: CFSocketSendData", buf);

                const uint32_t before = call("_CFSocketIsValid", {so});
                call("_CFSocketInvalidate", {so});
                const uint32_t after = call("_CFSocketIsValid", {so});
                snprintf(buf, sizeof buf, "%u, and %u once invalidated", before, after);
                say("e: valid", buf);

                const uint32_t late = call("_send", {fd, words, 4, 0});
                const int e = guest_errno();
                snprintf(buf, sizeof buf, "%d, %s; the peer read %s", static_cast<int32_t>(late),
                         e == EBADF ? "EBADF" : "another errno",
                         peer >= 0 ? peer_reads(peer, 4).c_str() : "(no peer)");
                say("f: a send once invalidated", buf);
                say("g: the host's descriptor",
                    ::fcntl(static_cast<int>(fd), F_GETFD) < 0 && errno == EBADF ? "closed"
                                                                                 : "still open");
                // Again, and the release its maker owes: neither closes a
                // descriptor a second time.
                call("_CFSocketInvalidate", {so});
                call("_CFRelease", {so});
                call("_CFRelease", {name});
                call("_CFRelease", {data});
                say("i: invalidated again", "answered");
                if (peer >= 0) ::close(peer);
            }
            // One that asks to be called back is a run-loop source entering
            // the guest, and is NULL as it was: kCFSocketReadCallBack, with a
            // callout that is never reached.
            const uint32_t cb = call("_CFSocketCreate",
                                     {0, PF_INET, SOCK_STREAM, IPPROTO_TCP, 1, scratch + 0x400, 0});
            say("h: one with a callback", cb == 0 ? "NULL" : "not NULL");
            ::close(listener);
            say("and the process", "lived");
            return 0;
        }

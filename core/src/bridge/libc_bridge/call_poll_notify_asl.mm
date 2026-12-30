// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: socket names, poll, select and kqueue, notify, asl, ioctl and the host lookups.
    if (sym == "_getsockname" || sym == "_getpeername") {
        const uint32_t fd = a.next(), addr = a.next(), lenp = a.next();
        if (!socketFor(fd)) return fail(EBADF);
        struct sockaddr_storage ss {};
        socklen_t have = sizeof ss;
        const int got = sym == "_getsockname"
                            ? ::getsockname(static_cast<int>(fd),
                                            reinterpret_cast<struct sockaddr*>(&ss), &have)
                            : ::getpeername(static_cast<int>(fd),
                                            reinterpret_cast<struct sockaddr*>(&ss), &have);
        if (got != 0) return fail(errno);
        if (!writeSockaddr(addr, lenp, &ss, have)) return bail(sym.c_str());
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_poll") {
        const uint32_t fdsp = a.next(), count = a.next();
        const int timeout = static_cast<int32_t>(a.next());
        if (count > kSocketVectorMax) return fail(EINVAL);
        // struct pollfd is an int and two shorts either side, so the guest's
        // array is the host's -- but it is still copied, because handing the
        // kernel a guest pointer is not a thing this side does.
        range(fdsp, static_cast<uint64_t>(count) * 8);
        if (overflow) return bail("poll");
        std::vector<struct pollfd> fds(count);
        for (uint32_t i = 0; i < count; ++i) {
            const int32_t fd = memory.read<int32_t>(fdsp + i * 8);
            fds[i].fd = fd;
            fds[i].events = static_cast<short>(memory.read<uint16_t>(fdsp + i * 8 + 4));
            fds[i].revents = 0;
            // A descriptor that is not the guest's is answered the way the
            // kernel answers one that is not open at all, which is a state
            // poll's caller already reads per entry.
            if (fd >= 0 && !ownFd(static_cast<uint32_t>(fd))) fds[i].fd = -1;
        }
        // A negative timeout means "wait for ever", which is the one wait this
        // side will not make on the main thread; it becomes the same bound
        // every socket carries, as does one the guest set longer than that.
        // Off it, the wait is kept: see waitForEver. A zero is not a wait at
        // all -- it asks what is ready now -- and stays one.
        const double limit = timeout < 0    ? kSocketTimeoutSeconds
                             : timeout == 0 ? 0.0
                                            : waitLimit(timeout / 1000.0);
        // With nothing to watch this is a sleep, and a sleep here is a yield --
        // the same answer _usleep gives, for the same reason.
        if (!count) {
            yield_ = true;
            ret32(cpu, 0);
            return true;
        }
        const int ready =
            waitForEver(timeout < 0, [&](int ms) { return ::poll(fds.data(), count, ms); }, limit);
        if (ready < 0) return fail(errno);
        uint32_t answered = 0;
        for (uint32_t i = 0; i < count; ++i) {
            const int32_t fd = memory.read<int32_t>(fdsp + i * 8);
            short revents = fds[i].revents;
            if (fd >= 0 && fds[i].fd < 0) revents = POLLNVAL;
            memory.write<uint16_t>(fdsp + i * 8 + 6, static_cast<uint16_t>(revents));
            if (revents) ++answered;
        }
        ret32(cpu, answered);
        return true;
    }
    if (sym == "_select") {
        const int32_t nfds = static_cast<int32_t>(a.next());
        const uint32_t sets[3] = {a.next(), a.next(), a.next()};
        const uint32_t tp = a.next();
        // fd_set is thirty-two 32-bit words on both sides -- Darwin's
        // fds_bits is __int32_t, so a 64-bit build does not widen it -- and the
        // kernel reads and writes the words that hold a descriptor below nfds.
        constexpr uint32_t kFdSetWords = 32;
        static_assert(sizeof(fd_set) == kFdSetWords * 4);
        if (nfds < 0 || static_cast<uint32_t>(nfds) > kFdSetWords * 32)
            return fail(EINVAL);
        const uint32_t bytes = (static_cast<uint32_t>(nfds) + 31) / 32 * 4;
        fd_set asked[3] = {}, told[3] = {};
        bool any = false;
        for (int i = 0; i < 3; ++i) {
            if (!sets[i] || !bytes) continue;
            const uint8_t* src = range(sets[i], bytes);
            if (overflow) return bail("select");
            memcpy(&asked[i], src, bytes);
            for (int32_t fd = 0; fd < nfds; ++fd) {
                if (!FD_ISSET(fd, &asked[i])) continue;
                if (!ownFd(static_cast<uint32_t>(fd))) return fail(EBADF);
                any = true;
            }
        }
        // No timeval at all is "wait for ever", which becomes the bound; one
        // reading zero asks what is ready now and stays that.
        double limit = kSocketTimeoutSeconds;
        if (tp) {
            // struct timeval, guest side: two 32-bit longs.
            range(tp, 8);
            if (overflow) return bail("select");
            const double wait =
                memory.read<int32_t>(tp) + memory.read<int32_t>(tp + 4) / 1e6;
            limit = wait <= 0 ? 0.0 : waitLimit(wait);
        }
        // select with nothing to watch is a sleep, and a sleep here is a yield
        // -- the same answer _usleep gives, for the same reason.
        int ready = 0;
        if (!any) {
            yield_ = true;
        } else {
            // Of select itself, and not of poll: Darwin's poll has POLLNVAL for
            // a device and a directory, which select calls ready. A library
            // that gathers its randomness from /dev/urandom reads it only if
            // select says it may, and makes no key without.
            ready = waitForEver(
                !tp,
                [&](int ms) {
                    memcpy(told, asked, sizeof told);
                    struct timeval t {ms / 1000, ms % 1000 * 1000};
                    return ::select(nfds, &told[0], &told[1], &told[2], &t);
                },
                limit);
            if (ready < 0) return fail(errno);
            if (!ready) memset(told, 0, sizeof told);
        }
        for (int i = 0; i < 3; ++i) {
            if (!sets[i] || !bytes) continue;
            uint8_t* dst = range(sets[i], bytes);
            if (overflow) return bail("select");
            memcpy(dst, &told[i], bytes);
        }
        ret32(cpu, static_cast<uint32_t>(ready));
        return true;
    }
    // ---- kqueue, which is answered for real
    //
    // The temptation with this one is to say it failed, on the grounds that
    // nothing here could deliver an event. That is not true: the descriptors
    // the guest watches are host descriptors -- its files, its sockets, its
    // pipes are all the real thing behind a number this side handed over -- so
    // a real kqueue over them reports real readiness. What a guest told
    // "kqueue failed" does instead is fall back to polling or give up on the
    // watch entirely, and neither is better than the working call.
    //
    // Only the structs have to cross. struct kevent is twenty bytes on the
    // guest and thirty-two here, because ident, data and udata are pointer
    // width in it; struct timespec is eight against sixteen for the same
    // reason. So both are read and written field by field.
    if (sym == "_kqueue") {
        int kq = ::kqueue();
        if (kq < 0) return fail(errno);
        fds_.insert(static_cast<uint32_t>(kq));
        ret32(cpu, static_cast<uint32_t>(kq));
        return true;
    }
    if (sym == "_kevent") {
        constexpr uint32_t kGuestKevent = 20;
        const uint32_t kq = a.next();
        const uint32_t chp = a.next();
        const int32_t nch = static_cast<int32_t>(a.next());
        const uint32_t evp = a.next();
        const int32_t nev = static_cast<int32_t>(a.next());
        const uint32_t tsp = a.next();
        if (!ownFd(kq)) return fail(EBADF);
        if (nch < 0 || nev < 0 || nch > static_cast<int32_t>(kSocketVectorMax) ||
            nev > static_cast<int32_t>(kSocketVectorMax)) {
            return fail(EINVAL);
        }
        std::vector<struct kevent> changes(static_cast<size_t>(nch));
        if (nch) {
            range(chp, static_cast<uint64_t>(nch) * kGuestKevent);
            if (overflow) return bail(sym.c_str());
            for (int32_t i = 0; i < nch; ++i) {
                const uint32_t at = chp + static_cast<uint32_t>(i) * kGuestKevent;
                changes[i].ident = memory.read<uint32_t>(at);
                changes[i].filter = static_cast<int16_t>(memory.read<uint16_t>(at + 4));
                changes[i].flags = memory.read<uint16_t>(at + 6);
                changes[i].fflags = memory.read<uint32_t>(at + 8);
                changes[i].data = static_cast<int32_t>(memory.read<uint32_t>(at + 12));
                // udata is the caller's own word and travels as one: the guest
                // is handed back exactly what it put in, which is all the API
                // promises about it.
                changes[i].udata =
                    reinterpret_cast<void*>(static_cast<uintptr_t>(memory.read<uint32_t>(at + 16)));
            }
        }
        std::vector<struct kevent> events(static_cast<size_t>(nev));
        if (nev) {
            range(evp, static_cast<uint64_t>(nev) * kGuestKevent);
            if (overflow) return bail(sym.c_str());
        }
        // No timespec means "wait until something happens", which is the wait
        // this side will not make: it becomes the same bound every socket
        // carries, and the guest's own shorter wait is honoured exactly. See
        // waitLimit.
        double limit = kSocketTimeoutSeconds;
        if (tsp) {
            range(tsp, 8);
            if (overflow) return bail(sym.c_str());
            const double asked =
                memory.read<int32_t>(tsp) + memory.read<int32_t>(tsp + 4) / 1e9;
            limit = asked <= 0 ? 0.0 : waitLimit(asked);
        }
        // The changes go in with no wait at all, so that a registration is
        // never held up by the wait that follows it, and so that the host is
        // never sitting inside kevent while the guest turn is held. The wait
        // is then done on the kqueue itself -- a kqueue descriptor polls
        // readable when it has something -- which is the same lend-the-turn
        // wait every other blocking call here is made of.
        struct timespec none = {0, 0};
        int got = ::kevent(kq, changes.data(), nch, events.data(), nev, &none);
        if (got == 0 && nev > 0 && limit > 0) {
            if (waitReady(kq, POLLIN, limit) > 0)
                got = ::kevent(kq, nullptr, 0, events.data(), nev, &none);
        }
        if (got < 0) return fail(errno);
        for (int i = 0; i < got; ++i) {
            const uint32_t at = evp + static_cast<uint32_t>(i) * kGuestKevent;
            memory.write<uint32_t>(at, static_cast<uint32_t>(events[i].ident));
            memory.write<uint16_t>(at + 4, static_cast<uint16_t>(events[i].filter));
            memory.write<uint16_t>(at + 6, events[i].flags);
            memory.write<uint32_t>(at + 8, events[i].fflags);
            memory.write<uint32_t>(at + 12, static_cast<uint32_t>(events[i].data));
            memory.write<uint32_t>(
                at + 16, static_cast<uint32_t>(reinterpret_cast<uintptr_t>(events[i].udata)));
        }
        ret32(cpu, static_cast<uint32_t>(got));
        return true;
    }

    // ---- notify(3)
    //
    // The system's own, so that a guest hears what it posts itself, what its
    // CFNotificationCenter posts -- which is the host's Darwin centre, over the
    // same broker -- and what the system posts. A token is the host's, and only
    // one this guest was given is taken back.
    //
    // A block is run by the bridge, on the queue the guest named
    // (ObjCBridge::watchNotification), and so is a signal's handler: the host's
    // process is not one to be sent a signal. A port is a name nothing stands
    // behind, as every port here is, and nothing is received on it.
    if (sym.compare(0, 8, "_notify_") == 0) {
        constexpr uint32_t kNotifyReuse = 1;
        const auto text = [&](uint32_t at) { return at ? gstr(at) : std::string(); };
        const auto given = [&](uint32_t status, int token, uint32_t out) {
            if (status == NOTIFY_STATUS_OK) {
                notify_tokens_.emplace(token, -1);
                memory.write<uint32_t>(out, static_cast<uint32_t>(token));
            }
            ret32(cpu, status);
            return true;
        };
        if (sym == "_notify_post") {
            const uint32_t name = a.next();
            ret32(cpu, ::notify_post(name ? text(name).c_str() : nullptr));
            return true;
        }
        if (sym.compare(0, 17, "_notify_register_") == 0) {
            const uint32_t at = a.next();
            const std::string name = text(at);
            const char* const posted = at ? name.c_str() : nullptr;
            // What the call is handed between the name and the token: the
            // descriptor or the port and the flags, or the signal.
            const bool descriptor = sym == "_notify_register_file_descriptor",
                       port = sym == "_notify_register_mach_port",
                       by_signal = sym == "_notify_register_signal",
                       by_block = sym == "_notify_register_dispatch";
            const uint32_t where = descriptor || port || by_signal ? a.next() : 0;
            const uint32_t flags = descriptor || port ? a.next() : 0;
            const uint32_t out = a.next();
            if (!out || !range(out, 4) || ((descriptor || port) && (!where || !range(where, 4))))
                return bail(sym.c_str());
            int token = 0;
            if (descriptor) {
                int fd = static_cast<int>(memory.read<uint32_t>(where));
                if ((flags & kNotifyReuse) && !ownFd(static_cast<uint32_t>(fd))) {
                    ret32(cpu, NOTIFY_STATUS_INVALID_FILE);
                    return true;
                }
                const uint32_t status =
                    ::notify_register_file_descriptor(posted, &fd, static_cast<int>(flags), &token);
                given(status, token, out);
                if (status == NOTIFY_STATUS_OK) {
                    fds_.insert(static_cast<uint32_t>(fd));
                    notify_tokens_[token] = fd;
                    memory.write<uint32_t>(where, static_cast<uint32_t>(fd));
                }
                return true;
            }
            if (by_block || by_signal) {
                ObjCBridge::NotifyWatch watch;
                watch.told = std::make_shared<std::atomic<uint32_t>>(0);
                if (by_block) {
                    watch.queue = a.next();
                    watch.block = objc.retainGuestBlock(a.next());
                    if (!watch.block) return bail(sym.c_str());
                } else {
                    watch.signum = static_cast<int>(where);
                }
                const auto told = watch.told;
                const uint32_t status =
                    ::notify_register_dispatch(posted, &token, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                                               ^(int) {
                                                 told->fetch_add(1);
                                               });
                if (status == NOTIFY_STATUS_OK) objc.watchNotification(token, std::move(watch));
                else if (watch.block) objc.releaseGuestBlock(watch.block, "a notification refused");
                return given(status, token, out);
            }
            if (port && !(flags & kNotifyReuse)) {
                // From a range of its own, so that it cannot be one
                // mach_port_allocate issued.
                static std::atomic<uint32_t> next_port{0x100000};
                memory.write<uint32_t>(where, next_port.fetch_add(1, std::memory_order_relaxed));
            }
            return given(::notify_register_check(posted, &token), token, out);
        }
        const int token = static_cast<int>(a.next());
        const auto ours = notify_tokens_.find(token);
        if (sym == "_notify_is_valid_token") {
            ret32(cpu, ours != notify_tokens_.end() && ::notify_is_valid_token(token));
            return true;
        }
        uint32_t status = NOTIFY_STATUS_INVALID_TOKEN;
        if (ours == notify_tokens_.end()) {
        } else if (sym == "_notify_check") {
            const uint32_t changed = a.next();
            int answer = 0;
            status = ::notify_check(token, &answer);
            if (changed && range(changed, 4)) memory.write<uint32_t>(changed, static_cast<uint32_t>(answer));
        } else if (sym == "_notify_get_state") {
            const uint32_t state = a.next();
            uint64_t answer = 0;
            status = ::notify_get_state(token, &answer);
            if (state && range(state, 8)) memory.write<uint64_t>(state, answer);
        } else if (sym == "_notify_set_state") {
            const uint32_t low = a.next(), high = a.next();
            status = ::notify_set_state(token, static_cast<uint64_t>(high) << 32 | low);
        } else if (sym == "_notify_suspend") {
            status = ::notify_suspend(token);
        } else if (sym == "_notify_resume") {
            status = ::notify_resume(token);
        } else if (sym == "_notify_cancel") {
            const int fd = ours->second;
            notify_tokens_.erase(ours);
            objc.endNotification(token);
            status = ::notify_cancel(token);
            // The descriptor goes with the last token that writes to it.
            if (fd >= 0 && fcntl(fd, F_GETFD) < 0) fds_.erase(static_cast<uint32_t>(fd));
        }
        ret32(cpu, status);
        return true;
    }
    // ---- asl(3)
    //
    // A guest talking to a daemon that is not there: nothing keeps a log it
    // could read back. It is answered as working and empty rather than as
    // failing: "the log has nothing in it" is a state a device is in all the
    // time, so a caller is written to sit in it, while "the broker refused you"
    // is one it may never have met. And it is true: nothing on this host writes
    // that log -- the asl_log half is answered next door in the ObjC bridge and
    // goes nowhere.
    //
    // The reading half of asl. The writing half -- asl_log, asl_new, asl_set,
    // asl_send -- is answered in the ObjC bridge, where a zero means the line
    // was accepted and then dropped; this is what a caller does when it wants
    // the log back. The three apps that import it are three of the four that
    // import the exception ports above, which is what reads a system log:
    // something looking for what the last session said before it died.
    //
    // A query is accepted, the search finds nothing, and the walk over the
    // nothing ends immediately. asl_get on a message answers no such key,
    // which is what it answers for a message that does not carry one -- and
    // there are no messages to carry it.
    //
    // Every one of them answers zero, and zero means the right thing in each:
    // success for asl_set_query, no response for asl_search, no message for
    // asl_next and aslresponse_next, no such key for asl_get and asl_key, and
    // no messages at all for asl_count.
    if (sym.compare(0, 4, "_asl") == 0 &&
        (sym == "_asl_set_query" || sym == "_asl_search" || sym == "_asl_get" ||
         sym == "_asl_next" || sym == "_asl_count" || sym == "_asl_key" ||
         sym == "_aslresponse_next" || sym == "_aslresponse_free")) {
        ret32(cpu, 0);
        return true;
    }

    if (sym == "_ioctl") {
        const uint32_t fd = a.next(), request = a.next(), argp = a.next();
        if (!ownFd(fd)) return fail(EBADF);
        // The requests a socket is really asked, and no others: the rest
        // take a struct whose shape this side has not checked, and an ioctl
        // answered from the wrong bytes is worse than one refused.
        if (request == static_cast<uint32_t>(FIONBIO)) {
            range(argp, 4);
            if (overflow) return bail("ioctl");
            int wanted = memory.read<int32_t>(argp);
            // On a socket this is the same flag fcntl's F_SETFL carries, and
            // it is answered the same way: recorded, never taken off the host
            // descriptor. On anything else it is the host's to act on.
            if (GuestSocket* s = socketFor(fd)) {
                s->blocking = wanted == 0;
            } else if (::ioctl(static_cast<int>(fd), FIONBIO, &wanted) != 0) {
                return fail(errno);
            }
            ret32(cpu, 0);
            return true;
        }
        if (request == static_cast<uint32_t>(FIONREAD)) {
            range(argp, 4);
            if (overflow) return bail("ioctl");
            int waiting = 0;
            if (::ioctl(static_cast<int>(fd), FIONREAD, &waiting) != 0) return fail(errno);
            memory.write<int32_t>(argp, waiting);
            ret32(cpu, 0);
            return true;
        }
        // SIOCGIFCONF, as a 32-bit caller spells it: _IOWR('i', 36, struct
        // ifconf) with the struct eight bytes -- a length and a pointer to the
        // caller's buffer. The records in that buffer are an interface name
        // and a sockaddr, no pointers, the same on both sides. They are the
        // same list _getifaddrs gives, by the same rules
        // (ios32/guest_network.h): the device's nine, each its link-layer
        // record -- the sockaddr_dl of twenty bytes with the address every iOS
        // since 7 answers rather than the Mac's own -- and then the IPv4
        // addresses it carries. Refused, it raises: a guest's metrics agent
        // can read its device's MAC this way and turn the failure into an
        // NSException on every beacon.
        constexpr uint32_t kSiocGifconf32 = 0xC0086924u;
        if (request == kSiocGifconf32) {
            range(argp, 8);
            if (overflow) return bail("ioctl");
            const uint32_t cap = memory.read<uint32_t>(argp);
            const uint32_t buf = memory.read<uint32_t>(argp + 4);
            const std::vector<net::Shown> shown = net::shown(net::askHost());
            std::vector<uint8_t> out;
            // One record: the name in sixteen bytes, then the address, which
            // takes at least a struct sockaddr's sixteen.
            auto record = [&](const char* name, const uint8_t* sa, uint32_t sa_len) {
                const size_t at = out.size();
                out.resize(at + 16 + std::max<uint32_t>(sa_len, 16), 0);
                strncpy(reinterpret_cast<char*>(&out[at]), name, 15);
                memcpy(&out[at + 16], sa, sa_len);
            };
            for (uint32_t k = 0; k < net::kInterfaceCount; ++k) {
                const net::Interface& i = net::kInterfaces[k];
                const std::vector<uint8_t> dl = net::linkAddress(i);
                record(i.name, dl.data(), static_cast<uint32_t>(dl.size()));
                for (const net::Address& v4 : shown[k].inet) {
                    struct sockaddr_in in = {};
                    in.sin_len = sizeof in;
                    in.sin_family = AF_INET;
                    in.sin_addr.s_addr = v4.addr;
                    record(i.name, reinterpret_cast<const uint8_t*>(&in), sizeof in);
                }
            }
            // Whole records only, as the kernel fills it; and with no buffer,
            // how much one would need.
            uint32_t wrote = 0;
            if (buf) {
                for (size_t at = 0; at < out.size();) {
                    const uint32_t len = 16 + std::max<uint32_t>(out[at + 16], 16);
                    if (wrote + len > cap) break;
                    at += len;
                    wrote += len;
                }
                if (wrote) {
                    uint8_t* dst = range(buf, wrote);
                    if (overflow) return bail("ioctl");
                    memcpy(dst, out.data(), wrote);
                }
            } else {
                wrote = static_cast<uint32_t>(out.size());
            }
            memory.write<uint32_t>(argp, wrote);
            ret32(cpu, 0);
            return true;
        }
        // And of one interface, by its name: its address, mask, flags, MTU.
        // A game that serves a match to its network asks its own address so,
        // and offered none where it was refused.
        net::OfOne one;
        if (net::asksOfOne(request, &one)) {
            uint8_t* ifr = range(argp, 32);
            if (overflow) return bail("ioctl");
            struct sockaddr_storage own = {};
            socklen_t length = sizeof own;
            if (::getsockname(static_cast<int>(fd), reinterpret_cast<struct sockaddr*>(&own), &length) != 0)
                return fail(errno == ENOTSOCK ? ENOTTY : errno);
            const std::string name(reinterpret_cast<const char*>(ifr), strnlen(reinterpret_cast<const char*>(ifr), 16));
            const net::Told told =
                net::tellOfOne(one, name.c_str(), own.ss_family == AF_INET, net::shown(net::askHost()));
            if (told.error) return fail(told.error);
            memcpy(ifr + 16, told.bytes.data(), told.written);
            ret32(cpu, 0);
            return true;
        }
        return fail(ENOTTY);
    }
    // The byte-order helpers, which a compiler of this era usually inlines as
    // a rev16 and only leaves as a call when the argument is not constant.
    // Both worlds are little-endian, so all four are the same swap.
    if (sym == "_htons" || sym == "_ntohs") {
        // Unqualified, because both of these are macros over a byte-swap
        // builtin on this platform rather than functions to reach into a
        // namespace for.
        const uint16_t v = static_cast<uint16_t>(a.next());
        ret32(cpu, htons(v));
        return true;
    }
    if (sym == "_htonl" || sym == "_ntohl") {
        const uint32_t v = a.next();
        ret32(cpu, htonl(v));
        return true;
    }

    // ---- the resolver
    //
    // struct addrinfo is the first shape in this family that is genuinely not
    // the same on both sides: three of its members are pointers, four bytes
    // here against eight, so the chain has to be built in guest memory rather
    // than pointed at. That is what _getifaddrs above does for the interface
    // list, and this follows it exactly -- including remembering every block
    // that went into the chain, so freeaddrinfo gives back what was allocated
    // rather than walking links the guest is free to have moved.
    if (sym == "_getaddrinfo") {
        const std::string node = gstr(a.next());
        const uint32_t servp = a.next();
        const std::string service = gstr(servp);
        const uint32_t hintsp = a.next(), res = a.next();
        // Cleared first, so that a caller which frees the result whatever
        // happened is freeing nothing rather than walking what its stack held.
        // And with nowhere to put an answer there is no question to ask, which
        // is worth saying before the resolver is kept waiting for one.
        if (!res) return failWith(EFAULT, EAI_SYSTEM);
        range(res, 4);
        if (overflow) return bail("getaddrinfo");
        memory.write<uint32_t>(res, 0);
        // struct addrinfo, 32-bit: five words, then the canonical name, the
        // address and the next link. Darwin puts ai_canonname before ai_addr,
        // which is the order this reads and writes; the other order is glibc's.
        constexpr uint32_t kAddrInfo = 32;
        struct addrinfo hints {};
        const struct addrinfo* hintp = nullptr;
        if (hintsp) {
            range(hintsp, kAddrInfo);
            if (overflow) return bail("getaddrinfo");
            hints.ai_flags = memory.read<int32_t>(hintsp);
            hints.ai_family = memory.read<int32_t>(hintsp + 4);
            hints.ai_socktype = memory.read<int32_t>(hintsp + 8);
            hints.ai_protocol = memory.read<int32_t>(hintsp + 12);
            hintp = &hints;
        }
        // The resolver blocks on the network, so it blocks the same way every
        // socket call here does: outside both halves of the guest.
        const double asked_at = netWatchOn() ? CFAbsoluteTimeGetCurrent() : 0.0;
        const ObjCBridge::LentTurn lent = objc.lendGuestTurn();
        struct addrinfo* head = nullptr;
        const int rc = ::getaddrinfo(node.empty() ? nullptr : node.c_str(),
                                     service.empty() ? nullptr : service.c_str(),
                                     hintp, &head);
        objc.regainGuestTurn(lent);
        yield_ = true;
        // IOS32_NETWATCH: the node and the service as the guest gave them,
        // and the resolver's own words or the first addresses it answered.
        if (netWatchOn()) {
            std::string answer;
            if (rc != 0) {
                answer = std::string(::gai_strerror(rc)) + " (" + std::to_string(rc) + ")";
            } else {
                int listed = 0;
                for (const struct addrinfo* it = head; it; it = it->ai_next) {
                    if (++listed > 4) {
                        answer += ", ...";
                        break;
                    }
                    answer += (answer.empty() ? "" : ", ") + netPeer(it->ai_addr);
                }
                if (answer.empty()) answer = "no addresses";
            }
            netWatchSay("getaddrinfo",
                        (node.empty() ? "(no node)" : node) + " service " +
                            (service.empty() ? "(none)" : service),
                        answer, CFAbsoluteTimeGetCurrent() - asked_at);
        }
        if (rc != 0 || !head) {
            if (head) ::freeaddrinfo(head);
            ret32(cpu, rc != 0 ? static_cast<uint32_t>(rc) : EAI_NONAME);
            return true;
        }
        std::vector<uint32_t> blocks;
        uint32_t first = 0, tail = 0, crossable = 0;
        for (const struct addrinfo* it = head; it; it = it->ai_next) {
            // Only the two families whose sockaddr this side knows the shape
            // of. An answer of some other family reaching the guest is a
            // sockaddr it would read as an AF_INET one.
            if (it->ai_family != AF_INET && it->ai_family != AF_INET6) continue;
            ++crossable;
            const uint32_t link = heap_.alloc(kAddrInfo);
            if (!link) break;
            blocks.push_back(link);
            uint32_t sa = 0;
            if (it->ai_addr && it->ai_addrlen) {
                sa = heap_.alloc(it->ai_addrlen);
                if (sa) {
                    blocks.push_back(sa);
                    memory.writeBytes(sa, it->ai_addr, it->ai_addrlen);
                }
            }
            uint32_t canon = 0;
            if (it->ai_canonname) {
                const uint32_t n = static_cast<uint32_t>(strlen(it->ai_canonname));
                canon = heap_.alloc(n + 1);
                if (canon) {
                    blocks.push_back(canon);
                    if (n) memory.writeBytes(canon, it->ai_canonname, n);
                    memory.write<uint8_t>(canon + n, 0);
                }
            }
            memory.write<int32_t>(link, it->ai_flags);
            memory.write<int32_t>(link + 4, it->ai_family);
            memory.write<int32_t>(link + 8, it->ai_socktype);
            memory.write<int32_t>(link + 12, it->ai_protocol);
            memory.write<uint32_t>(link + 16, sa ? it->ai_addrlen : 0);
            memory.write<uint32_t>(link + 20, canon);
            memory.write<uint32_t>(link + 24, sa);
            memory.write<uint32_t>(link + 28, 0);
            if (tail) memory.write<uint32_t>(tail + 28, link);
            else first = link;
            tail = link;
        }
        ::freeaddrinfo(head);
        if (!first) {
            for (uint32_t b : blocks) heap_.free(b);
            // Two different failures, and a caller that prints gai_strerror
            // deserves the right one: nothing of a family that could cross,
            // against a guest heap with no room to put it in.
            ret32(cpu, crossable ? EAI_MEMORY : EAI_FAMILY);
            return true;
        }
        addrinfo_lists_[first] = std::move(blocks);
        memory.write<uint32_t>(res, first);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_freeaddrinfo") {
        auto it = addrinfo_lists_.find(a.next());
        if (it == addrinfo_lists_.end()) return true;
        for (uint32_t b : it->second) heap_.free(b);
        addrinfo_lists_.erase(it);
        return true;
    }
    if (sym == "_gai_strerror") {
        const std::string answer = ::gai_strerror(static_cast<int32_t>(a.next()));
        auto& cell = string_cells_[answer];
        if (!cell) {
            cell = heap_.alloc(static_cast<uint32_t>(answer.size()) + 1);
            if (cell) {
                memory.writeBytes(cell, answer.data(), answer.size());
                memory.write<uint8_t>(cell + static_cast<uint32_t>(answer.size()), 0);
            }
        }
        ret32(cpu, cell);
        return true;
    }
    if (sym == "___h_errno") {
        if (!h_errno_cell_) h_errno_cell_ = heap_.alloc(4);
        ret32(cpu, h_errno_cell_);
        return true;
    }
    // The walk over the hosts file: sethostent rewinds it, endhostent closes
    // it, and each gethostent below answers its next line.
    if (sym == "_sethostent" || sym == "_endhostent") {
        if (sym == "_sethostent") ::sethostent(static_cast<int32_t>(a.next()));
        else ::endhostent();
        return true;
    }
    if (sym == "_gethostbyname" || sym == "_gethostbyname2" ||
        sym == "_gethostbyaddr" || sym == "_gethostent") {
        // struct hostent, 32-bit: the name, two NULL-terminated vectors of
        // pointers and the two ints between them. Twenty bytes against the
        // host's thirty-two, with four of the five members at an offset of
        // their own and both vectors made of a narrower pointer.
        //
        // The real one answers out of storage it owns and the next call
        // overwrites, and a caller that keeps the pointer across two calls is
        // reading the second answer -- so the blocks behind this are freed and
        // built again each time, which is the same promise kept the same way.
        constexpr uint32_t kHostEnt = 20;
        struct hostent* found = nullptr;
        std::string name;
        int family = AF_INET;
        if (sym == "_gethostent") {
            // The next entry of the host's own table, which on a device was
            // /etc/hosts and is here: no name is asked of anything, so there
            // is nothing to wait for and no turn to lend. Null at the end,
            // with h_errno as the host left it.
            found = ::gethostent();
        } else if (sym == "_gethostbyaddr") {
            const uint32_t addr = a.next(), len = a.next();
            family = static_cast<int32_t>(a.next());
            const uint8_t* p = range(addr, len);
            if (overflow) return bail("gethostbyaddr");
            const ObjCBridge::LentTurn lent = objc.lendGuestTurn();
            found = ::gethostbyaddr(p, len, family);
            objc.regainGuestTurn(lent);
        } else {
            name = gstr(a.next());
            if (sym == "_gethostbyname2") family = static_cast<int32_t>(a.next());
            const double asked_at = netWatchOn() ? CFAbsoluteTimeGetCurrent() : 0.0;
            const ObjCBridge::LentTurn lent = objc.lendGuestTurn();
            found = ::gethostbyname2(name.c_str(), family);
            objc.regainGuestTurn(lent);
            // IOS32_NETWATCH: the older resolver's question, the same way.
            if (netWatchOn()) {
                std::string answer = found ? "" : std::string(::hstrerror(h_errno));
                char text[INET6_ADDRSTRLEN] = "";
                for (char** at = found ? found->h_addr_list : nullptr;
                     at && *at && at - found->h_addr_list < 4; ++at) {
                    if (!inet_ntop(found->h_addrtype, *at, text, sizeof text)) continue;
                    answer += (answer.empty() ? "" : ", ") + std::string(text);
                }
                netWatchSay("gethostbyname", name, answer.empty() ? "no addresses" : answer,
                            CFAbsoluteTimeGetCurrent() - asked_at);
            }
        }
        yield_ = true;
        for (uint32_t b : hostent_blocks_) heap_.free(b);
        hostent_blocks_.clear();
        if (!h_errno_cell_) h_errno_cell_ = heap_.alloc(4);
        if (h_errno_cell_) memory.write<int32_t>(h_errno_cell_, found ? 0 : h_errno);
        if (!found) {
            ret32(cpu, 0);
            return true;
        }
        auto store = [&](const void* bytes, uint32_t n) -> uint32_t {
            const uint32_t g = heap_.alloc(n);
            if (!g) return 0;
            hostent_blocks_.push_back(g);
            memory.writeBytes(g, bytes, n);
            return g;
        };
        auto pointerVector = [&](char** src, uint32_t width) -> uint32_t {
            uint32_t n = 0;
            while (src && src[n]) ++n;
            const uint32_t g = heap_.alloc((n + 1) * 4);
            if (!g) return 0;
            hostent_blocks_.push_back(g);
            for (uint32_t i = 0; i < n; ++i) {
                const uint32_t len = width ? width
                                           : static_cast<uint32_t>(strlen(src[i])) + 1;
                memory.write<uint32_t>(g + i * 4, store(src[i], len));
            }
            memory.write<uint32_t>(g + n * 4, 0);
            return g;
        };
        if (!hostent_cell_) hostent_cell_ = heap_.alloc(kHostEnt);
        if (!hostent_cell_) {
            ret32(cpu, 0);
            return true;
        }
        const uint32_t h_name =
            found->h_name ? store(found->h_name, static_cast<uint32_t>(strlen(found->h_name)) + 1)
                          : 0;
        // The alias vector holds strings and the address vector holds fixed
        // h_length blobs, which is why one of them is measured and the other
        // is told how wide its entries are.
        const uint32_t h_aliases = pointerVector(found->h_aliases, 0);
        const uint32_t h_addr_list =
            pointerVector(found->h_addr_list, static_cast<uint32_t>(found->h_length));
        memory.write<uint32_t>(hostent_cell_, h_name);
        memory.write<uint32_t>(hostent_cell_ + 4, h_aliases);
        memory.write<int32_t>(hostent_cell_ + 8, found->h_addrtype);
        memory.write<int32_t>(hostent_cell_ + 12, found->h_length);
        memory.write<uint32_t>(hostent_cell_ + 16, h_addr_list);
        ret32(cpu, hostent_cell_);
        return true;
    }
    // The other direction, and the only resolver call with two output buffers.
    // Both are filled at full width here first and copied over afterwards: the
    // resolver is not being handed a guest pointer, and a guest buffer too
    // small for the answer has to be told so rather than given a name cut in
    // half, which is what a caller comparing it against one it stored would
    // otherwise never notice.
    if (sym == "_getnameinfo") {
        const uint32_t addr = a.next(), addrlen = a.next();
        const uint32_t hostp = a.next(), hostlen = a.next();
        const uint32_t servp = a.next(), servlen = a.next();
        const int flags = static_cast<int32_t>(a.next());
        struct sockaddr_storage ss {};
        if (!readSockaddr(addr, addrlen, &ss)) {
            if (overflow) return bail("getnameinfo");
            ret32(cpu, EAI_FAIL);
            return true;
        }
        char host[NI_MAXHOST] = {}, serv[NI_MAXSERV] = {};
        const ObjCBridge::LentTurn lent = objc.lendGuestTurn();
        const int rc = ::getnameinfo(reinterpret_cast<struct sockaddr*>(&ss),
                                     static_cast<socklen_t>(addrlen),
                                     hostp ? host : nullptr,
                                     hostp ? sizeof host : 0,
                                     servp ? serv : nullptr,
                                     servp ? sizeof serv : 0, flags);
        objc.regainGuestTurn(lent);
        yield_ = true;
        if (rc != 0) {
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        auto copyOut = [&](uint32_t dst, uint32_t cap, const char* text) -> bool {
            if (!dst || !cap) return true;
            const size_t n = strlen(text);
            if (n + 1 > cap) return false;
            uint8_t* p = range(dst, n + 1);
            if (overflow) return false;
            memcpy(p, text, n + 1);
            return true;
        };
        if (!copyOut(hostp, hostlen, host) || !copyOut(servp, servlen, serv)) {
            if (overflow) return bail("getnameinfo");
            ret32(cpu, EAI_OVERFLOW);
            return true;
        }
        ret32(cpu, 0);
        return true;
    }

    // ---- file descriptors
    //
    // The same files as the streams above, opened the other way round: a
    // runtime that loads its own assemblies works in descriptors, not FILE*.
    // Which numbers these act on is `ownFd`, above with the sockets.
    if (sym == "_open") {
        std::string path = gstr(a.next());
        if (std::string sys; guestSystemPath(path, &sys)) path = sys;
        int flags = static_cast<int32_t>(a.next());
        const int mode = static_cast<int32_t>(a.next());
        // A lock taken with the open waits for whoever holds it, and here the
        // wait is inside the bridge: the holder, another guest thread, cannot
        // make a trap to finish with the file and let it go. Parse's
        // PFMultiProcessFileLock opens its lock file O_EXLOCK from two threads
        // at once, and the second open held the launch for good. Tried without
        // waiting instead, with the turn given up between tries, which is a
        // wait the holder can end.
        int fd = -1;
        if ((flags & (O_EXLOCK | O_SHLOCK)) && !(flags & O_NONBLOCK)) {
            for (;;) {
                fd = ::open(path.c_str(), flags | O_NONBLOCK, mode);
                if (fd >= 0 || (errno != EWOULDBLOCK && errno != EAGAIN) || objc.waitIsCutShort())
                    break;
                objc.yieldGuestTurn(0.01);
            }
            if (fd >= 0) ::fcntl(fd, F_SETFL, ::fcntl(fd, F_GETFL) & ~O_NONBLOCK);
        } else {
            fd = ::open(path.c_str(), flags, mode);
        }
        // A refusal already speaks through failWith; this is the other half,
        // and the half that can matter more -- a relative path that
        // opens is a relative path resolved against a working directory
        // somebody else set, and there is no way to tell from a failure log
        // that it succeeded.
        // The failure's errno is kept before the line is said: NSLog sets its
        // own, and with the watch on the guest was told 0 -- a watch that
        // changed what it watched.
        const int failed_with = errno;
        if (errnoWatchOn()) {
            NSLog(@"ios32: open(\"%s\", %#x) -> %s", path.c_str(), flags,
                  fd < 0 ? "FAILED" : "ok");
        }
        if (fd < 0) return fail(failed_with);
        fds_.insert(static_cast<uint32_t>(fd));
        ret32(cpu, static_cast<uint32_t>(fd));
        return true;
    }
    // The same open, relative to a directory the guest already has open --
    // which is what a runtime that walks a bundle uses so that the path it
    // holds does not have to be re-formed at every level. AT_FDCWD is the
    // common case and is passed straight through, because that is open().
    //
    // Any other descriptor has to be one of this guest's, for the reason
    // read and write check: the numbers this process holds are mostly UIKit's,
    // and openat under one of those would be resolving the guest's path inside
    // a directory belonging to the launcher. A guest's libswiftDarwin imports
    // it.
    if (sym == "_openat") {
        uint32_t dirfd = a.next();
        std::string path = gstr(a.next());
        if (std::string folded; (static_cast<int32_t>(dirfd) == AT_FDCWD || path[0] == '/') &&
                                guestHomeFoldedPath(path, &folded))
            path = folded;
        int flags = static_cast<int32_t>(a.next());
        int mode = static_cast<int32_t>(a.next());
        if (static_cast<int32_t>(dirfd) != AT_FDCWD && !ownFd(dirfd)) {
            return fail(EBADF);
        }
        int fd = ::openat(static_cast<int32_t>(dirfd), path.c_str(), flags, mode);
        if (fd < 0) return fail(errno);
        fds_.insert(static_cast<uint32_t>(fd));
        ret32(cpu, static_cast<uint32_t>(fd));
        return true;
    }
    if (sym == "_close") {
        uint32_t fd = a.next();
        if (!ownFd(fd)) return fail(EBADF);
        if (fd <= 2) { ret32(cpu, 0); return true; }
        // One lent by the object that opened it is forgotten, not closed: the
        // object closes it when it goes, and closing it here too would close
        // whatever the number had been given to by then.
        if (!fds_.count(fd) && lent_.count(fd)) {
            lent_.erase(fd);
            ret32(cpu, 0);
            return true;
        }
        // What this side knew about the descriptor as a socket goes with it,
        // or the next socket the kernel hands this number back for inherits a
        // predecessor's timeouts and its idea of who is blocking.
        sockets_.erase(fd);
        // A stream fdopen'd over this descriptor is dropped with it, and the
        // stream is closed rather than abandoned so stdio's own buffer goes
        // too. Left in files_ it would still answer fileno with this number
        // after the number had been given back, and closeOpenFiles would
        // fclose it at session end -- closing whatever the host had since
        // handed the number to. A guest that imports fdopen can reach this, and
        // this process holds over a hundred descriptors of UIKit's while a
        // guest runs.
        for (FILE*& f : files_) {
            if (!f || ::fileno(f) != static_cast<int>(fd)) continue;
            // What the stream still held is thrown away first: close(2) is
            // the kernel's and never wrote stdio's buffer, so on the device
            // those bytes were lost with the descriptor. fclose alone would
            // write them -- to a reader that was never sent them, or, into a
            // pipe whose reader has gone, as a write that raises SIGPIPE in
            // this process.
            ::fpurge(f);
            ::fclose(f);
            f = nullptr;
            fds_.erase(fd);
            ret32(cpu, 0);
            return true;
        }
        fds_.erase(fd);
        ret32(cpu, static_cast<uint32_t>(::close(static_cast<int>(fd))));
        return true;
    }
    if (sym == "_read" || sym == "_write") {
        uint32_t fd = a.next(), buf = a.next(), count = a.next();
        uint8_t* p = range(buf, count);
        if (overflow) return bail(sym.c_str());
        if (!ownFd(fd)) return fail(EBADF);
        const bool reading = sym == "_read";
        ssize_t moved;
        if (GuestSocket* s = socketFor(fd)) {
            // A socket reached as a plain descriptor, which is how a guest
            // that wrapped one in a stream abstraction reaches it. It is
            // O_NONBLOCK underneath whatever the guest believes, so it gets
            // the same wait recv and send get rather than an EAGAIN on a
            // descriptor the guest never put in that mode.
            moved = blockingRetry(*s, fd, reading ? POLLIN : POLLOUT, 0, [&] {
                return reading ? ::read(static_cast<int>(fd), p, count)
                               : ::write(static_cast<int>(fd), p, count);
            });
        } else {
            // A pipe or a terminal read while it is empty waits for whoever
            // writes it, which for a pipe of the guest's own is another
            // thread of the guest's: waited for with the turn lent, as a
            // stream's read of one is. See waitsForAWriter.
            if (reading && count && waitsForAWriter(static_cast<int>(fd))) {
                const ObjCBridge::LentTurn lent = objc.lendGuestTurn();
                const bool there = inputArrived(static_cast<int>(fd));
                objc.regainGuestTurn(lent);
                yield_ = true;
                if (!there) return fail(EINTR);
            }
            moved = reading ? ::read(static_cast<int>(fd), p, count)
                            : ::write(static_cast<int>(fd), p, count);
        }
        if (moved < 0) return fail(errno);
        ret32(cpu, static_cast<uint32_t>(moved));
        return true;
    }
    if (sym == "_lseek") {
        // off_t is eight bytes even here, so the offset arrives in a register
        // pair starting on an even register and the answer goes back the same
        // way -- which is what next64 and ret64 are for.
        uint32_t fd = a.next();
        int64_t offset = static_cast<int64_t>(a.next64());
        int whence = static_cast<int32_t>(a.next());
        if (!ownFd(fd)) return fail(EBADF);
        off_t at = ::lseek(static_cast<int>(fd), offset, whence);
        if (at < 0) return fail(errno);
        ret64(cpu, static_cast<uint64_t>(at));
        return true;
    }
    if (sym == "_access") {
        std::string path = gstr(a.next());
        if (std::string sys; guestSystemPath(path, &sys)) path = sys;
        if (::access(path.c_str(), static_cast<int32_t>(a.next())) != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_fcntl") {
        uint32_t fd = a.next();
        int command = static_cast<int32_t>(a.next());
        int argument = static_cast<int32_t>(a.next());
        if (!ownFd(fd)) return fail(EBADF);
        // O_NONBLOCK on a socket is this side's, not the guest's: every socket
        // is non-blocking underneath so that the wait can be put somewhere it
        // can be given up. So the flag is answered out of what the guest
        // believes and is never taken off the host descriptor -- a guest that
        // cleared it and then read would otherwise sit in the kernel holding
        // the guest turn, which is the whole thing this family avoids.
        if (GuestSocket* s = socketFor(fd)) {
            if (command == F_GETFL) {
                int got = ::fcntl(static_cast<int>(fd), F_GETFL, 0);
                if (got < 0) return fail(errno);
                got = s->blocking ? (got & ~O_NONBLOCK) : (got | O_NONBLOCK);
                ret32(cpu, static_cast<uint32_t>(got));
                return true;
            }
            if (command == F_SETFL) {
                s->blocking = (argument & O_NONBLOCK) == 0;
                if (::fcntl(static_cast<int>(fd), F_SETFL, argument | O_NONBLOCK) < 0)
                    return fail(errno);
                ret32(cpu, 0);
                return true;
            }
        }
        // The commands whose argument is a pointer: a lock description, a
        // preallocation, a read-ahead hint, a path buffer. That pointer is the
        // guest's, so the struct is copied across rather than handed to the
        // kernel -- and each is laid out alike at both widths, off_t being
        // eight bytes on both and nothing in them a pointer or a long. They
        // used to be refused with EINVAL: a guest's Win32 layer asks F_GETLK of
        // every file it opens and F_GETPATH of its caches, and its runtime
        // cache ends the launch on the refusal.
        const uint32_t ptr = static_cast<uint32_t>(argument);
        const int host_fd = static_cast<int>(fd);
        switch (command) {
            case F_GETLK:
            case F_SETLK:
            case F_SETLKW: {
                struct flock lock;
                static_assert(sizeof lock == 24, "struct flock is the guest's layout");
                if (!range(ptr, sizeof lock)) return fail(EFAULT);
                memcpy(&lock, memory.host(ptr), sizeof lock);
                if (command == F_SETLKW) {
                    // A lock that waits, waited for outside the bridge -- as
                    // flock's is. Within this process a record lock never
                    // conflicts with itself, so a wait is another process's.
                    for (;;) {
                        if (::fcntl(host_fd, F_SETLK, &lock) == 0) break;
                        if ((errno != EAGAIN && errno != EACCES) || objc.waitIsCutShort())
                            return fail(errno);
                        objc.yieldGuestTurn(0.01);
                    }
                } else if (::fcntl(host_fd, command, &lock) < 0) {
                    return fail(errno);
                }
                if (command == F_GETLK) memcpy(memory.host(ptr), &lock, sizeof lock);
                ret32(cpu, 0);
                return true;
            }
            case F_PREALLOCATE: {
                fstore_t store;
                static_assert(sizeof store == 32, "fstore_t is the guest's layout");
                if (!range(ptr, sizeof store)) return fail(EFAULT);
                memcpy(&store, memory.host(ptr), sizeof store);
                if (::fcntl(host_fd, F_PREALLOCATE, &store) < 0) return fail(errno);
                memcpy(memory.host(ptr), &store, sizeof store);  // fst_bytesalloc
                ret32(cpu, 0);
                return true;
            }
            case F_RDADVISE: {
                // {off_t ra_offset; int ra_count;}: twelve bytes that matter,
                // whatever the padding after them.
                struct radvisory advice {};
                if (!range(ptr, 12)) return fail(EFAULT);
                memcpy(&advice.ra_offset, memory.host(ptr), 8);
                memcpy(&advice.ra_count, memory.host(ptr + 8), 4);
                if (::fcntl(host_fd, F_RDADVISE, &advice) < 0) return fail(errno);
                ret32(cpu, 0);
                return true;
            }
            case F_GETPATH: {
                // Into the caller's MAXPATHLEN, said the way the guest names
                // its own files -- see realpath.
                char path[MAXPATHLEN];
                if (::fcntl(host_fd, F_GETPATH, path) < 0) return fail(errno);
                const std::string seen = objc.guestViewOfRealPath(path);
                if (!range(ptr, seen.size() + 1)) return fail(EFAULT);
                memory.writeBytes(ptr, seen.c_str(), seen.size() + 1);
                ret32(cpu, 0);
                return true;
            }
            case F_DUPFD:
            case F_DUPFD_CLOEXEC: {
                const int got = ::fcntl(host_fd, command, argument);
                if (got < 0) return fail(errno);
                fds_.insert(static_cast<uint32_t>(got));
                ret32(cpu, static_cast<uint32_t>(got));
                return true;
            }
            // And the ones whose argument is a number.
            case F_GETFD:
            case F_SETFD:
            case F_GETFL:
            case F_SETFL:
            case F_NOCACHE:
            case F_FULLFSYNC:
            case F_RDAHEAD:
            case F_SETNOSIGPIPE:
            case F_GETNOSIGPIPE:
                break;
            default:
                return fail(EINVAL);
        }
        int got = ::fcntl(host_fd, command, argument);
        if (got < 0) return fail(errno);
        ret32(cpu, static_cast<uint32_t>(got));
        return true;
    }
    }  // and on into case 197

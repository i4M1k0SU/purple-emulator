// Part of core/host/m32run.cpp: main's probe --netnames.
        // The network interfaces by name and by number, asked as the device
        // probe asks them on a phone (tools/devprobe/cases/net_ifname.m),
        // call for call, through the traps and the whole dispatch a guest's
        // import goes through: if_nametoindex of the case's names,
        // if_indextoname of 0 to 20, if_nameindex, getifaddrs, the route
        // table's interface list (CTL_NET, AF_ROUTE, NET_RT_IFLIST) of en0's
        // number and of 0, and SIOCGIFCONF. Each answer is printed as the
        // case's own line, after "NETNAME " --
        //
        //   NETNAME {"case":"net.ifname.if_nametoindex.en0","kind":"device","value":{...},"ok":true}
        //
        // -- between a meta line that says it is a run of the two net.ifname
        // cases alone and its {"done": N}, so that the lines with the prefix
        // taken off are a devprobe.jsonl that tools/devprobe/compare.py lays
        // beside the device's run of `devprobe://?only=net.ifname`.
        //
        // Nothing of the owner's is said, as the case says nothing of it: a
        // hardware address by its length and by which of three it is, the
        // addresses of the other families by their family and number alone.
        // The two lists of names, this one and the case's, are to be the
        // same (tests/checks/probes_libc.py holds them so).
        if (do_netnames && use_bridge) {
            hdr("the network interfaces, as a guest asks for them");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0740000u;
            constexpr uint32_t kScratch = 0x10000;
            std::string perr;
            if (!memory.mapRange(scratch, kScratch, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, kScratch);
            const uint32_t stack_top = scratch + 0xF000;
            const uint32_t text = scratch + 0x100;    // a name asked for
            const uint32_t fence = scratch + 0x200;   // 96 bytes; the slot 16 in
            const uint32_t outp = scratch + 0x300;    // getifaddrs's list
            const uint32_t lenp = scratch + 0x304;    // sysctl's length
            const uint32_t mib = scratch + 0x310;     // six ints
            const uint32_t ifc = scratch + 0x340;     // struct ifconf: ifc_len, ifc_buf
            const uint32_t one = scratch + 0x348;     // ...with room for one
            const uint32_t small = scratch + 0x380;   // one ifreq, 32 bytes
            const uint32_t room = scratch + 0x1000;   // 8192 bytes of ifreqs
            constexpr uint32_t kRoom = 8192;
            std::string stopped;
            auto callAt = [&](uint32_t addr, const std::vector<uint32_t>& args) -> uint32_t {
                probe.cpu().sp() = stack_top;
                std::vector<uint32_t> regs(args.begin(),
                                           args.begin() + std::min<size_t>(4, args.size()));
                for (size_t i = 4; i < args.size(); ++i)
                    memory.write<uint32_t>(stack_top + static_cast<uint32_t>(i - 4) * 4, args[i]);
                stopped.clear();
                StopReason r = probe.call(addr, regs, 4000000000ull);
                while (r == StopReason::ImportTrap) {
                    const uint32_t idx = probe.stopImport();
                    BridgeResult br = bridge.dispatch(probe, idx);
                    if (!br.handled) {
                        stopped = (idx < loader.imports().size() ? loader.imports()[idx].symbol
                                                                 : std::string("?")) +
                                  ": " + br.error;
                        printf("  stopped: %s\n", stopped.c_str());
                        return 0;
                    }
                    r = probe.run(4000000000ull);
                }
                if (r != StopReason::Returned) {
                    stopped = stopReasonName(r);
                    printf("  stopped: %s\n", stopped.c_str());
                }
                return probe.cpu().r[0];
            };
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                return callAt(loader.trapForSymbol(sym), args);
            };
            auto errnoCell = [&]() { return call("___error", {}); };
            auto clearErrno = [&]() {
                if (const uint32_t c = errnoCell()) memory.write<uint32_t>(c, 0);
            };
            auto guestErrno = [&]() -> int32_t {
                const uint32_t c = errnoCell();
                return c ? static_cast<int32_t>(memory.read<uint32_t>(c)) : -1;
            };
            // The case's JSON, as runner.m writes it.
            auto jint = [](long long v) { return std::to_string(v); };
            auto jbool = [](bool v) { return std::string(v ? "true" : "false"); };
            auto jstr = [](const std::string& s) {
                std::string out = "\"";
                for (unsigned char ch : s) {
                    if (ch == '"' || ch == '\\') {
                        out += '\\';
                        out += static_cast<char>(ch);
                    } else if (ch < 0x20) {
                        char b[8];
                        snprintf(b, sizeof b, "\\u%04x", ch);
                        out += b;
                    } else {
                        out += static_cast<char>(ch);
                    }
                }
                return out + "\"";
            };
            auto jhex32 = [](uint32_t v) {
                char b[16];
                snprintf(b, sizeof b, "\"0x%08x\"", v);
                return std::string(b);
            };
            auto hex = [&](uint32_t at, uint32_t n) {
                std::string out;
                char b[3];
                for (uint32_t i = 0; i < n; ++i) {
                    snprintf(b, sizeof b, "%02x", memory.read<uint8_t>(at + i));
                    out += b;
                }
                return out;
            };
            auto cstrAt = [&](uint32_t at, uint32_t cap) {
                if (!at) return std::string();
                const char* p = reinterpret_cast<const char*>(memory.host(at));
                return std::string(p, strnlen(p, cap));
            };
            auto put = [&](uint32_t at, const std::string& s) {
                memcpy(memory.host(at), s.c_str(), s.size() + 1);
                return at;
            };
            size_t lines = 0;
            auto line = [&](const std::string& name, bool ok, const std::string& value,
                            const std::string& bytes = std::string()) {
                ++lines;
                printf("NETNAME {\"case\":%s,\"kind\":\"device\",\"value\":%s%s,\"ok\":%s}\n",
                       jstr(name).c_str(), value.c_str(),
                       bytes.empty() ? "" : (",\"bytes\":" + jstr(bytes)).c_str(), jbool(ok).c_str());
            };
            // addressKind and linkJSON in net_ifname.m.
            auto addressKind = [&](uint32_t at, uint32_t len) {
                if (!len) return jstr("none");
                bool zero = true;
                for (uint32_t i = 0; i < len; ++i) zero = zero && memory.read<uint8_t>(at + i) == 0;
                if (zero) return jstr("zero");
                static const uint8_t constant[6] = {0x02, 0, 0, 0, 0, 0};
                if (len == 6 && memcmp(memory.host(at), constant, 6) == 0)
                    return jstr("02:00:00:00:00:00");
                return jstr("other");
            };
            auto linkJSON = [&](uint32_t s) {
                const uint32_t nlen = memory.read<uint8_t>(s + 5), alen = memory.read<uint8_t>(s + 6);
                return "{\"len\":" + jint(memory.read<uint8_t>(s)) +
                       ",\"family\":" + jint(memory.read<uint8_t>(s + 1)) +
                       ",\"index\":" + jint(memory.read<uint16_t>(s + 2)) +
                       ",\"type\":" + jint(memory.read<uint8_t>(s + 4)) + ",\"nlen\":" + jint(nlen) +
                       ",\"alen\":" + jint(alen) + ",\"slen\":" + jint(memory.read<uint8_t>(s + 7)) +
                       ",\"name\":" + jstr(cstrAt(s + 8, nlen < 16 ? nlen : 16)) +
                       ",\"address\":" + addressKind(s + 8 + nlen, alen) + "}";
            };
            auto nameOf = [](const char* what, const std::string& name) {
                return std::string("net.ifname.") + what + "." + (name.empty() ? "empty" : name);
            };

            printf("NETNAME {\"meta\":\"devprobe\",\"format\":3,\"bundle\":\"jp.i4m1k0su.devprobe\","
                   "\"runs\":\"cases\",\"sdk\":\"9.0\",\"system\":\"ios32 m32run --netnames\","
                   "\"machine\":\"m32run\",\"only\":\"net.ifname\","
                   "\"entries\":[\"net_ifname_index\",\"net_ifname_lists\"],\"passedOver\":0}\n");

            // net_ifname_index.
            static const char* const kInterfaceNames[] = {
                "lo0",    "en0",   "en1",   "en2",  "pdp_ip0", "pdp_ip1", "pdp_ip2", "pdp_ip3", "pdp_ip4",
                "ap1",    "awdl0", "utun0", "gif0", "stf0",    "ipsec0",  "bridge0", "nosuch0", "",
            };
            for (const char* name : kInterfaceNames) {
                put(text, name);
                clearErrno();
                const uint32_t index = call("_if_nametoindex", {text});
                const int32_t e = guestErrno();
                line(nameOf("if_nametoindex", name), index != 0,
                     "{\"index\":" + jint(index) + ",\"errno\":" + jint(e) + "}");
            }
            for (uint32_t index = 0; index <= 20; ++index) {
                memset(memory.host(fence), 0xA5, 96);
                const uint32_t slot = fence + 16;
                clearErrno();
                const uint32_t r = call("_if_indextoname", {index, slot});
                const int32_t e = guestErrno();
                const std::string said = r == slot ? "buffer" : r ? "other" : "null";
                line("net.ifname.if_indextoname." + std::to_string(index), r != 0,
                     "{\"returned\":" + jstr(said) + ",\"name\":" +
                         (r == slot ? jstr(cstrAt(slot, 64)) : std::string("null")) + ",\"errno\":" + jint(e) + "}",
                     hex(slot - 4, 4) + " " + hex(slot, 16) + " " + hex(slot + 16, 4));
            }

            // net_ifname_lists: if_nameindex.
            {
                clearErrno();
                const uint32_t list = call("_if_nameindex", {});
                const int32_t e = guestErrno();
                std::string pairs;
                size_t count = 0;
                for (uint32_t p = list; p && memory.read<uint32_t>(p); p += 8) {
                    pairs += std::string(count ? "," : "") + "[" + jint(memory.read<uint32_t>(p)) + "," +
                             jstr(cstrAt(memory.read<uint32_t>(p + 4), 64)) + "]";
                    ++count;
                }
                if (list) call("_if_freenameindex", {list});
                line("net.ifname.if_nameindex", list != 0,
                     "{\"count\":" + jint(static_cast<long long>(count)) + ",\"list\":[" + pairs +
                         "],\"errno\":" + jint(list ? 0 : e) + "}");
            }

            // getifaddrs: struct ifaddrs at a 32-bit process's width -- next,
            // name, flags, addr, netmask, dstaddr, data.
            {
                memory.write<uint32_t>(outp, 0);
                clearErrno();
                const int32_t r = static_cast<int32_t>(call("_getifaddrs", {outp}));
                const int32_t e = guestErrno();
                const uint32_t all = memory.read<uint32_t>(outp);
                std::vector<std::string> order;
                size_t entries = 0;
                for (uint32_t a = all; a; a = memory.read<uint32_t>(a)) {
                    ++entries;
                    const std::string name = cstrAt(memory.read<uint32_t>(a + 4), 64);
                    if (std::find(order.begin(), order.end(), name) == order.end()) order.push_back(name);
                    if (entries > 4096) break;
                }
                std::string names;
                for (const std::string& n : order) names += std::string(names.empty() ? "" : ",") + jstr(n);
                line("net.ifname.getifaddrs", r == 0,
                     "{\"returned\":" + jint(r) + ",\"errno\":" + jint(r ? e : 0) +
                         ",\"entries\":" + jint(static_cast<long long>(entries)) + ",\"order\":[" + names + "]}");
                for (const std::string& n : order) {
                    unsigned inet = 0, inet6 = 0, link = 0, other = 0, none = 0;
                    uint32_t flags = 0;
                    bool flagged = false;
                    std::string linkSaid = "null";
                    size_t walked = 0;
                    for (uint32_t a = all; a && walked++ <= 4096; a = memory.read<uint32_t>(a)) {
                        if (cstrAt(memory.read<uint32_t>(a + 4), 64) != n) continue;
                        if (!flagged) {
                            flags = memory.read<uint32_t>(a + 8);
                            flagged = true;
                        }
                        const uint32_t addr = memory.read<uint32_t>(a + 12);
                        if (!addr) {
                            ++none;
                            continue;
                        }
                        switch (memory.read<uint8_t>(addr + 1)) {
                            case 2: ++inet; break;     // AF_INET
                            case 30: ++inet6; break;   // AF_INET6
                            case 18: {                 // AF_LINK
                                if (link++) break;
                                const uint32_t d = memory.read<uint32_t>(a + 24);
                                // struct if_data: ifi_type, ifi_typelen,
                                // ifi_physical, ifi_addrlen, ifi_hdrlen, ...,
                                // ifi_mtu at 8.
                                linkSaid = "{\"sockaddr\":" + linkJSON(addr) +
                                           ",\"flags\":" + jhex32(memory.read<uint32_t>(a + 8)) + ",\"data\":" +
                                           (d ? "{\"type\":" + jint(memory.read<uint8_t>(d)) +
                                                    ",\"addrlen\":" + jint(memory.read<uint8_t>(d + 3)) +
                                                    ",\"hdrlen\":" + jint(memory.read<uint8_t>(d + 4)) +
                                                    ",\"mtu\":" + jint(memory.read<uint32_t>(d + 8)) + "}"
                                              : std::string("null")) +
                                           "}";
                                break;
                            }
                            default: ++other; break;
                        }
                    }
                    line(nameOf("getifaddrs", n), true,
                         "{\"inet\":" + jint(inet) + ",\"inet6\":" + jint(inet6) + ",\"link\":" + jint(link) +
                             ",\"other\":" + jint(other) + ",\"noAddress\":" + jint(none) +
                             ",\"flags\":" + jhex32(flags) + ",\"linkEntry\":" + linkSaid + "}");
                }
                if (all) call("_freeifaddrs", {all});
            }

            // The route table's interface list: if_msghdr is 112 bytes at a
            // 32-bit process's width -- msglen, version, type, addrs, flags,
            // index, and if_data from 16 -- and the sockaddr_dl follows it.
            put(text, "en0");
            const uint32_t en0 = call("_if_nametoindex", {text});
            const uint32_t asked[2] = {en0, 0};
            for (int k = 0; k < 2; ++k) {
                const uint32_t m[6] = {4 /* CTL_NET */, 17 /* AF_ROUTE */, 0, 18 /* AF_LINK */,
                                       3 /* NET_RT_IFLIST */, asked[k]};
                for (int i = 0; i < 6; ++i) memory.write<uint32_t>(mib + 4 * i, m[i]);
                memory.write<uint32_t>(lenp, 0);
                clearErrno();
                const int32_t sizeReturned = static_cast<int32_t>(call("_sysctl", {mib, 6, 0, lenp, 0, 0}));
                const int32_t sizeErrno = guestErrno();
                const uint32_t said = memory.read<uint32_t>(lenp);
                const uint32_t buf = said ? call("_malloc", {said}) : 0;
                clearErrno();
                const int32_t returned =
                    buf ? static_cast<int32_t>(call("_sysctl", {mib, 6, buf, lenp, 0, 0})) : -1;
                const int32_t e = guestErrno();
                const uint32_t length = buf && returned == 0 ? memory.read<uint32_t>(lenp) : 0;
                unsigned messages = 0, ifinfo = 0, newaddr = 0, others = 0;
                std::string interfaces;
                constexpr uint32_t kIfMsghdr = 112;
                for (uint32_t at = 0; at + kIfMsghdr <= length;) {
                    const uint32_t p = buf + at;
                    const uint32_t msglen = memory.read<uint16_t>(p);
                    if (!msglen) break;
                    ++messages;
                    const uint8_t type = memory.read<uint8_t>(p + 3);
                    if (type == 0xe) {  // RTM_IFINFO
                        ++ifinfo;
                        const bool whole = at + kIfMsghdr + 8 <= length;
                        interfaces += std::string(interfaces.empty() ? "" : ",") +
                                      "{\"msglen\":" + jint(msglen) + ",\"version\":" +
                                      jint(memory.read<uint8_t>(p + 2)) +
                                      ",\"addrs\":" + jhex32(memory.read<uint32_t>(p + 4)) +
                                      ",\"flags\":" + jhex32(memory.read<uint32_t>(p + 8)) +
                                      ",\"index\":" + jint(memory.read<uint16_t>(p + 12)) +
                                      ",\"sockaddr\":" + (whole ? linkJSON(p + kIfMsghdr) : std::string("null")) +
                                      "}";
                    } else if (type == 0xc) {  // RTM_NEWADDR
                        ++newaddr;
                    } else {
                        ++others;
                    }
                    at += msglen;
                }
                if (buf) call("_free", {buf});
                line(k == 0 ? "net.ifname.sysctl.NET_RT_IFLIST.en0" : "net.ifname.sysctl.NET_RT_IFLIST.0",
                     returned == 0 && ifinfo > 0,
                     "{\"index\":" + jint(asked[k]) + ",\"sizeReturned\":" + jint(sizeReturned) +
                         ",\"sizeErrno\":" + jint(sizeReturned ? sizeErrno : 0) + ",\"sizeSaid\":" + jint(said) +
                         ",\"returned\":" + jint(returned) + ",\"errno\":" + jint(returned ? e : 0) +
                         ",\"length\":" + jint(length) + ",\"ifMsghdr\":" + jint(kIfMsghdr) +
                         ",\"messages\":" + jint(messages) + ",\"ifinfo\":" + jint(ifinfo) +
                         ",\"newaddr\":" + jint(newaddr) + ",\"others\":" + jint(others) +
                         ",\"interfaces\":[" + interfaces + "]}");
            }

            // SIOCGIFCONF, as a 32-bit caller spells it: _IOWR('i', 36,
            // struct ifconf) of eight bytes. An ifreq is 32 bytes: the name,
            // then the address, at least a sockaddr's 16.
            {
                clearErrno();
                const int32_t s = static_cast<int32_t>(call("_socket", {2 /* AF_INET */, 2 /* SOCK_DGRAM */, 0}));
                const int32_t socketErrno = guestErrno();
                memset(memory.host(room), 0xA5, kRoom);
                memory.write<uint32_t>(ifc, kRoom);
                memory.write<uint32_t>(ifc + 4, room);
                clearErrno();
                const int32_t returned =
                    s >= 0 ? static_cast<int32_t>(call("_ioctl", {static_cast<uint32_t>(s), 0xC0086924u, ifc}))
                           : -1;
                const int32_t e = guestErrno();
                const int32_t length = returned == 0 ? static_cast<int32_t>(memory.read<uint32_t>(ifc)) : 0;
                std::string entries;
                for (int32_t at = 0; at + 16 + 2 <= length;) {
                    const uint32_t q = room + static_cast<uint32_t>(at);
                    const uint32_t salen = memory.read<uint8_t>(q + 16);
                    entries += std::string(entries.empty() ? "" : ",") + "[" + jstr(cstrAt(q, 16)) + "," +
                               jint(memory.read<uint8_t>(q + 17)) + "," + jint(salen) + "]";
                    at += 16 + static_cast<int32_t>(salen > 16 ? salen : 16);
                }
                memory.write<uint32_t>(one, 32);
                memory.write<uint32_t>(one + 4, small);
                clearErrno();
                const int32_t oneReturned =
                    s >= 0 ? static_cast<int32_t>(call("_ioctl", {static_cast<uint32_t>(s), 0xC0086924u, one}))
                           : -1;
                const int32_t oneErrno = guestErrno();
                if (s >= 0) call("_close", {static_cast<uint32_t>(s)});
                line("net.ifname.ioctl.SIOCGIFCONF", returned == 0,
                     "{\"socket\":" + jbool(s >= 0) + ",\"socketErrno\":" + jint(s >= 0 ? 0 : socketErrno) +
                         ",\"returned\":" + jint(returned) + ",\"errno\":" + jint(returned ? e : 0) +
                         ",\"length\":" + jint(length) + ",\"ifreq\":32,\"entries\":[" + entries +
                         "],\"roomForOne\":{\"returned\":" + jint(oneReturned) +
                         ",\"errno\":" + jint(oneReturned ? oneErrno : 0) + ",\"length\":" +
                         jint(oneReturned == 0 ? static_cast<int32_t>(memory.read<uint32_t>(one)) : 0) + "}}");
            }
            printf("NETNAME {\"done\":%zu}\n", lines);

            // Not the case's: an interface's number going back to a socket,
            // which is the host's. A guest binds a datagram socket to an
            // interface by its number (IP_BOUND_IF) and reads it back; the
            // host's socket is to be bound to the host interface that carries
            // the guest's (ios32/guest_network.h, hostIndexOf), and the guest
            // to read its own number. en0 and lo0 by if_nametoindex, 0 to
            // unbind, and 12, which the device has not. One line each:
            //
            //   NETBOUND {"asked":7,"set":0,"errno":0,"host":11,"want":11,"read":7}
            {
                const std::vector<ios32::net::HostInterface> host = ios32::net::askHost(::if_nametoindex);
                const int32_t s = static_cast<int32_t>(call("_socket", {2 /* AF_INET */, 2 /* SOCK_DGRAM */, 0}));
                put(text, "en0");
                const uint32_t en0Index = call("_if_nametoindex", {text});
                put(text, "lo0");
                const uint32_t lo0Index = call("_if_nametoindex", {text});
                for (const uint32_t asked : {en0Index, lo0Index, 0u, 12u}) {
                    if (s < 0) break;
                    memory.write<uint32_t>(mib, asked);
                    clearErrno();
                    const int32_t set = static_cast<int32_t>(
                        call("_setsockopt", {static_cast<uint32_t>(s), 0 /* IPPROTO_IP */, 25 /* IP_BOUND_IF */, mib, 4}));
                    const int32_t setErrno = set ? guestErrno() : 0;
                    int hostValue = -1;
                    socklen_t hostLen = sizeof hostValue;
                    ::getsockopt(s, IPPROTO_IP, 25 /* IP_BOUND_IF */, &hostValue, &hostLen);
                    memory.write<uint32_t>(mib + 4, 0xFFFFFFFFu);
                    memory.write<uint32_t>(lenp, 4);
                    const int32_t got = static_cast<int32_t>(
                        call("_getsockopt", {static_cast<uint32_t>(s), 0, 25, mib + 4, lenp}));
                    printf("NETBOUND {\"asked\":%u,\"set\":%d,\"errno\":%d,\"host\":%d,\"want\":%u,"
                           "\"got\":%d,\"read\":%u}\n",
                           asked, set, setErrno, hostValue, ios32::net::hostIndexOf(asked, host), got,
                           memory.read<uint32_t>(mib + 4));
                }
                if (s >= 0) call("_close", {static_cast<uint32_t>(s)});
            }
        }

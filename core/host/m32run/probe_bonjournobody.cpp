// Part of core/host/m32run.cpp: main's probe --bonjour-nobody.
        if (do_bonjournobody) {
            hdr("a guest's Bonjour search for a type the launcher does not list");
            // Begun and finding nobody, as an iPhone 5 says where nobody
            // offers the type, by each of the three ways a guest has. No
            // search of this probe's is put on the network: the types it asks
            // for are none the list has, and those are never asked of the
            // system.
            //
            //   told(browser, flags, found, error, info):
            //       info[1] = error->error; info[0] += 1;
            static const uint32_t kCode[] = {0xe59dc000, 0xe5933004, 0xe58c3004, 0xe59c3000,
                                             0xe2833001, 0xe58c3000, 0xe12fff1e};
            const uint32_t scratch = 0xB6000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            memcpy(memory.host(scratch), kCode, sizeof kCode);
            noteCodeCopiedOutOfAnImage(scratch, sizeof kCode);
            const uint32_t info = scratch + 0x1000, context = scratch + 0x1100, error = scratch + 0x1200,
                           type = scratch + 0x1300, query = scratch + 0x1400;
            setListedBonjourTypes({"_probe._udp", "_Mixed._tcp"});
            for (const char* t : {"_ios32probe._tcp.", "_probe._udp.", "_PROBE._udp", "_mixed._tcp", "http"})
                printf("  finds nobody %s: %d\n", t, bonjourSearchFindsNobody(t));

            Interpreter probe(img, memory, loader);
            const uint32_t stack_top = scratch + 0x10000 - 256;
            auto call = [&](const char* sym, std::initializer_list<uint32_t> args) -> uint32_t {
                probe.cpu().sp() = stack_top;
                uint32_t i = 0;
                for (uint32_t v : args) {
                    if (i < 4) probe.cpu().r[i] = v;
                    else memory.write<uint32_t>(stack_top + 4 * (i - 4), v);
                    ++i;
                }
                probe.cpu().lr() = 0;
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (!trap || idx == UINT32_MAX) return ~0u;
                probe.cpu().pc() = trap;
                return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : ~0u;
            };
            const auto turn = [] { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false); };
            const uint32_t wanted = bridge.handleFor((void*)CFSTR("_ios32probe._tcp.")),
                           local = bridge.handleFor((void*)CFSTR("local."));

            // ---- NSNetServiceBrowser, with a delegate that writes down what it is told.
            static std::string said;
            using Send = id (*)(id, SEL, ...);
            Class listener = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32ProbeBrowserDelegate", 0);
            class_addMethod(listener, sel_registerName("netServiceBrowserWillSearch:"),
                            (IMP) + [](id, SEL, id) { said += " will-search"; }, "v@:@");
            class_addMethod(listener, sel_registerName("netServiceBrowserDidStopSearch:"),
                            (IMP) + [](id, SEL, id) { said += " stopped"; }, "v@:@");
            class_addMethod(listener, sel_registerName("netServiceBrowser:didNotSearch:"),
                            (IMP) + [](id, SEL, id, id why) {
                                CFNumberRef code = (CFNumberRef)CFDictionaryGetValue(
                                    (CFDictionaryRef)why, CFSTR("NSNetServicesErrorCode"));
                                int n = 0;
                                if (code) CFNumberGetValue(code, kCFNumberIntType, &n);
                                said += " did-not-search" + std::to_string(n);
                            }, "v@:@@");
            objc_registerClassPair(listener);
            const id delegate = class_createInstance(listener, 0);
            const id browser = ((id (*)(id, SEL))objc_msgSend)(
                class_createInstance(objc_getClass("NSNetServiceBrowser"), 0), sel_registerName("init"));
            ((void (*)(id, SEL, id))objc_msgSend)(browser, sel_registerName("setDelegate:"), delegate);
            const uint32_t browser_at = bridge.handleFor((void*)browser);
            const uint32_t search = bridge.guestSelector("searchForServicesOfType:inDomain:"),
                           stop = bridge.guestSelector("stop");
            const auto told = [&](const char* when) {
                printf("  NSNetServiceBrowser, %s:%s\n", when, said.empty() ? " nothing" : said.c_str());
                said.clear();
            };
            call("_objc_msgSend", {browser_at, search, wanted, local});
            told("as it is asked");
            turn();
            told("later");
            call("_objc_msgSend", {browser_at, search, wanted, local});
            told("asked again");
            call("_objc_msgSend", {browser_at, stop});
            told("as it is stopped");
            turn();
            told("after the stop");
            call("_objc_msgSend", {browser_at, search, wanted, local});
            told("and searching once more");

            // ---- CFNetServiceBrowser, on the main run loop.
            memory.write<uint32_t>(context + 4, info);
            const auto heard = [&](const char* when, uint32_t answered) {
                printf("  CFNetServiceBrowser, %s: %d, error %d, told %u of %d\n", when, static_cast<int>(answered),
                       memory.read<int32_t>(error + 4), memory.read<uint32_t>(info), memory.read<int32_t>(info + 4));
                memory.write<uint32_t>(error + 4, 0);
                memory.write<uint32_t>(info, 0);
            };
            const uint32_t cf = call("_CFNetServiceBrowserCreate", {0, scratch, context});
            call("_CFNetServiceBrowserScheduleWithRunLoop",
                 {cf, bridge.handleFor((void*)CFRunLoopGetMain()), bridge.handleFor((void*)kCFRunLoopDefaultMode)});
            uint32_t answered = call("_CFNetServiceBrowserSearchForServices", {cf, local, wanted, error});
            turn();
            heard("searching", answered);
            heard("asked again", call("_CFNetServiceBrowserSearchForServices", {cf, local, wanted, error}));
            heard("asked for domains", call("_CFNetServiceBrowserSearchForDomains", {cf, 0, error}));
            memory.write<uint32_t>(error, 7);
            memory.write<uint32_t>(error + 4, 42);
            answered = call("_CFNetServiceBrowserStopSearch", {cf, error});
            heard("as it is stopped", answered);
            turn();
            heard("after the stop", 0);
            call("_CFNetServiceBrowserInvalidate", {cf});

            // ---- DNSServiceBrowse.
            memcpy(memory.host(type), "_ios32probe._tcp", 17);
            answered = call("_DNSServiceBrowse", {query, 0, 0, type, 0, scratch, info});
            const uint32_t ref = memory.read<uint32_t>(query);
            const int fd = static_cast<int>(call("_DNSServiceRefSockFD", {ref}));
            struct pollfd one = {fd, POLLIN, 0};
            const int ready = fd >= 0 ? poll(&one, 1, 50) : -1;
            call("_DNSServiceRefDeallocate", {ref});
            printf("  DNSServiceBrowse: %d, a socket %d, %d to read, closed %d\n", static_cast<int>(answered), fd >= 0,
                   ready, fcntl(fd, F_GETFD) < 0);
            return 0;
        }

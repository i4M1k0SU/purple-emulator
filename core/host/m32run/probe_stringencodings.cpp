// Part of core/host/m32run.cpp: main's probe --stringencodings.
        if (do_stringencodings) {
            hdr("the encodings a string converts, as a list the guest can read");
            // +[NSString availableStringEncodings] answers the address of a
            // list the framework keeps, which the guest walks to its zero.
            // Sent as the guest sends it, through objc_msgSend, to NSString
            // and to a class under it, twice; and CoreFoundation's list of its
            // own encodings, which is ended by the invalid one, beside it.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0690000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            auto call = [&](const char* sym, uint32_t r0, uint32_t r1) -> uint32_t {
                auto& cpu = probe.cpu();
                for (uint32_t& r : cpu.r) r = 0;
                cpu.r[0] = r0;
                cpu.r[1] = r1;
                cpu.sp() = scratch + 0x7000;
                cpu.lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX) return 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                return br.handled ? cpu.r[0] : 0;
            };
            // The list at `at`, read as the guest reads it: how many words
            // before `end`, and whether `a` and `b` are among them.
            auto list = [&](const char* what, uint32_t at, uint32_t end, uint32_t a, uint32_t b) {
                std::string out;
                if (!at) {
                    out = "nothing";
                } else if (!memory.isMapped(at)) {
                    out = "an address that is not mapped";
                } else {
                    const uint64_t stop = memory.regionEnd(at);
                    uint32_t n = 0;
                    bool has_a = false, has_b = false, ended = false;
                    for (uint64_t here = at; here + 4 <= stop; here += 4, ++n) {
                        const uint32_t v = memory.read<uint32_t>(static_cast<uint32_t>(here));
                        if (v == end) {
                            ended = true;
                            break;
                        }
                        has_a = has_a || v == a;
                        has_b = has_b || v == b;
                    }
                    char one[96];
                    snprintf(one, sizeof one, "%s, %s; %s %#x; %s %#x",
                             ended ? "ended" : "+not ended", n > 8 ? "more than eight" : "+few",
                             has_a ? "has" : "+lacks", a, has_b ? "has" : "+lacks", b);
                    out = one;
                }
                printf("  %-34s  %s\n", what, out.c_str());
            };
            const uint32_t sel = bridge.guestSelector("availableStringEncodings");
            const uint32_t string = bridge.handleFor((void*)objc_getClass("NSString"));
            const uint32_t mutable_string =
                bridge.handleFor((void*)objc_getClass("NSMutableString"));
            const uint32_t first = call("_objc_msgSend", string, sel);
            // NSUTF8StringEncoding and NSASCIIStringEncoding.
            list("NSString's", first, 0, 4, 1);
            const uint32_t second = call("_objc_msgSend", string, sel);
            printf("  %-34s  %s\n", "asked again, the same list",
                   first && first == second ? "yes" : "no");
            const uint32_t under = call("_objc_msgSend", mutable_string, sel);
            list("a class under it", under, 0, 4, 1);
            // kCFStringEncodingUTF8 and kCFStringEncodingMacRoman.
            if (loader.importIndexForTrap(
                    loader.trapForSymbol("_CFStringGetListOfAvailableEncodings")) != UINT32_MAX)
                list("CoreFoundation's", call("_CFStringGetListOfAvailableEncodings", 0, 0),
                     0xFFFFFFFFu, 0x08000100u, 0);
            else
                printf("  %-34s  %s\n", "CoreFoundation's", "not imported by this image");
            return 0;
        }

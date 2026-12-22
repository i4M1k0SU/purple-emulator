// Part of core/host/m32run.cpp: main's probe --widecstring.
        if (do_widecstring) {
            hdr("a C string of sixteen or thirty-two bits a character");
            // -cStringUsingEncoding: is declared `const char*` whatever the
            // encoding, and a string in UTF-16 has a zero in its second byte.
            // Each case is sent as the guest sends it, through objc_msgSend,
            // and says what the guest can read at the address it was handed:
            // the characters up to the first unit that is all zero, as text.
            //
            // -getCString:maxLength:encoding: writes into a buffer of the
            // guest's, which is the guest's memory itself and needs no copy:
            // it is asked for the same string and the characters it wrote are
            // read. What ends them is CF's business -- one zero byte whatever
            // the encoding, then as now -- and is not read.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0680000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t send = loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            if (send == UINT32_MAX) {
                printf("  this image imports no objc_msgSend\n");
                return 1;
            }
            const uint32_t sp = scratch + 0x7000;
            // The units at `at` as text, big or little end first, up to the
            // first that is zero; "+" for anything that is not ASCII.
            auto units = [&](uint32_t at, uint32_t unit, bool big, uint32_t most = UINT32_MAX) {
                std::string out;
                if (!at) return std::string("nothing");
                if (!memory.isMapped(at)) return std::string("an address that is not mapped");
                const uint64_t end = memory.regionEnd(at);
                for (uint32_t i = 0; i < most; ++i) {
                    const uint64_t here = static_cast<uint64_t>(at) + i * unit;
                    if (here + unit > end) return out + " +no end";
                    uint32_t v = 0;
                    for (uint32_t b = 0; b < unit; ++b) {
                        const uint32_t byte = memory.host(static_cast<uint32_t>(here))[b];
                        v |= byte << (big ? 8 * (unit - 1 - b) : 8 * b);
                    }
                    if (!v) break;
                    if (v < 0x20 || v > 0x7e) out += "+";
                    else out += static_cast<char>(v);
                }
                return "\"" + out + "\"";
            };
            auto cstring = [&](const char* what, void* string, uint32_t encoding, uint32_t unit,
                               bool big) -> uint32_t {
                auto& cpu = probe.cpu();
                for (uint32_t& r : cpu.r) r = 0;
                cpu.r[0] = bridge.handleFor(string);
                cpu.r[1] = bridge.guestSelector("cStringUsingEncoding:");
                cpu.r[2] = encoding;
                cpu.sp() = sp;
                cpu.lr() = 0;
                BridgeResult br = bridge.dispatch(probe, send);
                const uint32_t at = cpu.r[0];
                const std::string out =
                    br.handled ? units(at, unit, big) : "declined: " + br.error;
                printf("  %-34s  %s\n", what, out.c_str());
                return br.handled ? at : 0;
            };
            auto filled = [&](const char* what, void* string, uint32_t encoding, uint32_t unit) {
                const uint32_t buf = scratch + 0x400;
                memset(memory.host(buf), 0xEE, 0x100);
                memory.host(buf)[0xFF] = 0;
                auto& cpu = probe.cpu();
                for (uint32_t& r : cpu.r) r = 0;
                cpu.r[0] = bridge.handleFor(string);
                cpu.r[1] = bridge.guestSelector("getCString:maxLength:encoding:");
                cpu.r[2] = buf;
                cpu.r[3] = 0x80;
                cpu.sp() = sp;
                memory.write<uint32_t>(sp, encoding);
                cpu.lr() = 0;
                BridgeResult br = bridge.dispatch(probe, send);
                const std::string out = !br.handled ? "declined: " + br.error
                                        : (cpu.r[0] & 0xFF) ? units(buf, unit, false, 9)
                                                            : std::string("NO");
                printf("  %-34s  %s\n", what, out.c_str());
            };
            constexpr uint32_t kASCII = 1, kUTF8 = 4, kUnicode = 10;
            constexpr uint32_t kUTF16BE = 0x90000100u, kUTF16LE = 0x94000100u;
            constexpr uint32_t kUTF32 = 0x8c000100u, kUTF32BE = 0x98000100u,
                               kUTF32LE = 0x9c000100u;
            // One on the heap, so that no case is a tagged pointer's own.
            void* name = (void*)CFStringCreateMutableCopy(nullptr, 0, CFSTR("some_text"));
            void* empty = (void*)CFStringCreateMutableCopy(nullptr, 0, CFSTR(""));
            cstring("in UTF-8", name, kUTF8, 1, false);
            cstring("in ASCII", name, kASCII, 1, false);
            const uint32_t first = cstring("in NSUnicodeStringEncoding", name, kUnicode, 2, false);
            cstring("in UTF-16, little end first", name, kUTF16LE, 2, false);
            cstring("in UTF-16, big end first", name, kUTF16BE, 2, true);
            cstring("in UTF-32", name, kUTF32, 4, false);
            cstring("in UTF-32, little end first", name, kUTF32LE, 4, false);
            cstring("in UTF-32, big end first", name, kUTF32BE, 4, true);
            cstring("an empty string in UTF-16", empty, kUnicode, 2, false);
            // Asked again, the guest has the same bytes at the same place
            // rather than one more copy of them.
            const uint32_t second = cstring("asked again", name, kUnicode, 2, false);
            printf("  %-34s  %s\n", "...at the same address",
                   first && first == second ? "yes" : "no");
            filled("written into the guest's buffer", name, kUTF16LE, 2);
            filled("...in UTF-32", name, kUTF32LE, 4);
            return 0;
        }

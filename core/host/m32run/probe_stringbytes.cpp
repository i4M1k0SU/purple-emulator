// Part of core/host/m32run.cpp: main's probe --stringbytes.
        if (do_stringbytes) {
            hdr("a string's bytes over a range that runs past its end");
            // A guest reads a short string -- a system version, a model name
            // -- with -getBytes:maxLength:usedLength:encoding:options:range:
            // remainingRange: and one range for all of them, forty characters
            // from the start, into a buffer it has zeroed. CF of its day
            // tested the range only in a debug build and the bytes came out
            // with the NUL that ended the string after them; a tagged pointer
            // raises now, and a string on the heap gives whatever lies past
            // that NUL. The bridge answers a host string as the era did, with
            // NULs: see the arm in msgSend.
            //
            // Each case is sent as the guest sends it, through objc_msgSend,
            // and says whether the bridge answered, what came back in r0,
            // what the buffer holds -- forty-four bytes of it, a run of one
            // value written once with its length -- whether anything round
            // the buffer was written, and the two out-parameters where they
            // were asked for.
            //
            // IOS32_STRING_BYTES_PAST_END=0 sends every one on as it came.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0600000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
            }
            const uint32_t send = loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            if (send == UINT32_MAX) {
                printf("  this image imports no objc_msgSend\n");
                return 1;
            }
            // The arm is one of those a guest in the launcher gets.
            bridge.setEmbedded(true);
            const uint32_t buf = scratch + 0x400;    // the guest's buffer
            const uint32_t used_at = scratch + 0x1000;
            const uint32_t left_at = scratch + 0x1010;
            const uint32_t back = scratch + 0x2000;  // where the guest would go on
            const uint32_t sp = scratch + 0x7000;
            constexpr uint32_t kUTF8 = 4, kUTF16LE = 0x94000100u, kLossy = 1;
            struct Ask {
                uint32_t max, loc, len;
                uint32_t encoding = kUTF8;
                bool outs = false;
            };
            auto asked = [&](const char* what, void* string, const Ask& a) {
                memset(memory.host(scratch), 0xEE, 0x2000);
                auto& cpu = probe.cpu();
                cpu.r[0] = bridge.handleFor(string);
                cpu.r[1] = bridge.guestSelector(
                    "getBytes:maxLength:usedLength:encoding:options:range:remainingRange:");
                cpu.r[2] = buf;
                cpu.r[3] = a.max;
                cpu.sp() = sp;
                memory.write<uint32_t>(sp, a.outs ? used_at : 0);
                memory.write<uint32_t>(sp + 4, a.encoding);
                memory.write<uint32_t>(sp + 8, kLossy);
                memory.write<uint32_t>(sp + 12, a.loc);
                memory.write<uint32_t>(sp + 16, a.len);
                memory.write<uint32_t>(sp + 20, a.outs ? left_at : 0);
                cpu.lr() = back;
                cpu.pc() = 0;
                BridgeResult br = bridge.dispatch(probe, send);
                std::string out;
                char one[96];
                if (!br.handled) {
                    // The text of a raise names the receiver's class, which is
                    // the host's business; what kind it was is enough.
                    out = br.error.find("out of bounds") != std::string::npos
                              ? "sent on, and raised for the range;"
                              : br.error.find("exception") != std::string::npos
                                    ? "sent on, and raised;"
                                    : "declined: " + br.error + ";";
                } else {
                    snprintf(one, sizeof one, "r0 %u;", cpu.r[0] & 0xFF);
                    out = one;
                    if (cpu.pc() != back) out += " +not returned";
                }
                const uint8_t* at = memory.host(buf);
                for (uint32_t i = 0; i < 44;) {
                    uint32_t run = 1;
                    while (i + run < 44 && at[i + run] == at[i]) ++run;
                    if (run > 1) snprintf(one, sizeof one, " %02x*%u", at[i], run);
                    else snprintf(one, sizeof one, " %02x", at[i]);
                    out += one;
                    i += run;
                }
                bool round = true;
                for (uint32_t i = 0; i < 0x400; ++i) round = round && memory.host(scratch)[i] == 0xEE;
                for (uint32_t i = 44; i < 0x400; ++i) round = round && at[i] == 0xEE;
                out += round ? "; nothing round it" : "; +overrun";
                if (a.outs) {
                    if (memory.read<uint32_t>(used_at) == 0xEEEEEEEEu) {
                        out += "; used and left not written";
                    } else {
                        snprintf(one, sizeof one, "; used %u; left {%u, %u}",
                                 memory.read<uint32_t>(used_at), memory.read<uint32_t>(left_at),
                                 memory.read<uint32_t>(left_at + 4));
                        out += one;
                    }
                }
                printf("  %-34s  %s\n", what, out.c_str());
            };
            // A short string, which is a tagged pointer; one that is not; and
            // one with a character of two bytes.
            void* version = (void*)CFStringCreateWithCString(nullptr, "9.3.5",
                                                             kCFStringEncodingUTF8);
            void* model = (void*)CFStringCreateMutableCopy(nullptr, 0, CFSTR("iPhone"));
            void* accent = (void*)CFStringCreateWithCString(nullptr, "h\xc3\xa9",
                                                            kCFStringEncodingUTF8);
            printf("  %-34s  %s\n", "the short string is tagged",
                   (reinterpret_cast<uintptr_t>(version) >> 63) ? "yes" : "no");
            printf("  %-34s  %s\n", "the copy is one on the heap",
                   (reinterpret_cast<uintptr_t>(model) >> 63) ? "no" : "yes");
            asked("as the guest asks", version, {40, 0, 40});
            asked("...with both out-parameters", version, {40, 0, 40, kUTF8, true});
            asked("a string on the heap", model, {40, 0, 40, kUTF8, true});
            asked("a character of two bytes", accent, {40, 0, 40, kUTF8, true});
            asked("a buffer of three", version, {3, 0, 40, kUTF8, true});
            asked("a range from the middle", version, {40, 3, 40, kUTF8, true});
            asked("a range that ends at the end", version, {40, 5, 4, kUTF8, true});
            asked("sixteen bits a character", version, {40, 0, 40, kUTF16LE, true});
            asked("a range inside the string", version, {40, 1, 3, kUTF8, true});
            asked("a range that starts past the end", version, {40, 10, 5, kUTF8, true});
            // And a string class of the guest's own, which answers for itself:
            // a class_t written here under NSString with no methods, made as
            // the class list's walk makes one, and an instance of it. What it
            // answers is NSString's refusal of a subclass that has no -length;
            // what matters is that it was asked.
            {
                const uint32_t page = 0x3E100000u;
                std::string perr;
                if (!memory.mapRange(page, 0x1000, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(page), 0, 0x1000);
                const uint32_t ro = page + 0x40, name = page + 0x80;
                memcpy(memory.host(name), "Ios32StringBytesProbe", sizeof "Ios32StringBytesProbe");
                memory.write<uint32_t>(page + 4, bridge.handleFor((void*)objc_getClass("NSString")));
                memory.write<uint32_t>(page + 16, ro);
                memory.write<uint32_t>(ro + 4, 4);
                memory.write<uint32_t>(ro + 8, 4);
                memory.write<uint32_t>(ro + 16, name);
                void* cls = bridge.materialiseForProbe(page, img);
                void* own = cls ? (void*)class_createInstance((Class)cls, 0) : nullptr;
                printf("  %-34s  %s\n", "a string class of the guest's",
                       cls && bridge.isSynthesisedClass(cls) ? "made" : "not made");
                if (own) asked("...asked the same", own, {40, 0, 40, kUTF8, true});
            }
            bridge.setEmbedded(false);
            return 0;
        }

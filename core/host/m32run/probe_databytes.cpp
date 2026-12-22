// Part of core/host/m32run.cpp: main's probe --databytes.
        if (do_databytes) {
            hdr("a data's bytes over a range that runs past its end");
            // A guest reads a file of its own into a data, takes a length
            // from the file's first bytes and sends -getBytes:range: for that
            // many from offset three: one byte more than the file has. The
            // Foundation of its day answered; today's raises for any range
            // that ends past the end. The bridge answers a host data as the
            // era did, with the bytes it has and zeroes after them: see the
            // arm in msgSend.
            //
            // Each case is sent as the guest sends it, through objc_msgSend
            // with the buffer in r2, the range's location in r3 and its
            // length on the stack, and says whether the bridge answered and
            // returned, how many of the data's own bytes are at the head of
            // the buffer and how many zeroes after them, and whether anything
            // round those was written.
            //
            // IOS32_DATA_BYTES_PAST_END=0 sends every one on as it came.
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
            constexpr uint32_t kLength = 311;
            // No byte of it is a zero or the value the scratch is filled with.
            uint8_t file[kLength];
            for (uint32_t i = 0; i < kLength; ++i) file[i] = static_cast<uint8_t>(1 + i % 199);
            const uint32_t back = scratch + 0x4000;  // where the guest would go on
            const uint32_t sp = scratch + 0x7000;
            auto asked = [&](const char* what, void* data, uint32_t loc, uint32_t len,
                             uint32_t buf = 0xC0600400u) {
                memset(memory.host(scratch), 0xEE, span);
                auto& cpu = probe.cpu();
                cpu.r[0] = bridge.handleFor(data);
                cpu.r[1] = bridge.guestSelector("getBytes:range:");
                cpu.r[2] = buf;
                cpu.r[3] = loc;
                cpu.sp() = sp;
                memory.write<uint32_t>(sp, len);
                cpu.lr() = back;
                cpu.pc() = 0;
                BridgeResult br = bridge.dispatch(probe, send);
                std::string out;
                char one[96];
                if (!br.handled) {
                    // The text of a raise names the receiver's class, which is
                    // the host's business; what kind it was is enough.
                    out = br.error.find("exceeds data length") != std::string::npos
                              ? "sent on, and raised for the range;"
                              : br.error.find("exception") != std::string::npos
                                    ? "sent on, and raised;"
                                    : "declined: " + br.error + ";";
                } else {
                    out = cpu.pc() == back ? "returned;" : "+not returned;";
                }
                // The data's own bytes from the location on, then zeroes, then
                // the scratch as it was filled -- to the end of the mapping.
                const uint8_t* at = memory.host(buf);
                const uint32_t room = scratch + span - buf;
                uint32_t own = 0, zeroes = 0;
                while (own < room && loc + own < kLength && at[own] == file[loc + own]) ++own;
                while (own + zeroes < room && at[own + zeroes] == 0) ++zeroes;
                snprintf(one, sizeof one, " %u of its bytes, %u zeroes", own, zeroes);
                out += one;
                bool round = true;
                for (uint32_t i = 0; i < span; ++i) {
                    // What was answered, and the stack word the length was
                    // sent in, which is the probe's own.
                    const uint32_t a = scratch + i;
                    if ((a >= buf && a - buf < own + zeroes) || (a >= sp && a < sp + 4)) continue;
                    round = round && memory.host(scratch)[i] == 0xEE;
                }
                out += round ? "; nothing round them" : "; +overrun";
                printf("  %-34s  %s\n", what, out.c_str());
            };
            // The kinds of data a guest is handed: a small one, which is held
            // inline; one over bytes kept elsewhere, as a file's are; a
            // mutable one; and one of CF's.
            using Made = void* (*)(void*, SEL, const void*, unsigned long);
            using Kept = void* (*)(void*, SEL, const void*, unsigned long, signed char);
            const SEL with_bytes = sel_registerName("dataWithBytes:length:");
            void* small = reinterpret_cast<Made>(objc_msgSend)((void*)objc_getClass("NSData"),
                                                               with_bytes, file, kLength);
            void* whole = reinterpret_cast<Kept>(objc_msgSend)(
                reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                    (void*)objc_getClass("NSData"), sel_registerName("alloc")),
                sel_registerName("initWithBytesNoCopy:length:freeWhenDone:"), file, kLength, 0);
            void* grows = reinterpret_cast<Made>(objc_msgSend)(
                (void*)objc_getClass("NSMutableData"), with_bytes, file, kLength);
            printf("  %-34s  %s, %s, %s\n", "the datas asked are", object_getClassName((id)whole),
                   object_getClassName((id)small), object_getClassName((id)grows));
            void* cf = (void*)CFDataCreate(nullptr, file, kLength);
            asked("as the guest asks", whole, 3, 309);
            asked("...of a data held inline", small, 3, 309);
            asked("...of a mutable data", grows, 3, 309);
            asked("...of a data of CF's", cf, 3, 309);
            asked("a range that starts at the end", whole, 311, 4);
            asked("far more than the data has", whole, 300, 0x1000);
            asked("a buffer at its mapping's end", whole, 3, 309, scratch + span - 4);
            asked("the whole data", whole, 0, 311);
            asked("a range inside the data", whole, 3, 308);
            asked("a range that starts past the end", whole, 312, 1);
            asked("a length negative as an integer", whole, 3, 0xFFFFFFF0u);
            // And a data class of the guest's own, which answers for itself:
            // a class_t written here under NSData with no methods, made as
            // the class list's walk makes one, and an instance of it. What it
            // answers is NSData's refusal of a subclass that has no -length;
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
                memcpy(memory.host(name), "Ios32DataBytesProbe", sizeof "Ios32DataBytesProbe");
                memory.write<uint32_t>(page + 4, bridge.handleFor((void*)objc_getClass("NSData")));
                memory.write<uint32_t>(page + 16, ro);
                memory.write<uint32_t>(ro + 4, 4);
                memory.write<uint32_t>(ro + 8, 4);
                memory.write<uint32_t>(ro + 16, name);
                void* cls = bridge.materialiseForProbe(page, img);
                void* own = cls ? (void*)class_createInstance((Class)cls, 0) : nullptr;
                printf("  %-34s  %s\n", "a data class of the guest's",
                       cls && bridge.isSynthesisedClass(cls) ? "made" : "not made");
                if (own) asked("...asked the same", own, 3, 309);
            }
            bridge.setEmbedded(false);
            return 0;
        }

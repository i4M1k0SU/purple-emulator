// Part of core/host/m32run.cpp: main's probe --backtrace.
        if (do_backtrace) {
            hdr("the guest's own backtrace");
            // backtrace() walks the caller's frame chain: the address it
            // returns to first, then the return address of each record from
            // r7 outward. The records here are written by hand on the main
            // context's stack, where a guest's are, and the call is made with
            // r7, lr and sp as a caller three deep leaves them:
            //
            //   sp ->  ...
            //   F1:    [F2, ra1]      the caller's record, r7 points here
            //   F2:    [ 0, ra2]      its caller's, the outermost
            //
            // so the chain is {lr, ra1, ra2}.
            uint32_t low = 0, top = 0;
            Interpreter probe(img, memory, loader);
            bridge.guestStackBounds(0, &low, &top);
            const uint32_t area = low + 0x20000;
            if (!memory.isMapped(area) || !memory.isWritable(area) ||
                memory.regionEnd(area) < static_cast<uint64_t>(area) + 0x1000) {
                printf("  the main context's stack is not mapped at %#x\n", area);
                return 1;
            }
            memset(memory.host(area), 0, 0x1000);
            const uint32_t sp = area + 0x80, f1 = area + 0x100, f2 = area + 0x200;
            const uint32_t buf = area + 0x400, out_of_stack = 0xB6000000u;
            constexpr uint32_t kLr = 0x00012345u, kRa1 = 0x00023457u, kRa2 = 0x00034568u;
            std::string perr;
            if (!memory.mapRange(out_of_stack, 0x4000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(out_of_stack), 0, 0x4000);
            auto record = [&](uint32_t at, uint32_t next, uint32_t ra) {
                memory.write<uint32_t>(at, next);
                memory.write<uint32_t>(at + 4, ra);
            };
            // backtrace(buf, size) from a caller whose frame pointer is `r7`,
            // and what it left in the buffer.
            auto trace = [&](const char* what, uint32_t r7, uint32_t size) {
                for (uint32_t i = 0; i < 8; ++i) memory.write<uint32_t>(buf + i * 4, 0xAAAAAAAAu);
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = sp;
                probe.cpu().r[0] = buf;
                probe.cpu().r[1] = size;
                probe.cpu().r[7] = r7;
                probe.cpu().lr() = kLr;
                std::string serr;
                if (!bridge.libc().call("_backtrace", probe, bridge, &serr)) {
                    printf("  %-44s  declined: %s\n", what, serr.c_str());
                    return 0u;
                }
                const uint32_t n = probe.cpu().r[0];
                std::string line = std::to_string(static_cast<int32_t>(n)) + ":";
                for (uint32_t i = 0; i < 8; ++i) {
                    const uint32_t v = memory.read<uint32_t>(buf + i * 4);
                    if (v == 0xAAAAAAAAu) break;
                    char one[16];
                    snprintf(one, sizeof one, " %#x", v);
                    line += one;
                }
                printf("  %-44s  %s\n", what, line.c_str());
                return n;
            };
            record(f1, f2, kRa1);
            record(f2, 0, kRa2);
            const uint32_t whole = trace("a chain of two records, room for eight", f1, 8);
            // The lines for those, in a block of the guest's to free.
            {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = sp;
                probe.cpu().r[0] = buf;
                probe.cpu().r[1] = whole;
                probe.cpu().lr() = 0;
                std::string serr;
                const bool ok = bridge.libc().call("_backtrace_symbols", probe, bridge, &serr);
                const uint32_t lines = ok ? probe.cpu().r[0] : 0;
                std::string all;
                for (uint32_t i = 0; lines && i < whole; ++i) {
                    const uint32_t s = memory.read<uint32_t>(lines + i * 4);
                    if (!memory.isMapped(s)) { all += " (unmapped)"; continue; }
                    std::string one = reinterpret_cast<const char*>(memory.host(s));
                    // The columns are padded; the words are what is compared.
                    std::string words;
                    for (char ch : one) {
                        if (ch == ' ' && (words.empty() || words.back() == ' ')) continue;
                        words += ch;
                    }
                    all += (i ? " | " : "") + words;
                }
                printf("  %-44s  %s\n", "backtrace_symbols of those",
                       lines ? all.c_str() : "null");
                printf("  %-44s  %s\n", "...in a block malloc knows",
                       lines && bridge.libc().heap().blockSize(lines) >= whole * 4 ? "yes" : "no");
            }
            trace("...room for two", f1, 2);
            trace("...room for one", f1, 1);
            trace("...room for none", f1, 0);
            // A record that is not above the one before it ends the walk at
            // the one before, and so does one that is not word-aligned.
            record(f1, f1 - 0x40, kRa1);
            record(f1 - 0x40, f2, 0x00045679u);
            trace("a record below the one before", f1, 8);
            record(f1, f1, kRa1);
            trace("a record that is its own caller", f1, 8);
            record(f1, f2 + 2, kRa1);
            trace("a misaligned record", f1, 8);
            // A frame pointer that is not one at all: a caller that keeps no
            // frame and uses r7 for something else.
            trace("r7 not a frame pointer", 0x00000007u, 8);
            trace("r7 null", 0, 8);
            // A chain that is real but on some other stack is not followed,
            // as the library's own walk stayed on the thread's.
            record(out_of_stack + 0x100, out_of_stack + 0x200, kRa1);
            record(out_of_stack + 0x200, 0, kRa2);
            trace("records outside the caller's stack", out_of_stack + 0x100, 8);
            // And the last record of a stack, flush against its top.
            record(f1, top - 8, kRa1);
            const uint32_t was0 = memory.read<uint32_t>(top - 8), was1 = memory.read<uint32_t>(top - 4);
            record(top - 8, 0, kRa2);
            trace("the outermost record at the stack's top", f1, 8);
            record(top - 8, was0, was1);
            // The reports' chain is the same walk, over any stack.
            record(f1, f2, kRa1);
            printf("  %-44s  %s\n", "the reports' chain from the same r7",
                   bridge.guestCallChain(f1).c_str());
            printf("  %-44s  %s\n", "...and from the other stack",
                   bridge.guestCallChain(out_of_stack + 0x100).c_str());
            return 0;
        }

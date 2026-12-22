// Part of core/host/m32run.cpp: main's probe --eratext.
        if (do_eratext) {
            hdr("the text iOS 9's Foundation wrote");
            // What a guest is answered with where today's Foundation writes
            // other text than iOS 9's -- a data's description, a JSON real, a
            // number in a locale, a time's space, a class's name, an
            // unparseable URL, a preference read as another type, Japanese
            // through iconv -- and the printf conversions fw_string_format
            // died on. The questions are core/host/eratext_probe.mm's; this
            // makes the interpreter and a scratch range, and calls an import
            // as a guest calls it: r0-r3, then the stack.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0F80000u, span = 0x10000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t stack_top = scratch + 0x1000;
            const uint32_t back = scratch + 0x1800;
            auto call = [&](const char* sym, const std::vector<uint32_t>& regs) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (idx == UINT32_MAX) return 0xDEADu;
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                for (size_t at = 0; at < regs.size(); ++at) {
                    if (at < 4) probe.cpu().r[at] = regs[at];
                    else memory.write<uint32_t>(stack_top + 4 * static_cast<uint32_t>(at - 4), regs[at]);
                }
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                return bridge.dispatch(probe, idx).handled && probe.cpu().pc() == back
                           ? probe.cpu().r[0]
                           : 0xDEADu;
            };
            return ios32EraTextProbe(bridge, memory, scratch + 0x2000, span - 0x2000, call);
        }

// Part of core/host/m32run.cpp: main's probe --dyld-versions.
        if (do_dyldversions) {
            hdr("dyld's answers of an image's LC_VERSION_MIN_IPHONEOS");
            // dyld_get_program_sdk_version, dyld_get_program_min_os_version,
            // dyld_get_sdk_version and dyld_get_min_os_version, each called
            // through its trap as a guest calls it: the last two of headers
            // made here in guest memory -- one with the command, one without,
            // one whose sdk is nought, one that is not a header, one whose
            // commands run past what is mapped -- and the first two of the
            // executable, which is the image's own header, with and without
            // the SDK the launcher read from its Info.plist. And dlsym of each
            // name, which a guest that does not import one asks.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0EA0000u, span = 0x2000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t stack_top = scratch + span - 256;
            auto call = [&](const char* sym, const std::vector<uint32_t>& regs) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (idx == UINT32_MAX) return 0xDEADDEADu;
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                for (size_t i = 0; i < regs.size() && i < 4; ++i) probe.cpu().r[i] = regs[i];
                probe.cpu().lr() = 0;
                probe.cpu().pc() = 0;
                return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : 0xDEADDEADu;
            };
            auto hex = [](uint32_t v) {
                char b[16];
                snprintf(b, sizeof b, "0x%08x", v);
                return std::string(b);
            };
            auto say = [](const char* what, const std::string& value) {
                printf("  %-56s %s\n", what, value.c_str());
            };
            // A 32-bit Mach-O header at `at` and its commands, each a list of
            // words whose second is its size.
            auto header = [&](uint32_t at, uint32_t magic,
                              const std::vector<std::vector<uint32_t>>& cmds) {
                uint32_t size = 0;
                for (const auto& c : cmds) size += static_cast<uint32_t>(c.size()) * 4;
                const uint32_t words[7] = {magic, 12, 9, 6, static_cast<uint32_t>(cmds.size()), size, 0};
                memcpy(memory.host(at), words, sizeof words);
                uint32_t to = at + 28;
                for (const auto& c : cmds) {
                    memcpy(memory.host(to), c.data(), c.size() * 4);
                    to += static_cast<uint32_t>(c.size()) * 4;
                }
            };
            const std::vector<uint32_t> uuid = {0x1b, 24, 1, 2, 3, 4};
            auto both = [&](uint32_t at) {
                return hex(call("_dyld_get_sdk_version", {at})) + " " +
                       hex(call("_dyld_get_min_os_version", {at}));
            };
            const uint32_t with = scratch + 0x100, without = scratch + 0x200,
                           nought = scratch + 0x300, other = scratch + 0x400,
                           past = scratch + span - 36;
            // 4.3.1 asked for, linked against 6.1.
            header(with, 0xFEEDFACEu, {uuid, {0x25, 16, 0x00040301, 0x00060100}});
            header(without, 0xFEEDFACEu, {uuid});
            header(nought, 0xFEEDFACEu, {{0x25, 16, 0x00030000, 0}});
            header(other, 0xFEEDFACFu, {{0x25, 16, 0x00040301, 0x00060100}});
            // The header and one command end where the region does, and the
            // header says there are two.
            header(past, 0xFEEDFACEu, {{0x1b, 8}});
            memory.write<uint32_t>(past + 16, 2);
            // With an Info.plist SDK of the executable's told, which none of
            // these is.
            ios32::setGuestLinkedSdk(7.0);
            say("a header with the command: sdk, min", both(with));
            say("a header without one", both(without));
            say("one whose sdk is nought", both(nought));
            say("a 64-bit header", both(other));
            say("commands past what is mapped", both(past));
            say("no header at all", both(0));
            ios32::setGuestLinkedSdk(0);

            // The executable: its own header, as _dyld_get_image_header
            // answers it, read here too.
            const uint32_t main = call("__dyld_get_image_header", {0});
            uint32_t own_version = 0, own_sdk = 0;
            bool own = false;
            if (main && memory.read<uint32_t>(main) == 0xFEEDFACEu) {
                const uint32_t n = memory.read<uint32_t>(main + 16);
                uint32_t at = main + 28;
                for (uint32_t i = 0; i < n; ++i) {
                    const uint32_t cmd = memory.read<uint32_t>(at), size = memory.read<uint32_t>(at + 4);
                    if (cmd == 0x25) {
                        own = true;
                        own_version = memory.read<uint32_t>(at + 8);
                        own_sdk = memory.read<uint32_t>(at + 12);
                        break;
                    }
                    if (size < 8) break;
                    at += size;
                }
            }
            say("the executable has the command", own ? "yes" : "no");
            auto program = [&] {
                return hex(call("_dyld_get_program_sdk_version", {})) + " " +
                       hex(call("_dyld_get_program_min_os_version", {}));
            };
            // Its answers, which with the command are its fields whatever the
            // Info.plist said: the same through its header.
            ios32::setGuestLinkedSdk(0);
            say("the program's, no DTPlatformVersion", program());
            ios32::setGuestLinkedSdk(4.3);
            say("the program's, DTPlatformVersion 4.3", program());
            say("...through its header", both(main));
            say("...its own fields", own ? hex(own_sdk) + " " + hex(own_version) : "-");
            // And with the command taken off for a moment -- its word made
            // one no linker writes -- the program's SDK is the Info.plist's.
            uint32_t cmd_at = main + 28;
            if (own) {
                while (memory.read<uint32_t>(cmd_at) != 0x25) cmd_at += memory.read<uint32_t>(cmd_at + 4);
            }
            if (own && !memory.isWritable(cmd_at)) {
                say("without the command", "(the header cannot be written here)");
            } else if (own) {
                const uint32_t at = cmd_at;
                memory.write<uint32_t>(at, 0x7FFFFFFFu);
                ios32::setGuestLinkedSdk(10.3);
                say("without the command, DTPlatformVersion 10.3", program());
                ios32::setGuestLinkedSdk(0);
                say("without the command, no DTPlatformVersion", program());
                memory.write<uint32_t>(at, 0x25);
            }
            ios32::setGuestLinkedSdk(0);
            // dlsym of each, as a guest that does not import it asks.
            {
                const uint32_t name = scratch + 0x800;
                std::string found;
                for (const char* sym : {"dyld_get_program_sdk_version", "dyld_get_program_min_os_version",
                                        "dyld_get_sdk_version", "dyld_get_min_os_version"}) {
                    memcpy(memory.host(name), sym, strlen(sym) + 1);
                    const uint32_t got = call("_dlsym", {0xFFFFFFFEu, name});
                    const uint32_t trap = loader.trapForSymbol(std::string("_") + sym);
                    found += got && got == trap ? "the trap " : "not the trap ";
                }
                say("dlsym of each", found.substr(0, found.size() - 1));
            }
        }

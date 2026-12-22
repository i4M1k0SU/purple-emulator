// Part of core/host/m32run.cpp: main's probe --lateimport.
        if (do_lateimport) {
            hdr("an import made at run time");
            // A function the guest finds with dlsym is answered with a trap
            // made on the spot (Loader::trapForSymbol), past the imports the
            // image was loaded with. What an import's name decides -- the
            // case of LibcBridge::call it enters at, whether the
            // interpreter's loop answers it -- was read once, at the load,
            // into tables as long as the import table then was: so a trap
            // made later entered the chain at its top and stopped the loop
            // every time, for as long as the app ran. It is read at the
            // trap's first call now (ObjCBridge::classifyLateImport).
            //
            // Two names the app does not import are asked of _dlsym through
            // the bridge: one the loop answers, called through the loop, and
            // one that enters LibcBridge::call past its top.
            auto say = [](const char* what, const std::string& value) {
                printf("  %-44s %s\n", what, value.c_str());
            };
            constexpr uint32_t kScratch = 0xB2000000u, kSpan = 0x20000u;
            {
                std::string perr;
                if (!memory.mapRange(kScratch, kSpan, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
            }
            memset(memory.host(kScratch), 0, kSpan);
            const uint32_t sp = kScratch + kSpan - 4096;
            const uint32_t name_at = kScratch + 0x100, s1 = kScratch + 0x200,
                           s2 = kScratch + 0x240;
            memcpy(memory.host(s1), "alpha", 6);
            memcpy(memory.host(s2), "alphb", 6);
            const size_t at_load = loader.imports().size();
            auto imported = [&](const std::string& sym) {
                for (size_t i = 0; i < at_load; ++i)
                    if (loader.imports()[i].symbol == sym) return true;
                return false;
            };
            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);
            // Through dispatch, as the guest's own call arrives; _dlsym is
            // itself a trap made here if the app does not import it.
            auto through_bridge = [&](const char* sym,
                                      const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = sp;
                probe.cpu().lr() = kReturnSentinel;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0;
                return probe.cpu().r[0];
            };
            auto dlsym = [&](const char* name) -> uint32_t {
                memset(memory.host(name_at), 0, 0x80);
                memcpy(memory.host(name_at), name, strlen(name) + 1);
                // RTLD_DEFAULT.
                return through_bridge("_dlsym", {0xFFFFFFFEu, name_at});
            };
            uint64_t stopped = 0;
            auto through_loop = [&](uint32_t trap, const std::vector<uint32_t>& args) {
                probe.cpu().sp() = sp;
                StopReason r = probe.call(trap, args, 64);
                if (r == StopReason::ImportTrap) {
                    ++stopped;
                    bridge.dispatch(probe, probe.stopImport());
                }
            };

            // ---- one the loop answers
            struct Fast {
                const char* name;                 // as dlsym is asked
                std::vector<uint32_t> args;
                uint32_t want;                    // r0 afterwards
            };
            const std::vector<Fast> fast = {
                {"strcmp", {s1, s2}, static_cast<uint32_t>(strcmp("alpha", "alphb"))},
                {"strncmp", {s1, s2, 5}, static_cast<uint32_t>(strncmp("alpha", "alphb", 5))},
                {"strlen", {s1}, 5},
                {"memcmp", {s1, s2, 4}, 0},
                {"__muldi3", {7, 0, 6, 0}, 42},
                {"__umodsi3", {47, 5}, 2},
                {"__tolower", {'Q'}, 'q'},
            };
            const Fast* one = nullptr;
            for (const Fast& f : fast) {
                if (!imported(std::string("_") + f.name)) { one = &f; break; }
            }
            if (!one) {
                say("a name the loop answers", "the app imports every one this probe knows");
            } else {
                const uint32_t trap = dlsym(one->name);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                say("dlsym answers a trap made after the load",
                    idx != UINT32_MAX && idx >= at_load ? "yes" : "no");
                if (idx != UINT32_MAX && idx >= at_load) {
                    // The first call reads what the name decides, and goes the
                    // long way to do it.
                    through_loop(trap, one->args);
                    const bool first_right = probe.cpu().r[0] == one->want;
                    const uint64_t first_stops = stopped;
                    bool right = true;
                    for (int i = 0; i < 5; ++i) {
                        through_loop(trap, one->args);
                        right = right && probe.cpu().r[0] == one->want;
                    }
                    char buf[96];
                    snprintf(buf, sizeof buf, "%llu stops, the answer %s",
                             (unsigned long long)first_stops, first_right ? "right" : "wrong");
                    say("its first call through the loop", buf);
                    snprintf(buf, sizeof buf, "%llu stops, the answers %s",
                             (unsigned long long)(stopped - first_stops),
                             right ? "right" : "wrong");
                    say("five more", buf);
                }
            }

            // ---- and one that enters LibcBridge::call past its top
            struct Entered {
                const char* name;
                std::vector<uint32_t> args;
            };
            const std::vector<Entered> entered = {
                {"bzero", {kScratch + 0x400, 4}}, {"getpid", {}}, {"abs", {5}},
                {"strcmp", {s1, s2}},             {"strlen", {s1}},
            };
            const Entered* two = nullptr;
            for (const Entered& e : entered) {
                const std::string under = std::string("_") + e.name;
                if (!imported(under) && LibcBridge::entrySection(under) != 0 &&
                    !(one && !strcmp(one->name, e.name))) {
                    two = &e;
                    break;
                }
            }
            if (!two) {
                say("a name that enters the chain past its top",
                    "the app imports every one this probe knows");
            } else {
                const std::string under = std::string("_") + two->name;
                const uint32_t trap = dlsym(two->name);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (idx == UINT32_MAX || idx < at_load) {
                    say("a name that enters the chain past its top", "dlsym did not make a trap");
                } else {
                    const uint16_t before = bridge.libcEntryOfImport(idx);
                    through_loop(trap, two->args);
                    const uint16_t after = bridge.libcEntryOfImport(idx);
                    say("where it enters before its first call",
                        before == 0 ? "the top" : "past the top");
                    say("...and after it",
                        after == 0 ? "the top"
                        : after == LibcBridge::entrySection(under) ? "the case its name has"
                                                                   : "some other case");
                }
            }
            return 0;
        }

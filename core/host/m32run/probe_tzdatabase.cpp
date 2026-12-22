// Part of core/host/m32run.cpp: main's probe --tzdatabase.
        if (do_tzdatabase) {
            hdr("the time zone database");
            // Every device has /usr/share/zoneinfo: a directory of TZif files
            // with a +VERSION beside them. A runtime that keeps its own time
            // zone code opens +VERSION, lists the directory and reads the
            // zones file by file, and takes the listing without a check.
            //
            // Under the simulator the system's root answers for a path whose
            // own directory it models (see systemRootPath). A root with a
            // /usr/share and no zoneinfo in it then answered that the
            // directory was not there, while the files in it -- their
            // directory being one the root does not model -- were the host's
            // and opened. One tree, two answers.
            //
            // The root is whatever IPHONE_SIMULATOR_ROOT names, which is the
            // check's to make: one with a /usr/share and nothing in it, and
            // one with a zoneinfo of its own. Every question is asked as a
            // guest asks it, through dispatch. IOS32_TZ_HOST=0 is the arm
            // that has to see the directory missing.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0F80000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
            }
            memset(memory.host(scratch), 0, span);
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                const uint32_t sp = scratch + 0x7000;
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4,
                                             args[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
                const uint32_t idx =
                    loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) {
                    printf("  %-46s declined\n", sym);
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const char* what, bool v) {
                printf("  %-46s %d\n", what, v ? 1 : 0);
            };
            auto cstr = [&](int slot, const std::string& s) {
                const uint32_t at = scratch + 0x1000 + static_cast<uint32_t>(slot) * 0x800;
                memcpy(memory.host(at), s.c_str(), s.size() + 1);
                return at;
            };
            // The names readdir gives of a directory, or nothing and `*open`
            // false where opendir answers NULL. The name is at +21 of the
            // 64-bit-inode dirent a guest of this ABI reads.
            auto names_in = [&](const std::string& dir, bool* open) {
                std::vector<std::string> seen;
                const uint32_t dh = call("_opendir", {cstr(0, dir)});
                *open = dh && dh != 0xDEADBEEFu;
                if (!*open) return seen;
                for (int i = 0; i < 4096; ++i) {
                    const uint32_t entry = call("_readdir", {dh});
                    if (!entry || entry == 0xDEADBEEFu) break;
                    seen.emplace_back(reinterpret_cast<const char*>(memory.host(entry + 21)));
                }
                call("_closedir", {dh});
                return seen;
            };
            // stat: 4 for a directory, 8 for a file, -1 for no answer.
            // st_mode is the 16 bits at +4 of the guest's struct stat.
            auto stat_kind = [&](const std::string& path) -> int {
                const uint32_t out = scratch + 0x5000;
                memset(memory.host(out), 0, 128);
                if (call("_stat", {cstr(1, path), out}) != 0) return -1;
                const uint16_t mode = memory.read<uint16_t>(out + 4);
                return S_ISDIR(mode) ? 4 : S_ISREG(mode) ? 8 : 0;
            };
            // The first four bytes open and read get of a path, or "-".
            auto opened_as = [&](const std::string& path) {
                const uint32_t fd = call("_open", {cstr(2, path), 0, 0});
                if (static_cast<int32_t>(fd) < 0 || fd == 0xDEADBEEFu) return std::string("-");
                const uint32_t buf = scratch + 0x3000;
                memset(memory.host(buf), 0, 8);
                const uint32_t got = call("_read", {fd, buf, 4});
                call("_close", {fd});
                if (got != 4) return std::string("short");
                return std::string(reinterpret_cast<const char*>(memory.host(buf)), 4);
            };
            auto has = [](const std::vector<std::string>& names, const char* name) {
                return std::find(names.begin(), names.end(), name) != names.end();
            };

            const std::string tz = "/usr/share/zoneinfo";
            bool open = false;
            const std::vector<std::string> names = names_in(tz, &open);
            num("the directory is listed (1)", open);
            num("...with its +VERSION (1)", has(names, "+VERSION"));
            num("...and a zone, UTC (1)", has(names, "UTC"));
            num("...and a directory of zones (1)", has(names, "America"));
            num("stat: a directory (1)", stat_kind(tz) == 4);
            num("...and a zone in it a file (1)", stat_kind(tz + "/UTC") == 8);
            num("access finds the directory (1)", call("_access", {cstr(0, tz), 0}) == 0);
            // What opened before as well, where the root has no zoneinfo:
            // the half of the tree that was the host's all along.
            num("+VERSION opens (1)", opened_as(tz + "/+VERSION") != "-");
            num("a zone opens and reads: TZif (1)", opened_as(tz + "/UTC") == "TZif");
            num("...and one a directory down (1)",
                opened_as(tz + "/America/New_York") == "TZif");
            {
                bool down = false;
                const std::vector<std::string> zones = names_in(tz + "/America", &down);
                num("...which is listed too (1)", down && has(zones, "New_York"));
            }
            // The file manager, as a guest's own Objective-C asks it.
            {
                CFStringRef path =
                    CFStringCreateWithCString(nullptr, tz.c_str(), kCFStringEncodingUTF8);
                typedef void* (*Msg0)(void*, SEL);
                void* fm = reinterpret_cast<Msg0>(objc_msgSend)(
                    (void*)objc_getClass("NSFileManager"), sel_registerName("defaultManager"));
                const uint32_t isdir = scratch + 0x3800;
                memory.write<uint8_t>(isdir, 0);
                const uint32_t there =
                    call("_objc_msgSend",
                         {bridge.handleFor(fm),
                          bridge.guestSelector("fileExistsAtPath:isDirectory:"),
                          bridge.handleFor((void*)path), isdir});
                num("the file manager: there, a directory (1)",
                    (there & 0xFF) == 1 && memory.read<uint8_t>(isdir) == 1);
                CFRelease(path);
            }
            // A root with a zoneinfo of its own is asked for all of it: the
            // file the check put there and nothing of the host's.
            num("a file only the root has opens (1)",
                opened_as(tz + "/Only-In-The-Root") != "-");
            num("...and is in the listing (1)", has(names, "Only-In-The-Root"));
            // And nothing beside the database is moved with it: a name the
            // host has in /usr/share and the root does not is still a name
            // the system does not have, where there is a root to say so.
            num("the host has /usr/share/locale (1)",
                ::access("/usr/share/locale", F_OK) == 0);
            num("...which the guest is told is absent (1)",
                call("_access", {cstr(0, "/usr/share/locale"), 0}) != 0);
            num("...as a file beside the zones' name (1)",
                call("_access", {cstr(0, "/usr/share/zoneinfo.default"), 0}) != 0 &&
                    call("_access", {cstr(0, "/usr/share/zoneinfoX"), 0}) != 0);
        }

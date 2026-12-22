// Part of core/host/m32run.cpp: main's probe --overlaylinks.
        if (do_overlaylinks) {
            hdr("what a bundle overlay's entries are to a guest");
            // The launcher gives some guests a bundle of its own making: real
            // directories, and each file an entry made by
            // ObjCBridge::makeOverlayFileEntry. A guest that lists a
            // directory with its own code is told what each entry is, three
            // ways -- readdir's d_type, lstat's mode, the file manager's
            // NSFileType -- and in a bundle on a device a file was a regular
            // file to all three. So a small overlay is made here as the
            // launcher makes one, and the bridge is asked the three questions
            // as a guest asks them.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0780000u, span = 0x8000u;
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
                probe.cpu().sp() = scratch + 0x7000;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().lr() = 0;
                const uint32_t idx =
                    loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) {
                    printf("  %-40s declined\n", sym);
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const char* what, long v) { printf("  %-40s %ld\n", what, v); };
            auto cstr = [&](int slot, const std::string& s) {
                const uint32_t at = scratch + 0x1000 + static_cast<uint32_t>(slot) * 0x800;
                memcpy(memory.host(at), s.c_str(), s.size() + 1);
                return at;
            };
            auto put = [](const std::string& path, const char* text) {
                if (FILE* fp = fopen(path.c_str(), "w")) {
                    fputs(text, fp);
                    fclose(fp);
                }
            };

            const char* tmp_env = getenv("TMPDIR");
            std::string root = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (root.back() != '/') root += '/';
            root += "ios32-overlaylinks-XXXXXX";
            if (!mkdtemp(root.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", root.c_str());
                return 1;
            }
            // The app's bundle: two files, a directory with one in it, and a
            // name that is a link to one of the files.
            const std::string app = root + "/Real.app", over = root + "/overlay/Real.app";
            mkdir(app.c_str(), 0755);
            mkdir((app + "/data").c_str(), 0755);
            put(app + "/game.json", "{\"game\": 1}\n");
            put(app + "/atlas~ipad.png", "picture");
            put(app + "/data/level.txt", "level");
            symlink("game.json", (app + "/also.json").c_str());
            // The overlay of it, as moddedBundlePath lays one out: directories
            // made, files entered, a file's second name entered again.
            mkdir((root + "/overlay").c_str(), 0755);
            mkdir(over.c_str(), 0755);
            mkdir((over + "/data").c_str(), 0755);
            auto enter = [&](const char* from, const char* as) {
                return ObjCBridge::makeOverlayFileEntry((app + from).c_str(),
                                                        (over + as).c_str());
            };
            std::string how;
            how += enter("/game.json", "/game.json");
            how += enter("/atlas~ipad.png", "/atlas~ipad.png");
            how += enter("/atlas~ipad.png", "/atlas~iphone.png");
            how += enter("/data/level.txt", "/data/level.txt");
            how += enter("/also.json", "/also.json");
            printf("  %-40s \"%s\"\n", "five entries are made as", how.c_str());

            // readdir_r, with the 64-bit-inode dirent a guest of this ABI
            // reads: d_type at +20, the name at +21.
            auto types_in = [&](const std::string& dir) {
                std::vector<std::string> seen;
                const uint32_t dh = call("_opendir", {cstr(0, dir)});
                if (!dh || dh == 0xDEADBEEFu) return std::string("(no directory)");
                const uint32_t entry = scratch + 0x4000, result = scratch + 0x3000;
                for (int i = 0; i < 32; ++i) {
                    if (call("_readdir_r", {dh, entry, result}) != 0) break;
                    if (!memory.read<uint32_t>(result)) break;
                    const std::string name =
                        reinterpret_cast<const char*>(memory.host(entry + 21));
                    if (name == "." || name == "..") continue;
                    seen.push_back(name + "=" + std::to_string(memory.read<uint8_t>(entry + 20)));
                }
                call("_closedir", {dh});
                std::sort(seen.begin(), seen.end());
                std::string joined;
                for (const std::string& s : seen) joined += (joined.empty() ? "" : " ") + s;
                return joined;
            };
            printf("  %-40s \"%s\"\n", "readdir_r's d_type, the overlay",
                   types_in(over).c_str());
            printf("  %-40s \"%s\"\n", "...and its directory",
                   types_in(over + "/data").c_str());

            // lstat: st_mode is the 16 bits at +4 of the guest's struct stat.
            auto lstat_kind = [&](const std::string& path) -> long {
                const uint32_t out = scratch + 0x5000;
                memset(memory.host(out), 0, 128);
                if (call("_lstat", {cstr(1, path), out}) != 0) return -1;
                const uint16_t mode = memory.read<uint16_t>(out + 4);
                return S_ISREG(mode) ? 8 : S_ISDIR(mode) ? 4 : S_ISLNK(mode) ? 10 : 0;
            };
            num("lstat: a file entry (8)", lstat_kind(over + "/game.json"));
            num("...a second name (8)", lstat_kind(over + "/atlas~iphone.png"));
            num("...a file in a directory (8)", lstat_kind(over + "/data/level.txt"));
            num("...a name that was a link (8)", lstat_kind(over + "/also.json"));
            num("...a directory (4)", lstat_kind(over + "/data"));
            {
                const uint32_t out = scratch + 0x5000;
                call("_lstat", {cstr(1, over + "/game.json"), out});
                num("...with the file's own size (12)",
                    static_cast<long>(memory.read<int64_t>(out + 60)));
            }

            // The file manager, as a guest's own Objective-C asks it.
            {
                std::vector<CFTypeRef> made;
                auto str = [&](const std::string& s) {
                    CFStringRef cf = CFStringCreateWithCString(nullptr, s.c_str(),
                                                               kCFStringEncodingUTF8);
                    made.push_back(cf);
                    return bridge.handleFor((void*)cf);
                };
                auto send = [&](uint32_t receiver, const char* sel,
                                std::vector<uint32_t> args) {
                    args.insert(args.begin(), {receiver, bridge.guestSelector(sel)});
                    return call("_objc_msgSend", args);
                };
                const uint32_t cls = call("_objc_getClass", {cstr(2, "NSFileManager")});
                const uint32_t fm = send(cls, "defaultManager", {});
                const uint32_t attrs = send(fm, "attributesOfItemAtPath:error:",
                                            {str(over + "/game.json"), 0});
                const uint32_t type = send(attrs, "objectForKey:", {str("NSFileType")});
                const uint32_t utf8 = type ? send(type, "UTF8String", {}) : 0;
                printf("  %-40s \"%s\"\n", "the file manager's NSFileType",
                       utf8 && memory.isMapped(utf8)
                           ? reinterpret_cast<const char*>(memory.host(utf8)) : "(none)");
                for (CFTypeRef cf : made) CFRelease(cf);
            }

            // The bytes are the app's: one file under two names.
            {
                char buf[32] = {};
                if (FILE* fp = fopen((over + "/data/level.txt").c_str(), "r")) {
                    const size_t got = fread(buf, 1, sizeof buf - 1, fp);
                    buf[got] = 0;
                    fclose(fp);
                }
                printf("  %-40s \"%s\"\n", "an entry reads as the app's file", buf);
            }
            // Where the name cannot be made the old way is what is left: a
            // target that is not there cannot be given a second name, and the
            // entry is the symbolic link it would have been.
            {
                const char made_as = ObjCBridge::makeOverlayFileEntry(
                    (app + "/absent.bin").c_str(), (over + "/absent.bin").c_str());
                struct stat st {};
                const bool is_link =
                    lstat((over + "/absent.bin").c_str(), &st) == 0 && S_ISLNK(st.st_mode);
                printf("  %-40s \"%c\" %d\n", "a refused name is a link",
                       made_as ? made_as : '-', is_link ? 1 : 0);
            }

            // Taken away again: what the overlay held were names, and the
            // app's files are whole without them.
            const std::string all[] = {
                over + "/game.json", over + "/atlas~ipad.png", over + "/atlas~iphone.png",
                over + "/data/level.txt", over + "/also.json", over + "/absent.bin"};
            for (const std::string& f : all) unlink(f.c_str());
            rmdir((over + "/data").c_str());
            rmdir(over.c_str());
            rmdir((root + "/overlay").c_str());
            {
                struct stat st {};
                num("the app's file outlives the overlay (1)",
                    stat((app + "/game.json").c_str(), &st) == 0 && st.st_size == 12 &&
                        st.st_nlink == 1);
            }
            unlink((app + "/game.json").c_str());
            unlink((app + "/atlas~ipad.png").c_str());
            unlink((app + "/data/level.txt").c_str());
            unlink((app + "/also.json").c_str());
            rmdir((app + "/data").c_str());
            rmdir(app.c_str());
            rmdir(root.c_str());
        }

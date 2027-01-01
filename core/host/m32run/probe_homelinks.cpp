// Part of core/host/m32run.cpp: main's probe --homelinks.
        if (do_homelinks) {
            hdr("the links a guest's home is made of");
            // A guest's home is a directory of links: Documents, Library and
            // tmp lead into the launcher's container, and the bundle is linked
            // beside them. Two things are asked about it here.
            //
            // The first is what a guest may do to them. A device's sandbox
            // let an app fill and empty its Documents and refused to move,
            // rename or remove the directory itself; the links are refused
            // the same way, through the file manager and through the C calls,
            // and what is inside them is not.
            //
            // The second is what the next launch does with a home in which
            // something that is not a link stands where one belongs. What is
            // there goes to the guest the home was last made for -- a name
            // that guest already has is put aside, never written over -- and
            // the link is made again.
            //
            // The bridge makes a home only on iOS, so it is told where: a
            // directory of this probe's own standing for the launcher's
            // container, and another for the home.
            //
            // IOS32_HOME_GUARD=0 lets every move and removal through, and
            // IOS32_HOME_RELINK=0 gives up on a home that is not all links.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0700000u, span = 0x8000u;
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
                    printf("  %-40s declined\n", sym);
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const char* what, bool v) {
                printf("  %-40s %d\n", what, v ? 1 : 0);
            };
            std::vector<CFTypeRef> made;
            auto str = [&](const std::string& s) {
                CFStringRef cf =
                    CFStringCreateWithCString(nullptr, s.c_str(), kCFStringEncodingUTF8);
                made.push_back(cf);
                return bridge.handleFor((void*)cf);
            };
            auto send = [&](uint32_t receiver, const char* sel, std::vector<uint32_t> args) {
                args.insert(args.begin(), {receiver, bridge.guestSelector(sel)});
                return call("_objc_msgSend", args);
            };
            // A C string of the guest's, at one of four places in the scratch.
            auto cstr = [&](int slot, const std::string& s) {
                const uint32_t at = scratch + 0x1000 + static_cast<uint32_t>(slot) * 0x800;
                memcpy(memory.host(at), s.c_str(), s.size() + 1);
                return at;
            };
            // A C call's answer and the guest's errno after it.
            auto c_call = [&](const char* sym, const std::vector<uint32_t>& args) {
                const int32_t got = static_cast<int32_t>(call(sym, args));
                const uint32_t at = call("___error", {});
                const int e = at && at != 0xDEADBEEFu ? memory.read<int32_t>(at) : -1;
                return std::make_pair(got, e);
            };
            // What is at a path: 'l' a link, 'd' a directory, 'f' a file, '-'.
            auto kind = [](const std::string& path) {
                struct stat st {};
                if (lstat(path.c_str(), &st) != 0) return '-';
                return S_ISLNK(st.st_mode) ? 'l' : S_ISDIR(st.st_mode) ? 'd' : 'f';
            };
            auto put = [](const std::string& path, const char* text) {
                if (FILE* fp = fopen(path.c_str(), "w")) {
                    fputs(text, fp);
                    fclose(fp);
                }
            };
            auto text_of = [](const std::string& path) {
                std::string s;
                if (FILE* fp = fopen(path.c_str(), "r")) {
                    char buf[64] = {};
                    s.assign(buf, fread(buf, 1, sizeof buf - 1, fp));
                    fclose(fp);
                }
                return s;
            };

            const char* tmp_env = getenv("TMPDIR");
            std::string root = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (root.back() != '/') root += '/';
            root += "ios32-homelinks-XXXXXX";
            if (!mkdtemp(root.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", root.c_str());
                return 1;
            }
            const std::string host = root + "/host", home = root + "/h",
                              bundle = root + "/apps/Real.app";
            mkdir(host.c_str(), 0755);
            mkdir((root + "/apps").c_str(), 0755);
            mkdir(bundle.c_str(), 0755);
            auto data_of = [&](const char* who) {
                return host + "/Documents/data/" + who;
            };
            const std::string one = data_of("probe.one"), two = data_of("probe.two");
            const std::string docs = home + "/Documents", real_docs = one + "/Documents";

            bridge.setGuestBundlePath(bundle);
            bridge.planGuestContainerAt(host, home);
            bridge.setGuestContainer("probe.one");
            num("a home is made (1)", bridge.guestHome() == home);
            num("...of links (1)",
                kind(docs) == 'l' && kind(home + "/Library") == 'l' &&
                    kind(home + "/tmp") == 'l' && kind(home + "/Real.app") == 'l' &&
                    kind(real_docs) == 'd');
            // Whatever a refusal that did not happen took away is put back, so
            // that each question is asked of a whole home.
            auto mend = [&] {
                if (kind(home) == '-') rename((root + "/h2").c_str(), home.c_str());
                const std::pair<const char*, std::string> links[] = {
                    {"/Documents", real_docs},
                    {"/Library", one + "/Library"},
                    {"/tmp", host + "/tmp/probe.one"},
                    {"/Real.app", bundle},
                };
                for (const auto& [leaf, to] : links) {
                    mkdir(to.c_str(), 0755);
                    if (kind(home + leaf) == 'f') unlink((home + leaf).c_str());
                    if (kind(home + leaf) == '-') symlink(to.c_str(), (home + leaf).c_str());
                }
                unlink((one + "/Library/ua").c_str());
                unlink((root + "/gone").c_str());
            };

            // ---- what a guest may do to them
            const uint32_t fm =
                send(bridge.handleFor((void*)objc_getClass("NSFileManager")), "defaultManager", {});
            const uint32_t err_at = scratch + 0x4000;
            typedef long (*MsgLong)(void*, SEL);
            typedef void* (*MsgObj)(void*, SEL);
            typedef void* (*MsgKey)(void*, SEL, void*);
            // The error a refusal left: its code, its domain and the errno
            // under it.
            auto refusal = [&] {
                void* err = bridge.objectFor(memory.read<uint32_t>(err_at));
                if (!err) return std::string("none");
                const long code = reinterpret_cast<MsgLong>(objc_msgSend)(err, sel_registerName("code"));
                CFStringRef domain = static_cast<CFStringRef>(
                    reinterpret_cast<MsgObj>(objc_msgSend)(err, sel_registerName("domain")));
                char name[128] = "?";
                if (domain) CFStringGetCString(domain, name, sizeof name, kCFStringEncodingUTF8);
                void* info = reinterpret_cast<MsgObj>(objc_msgSend)(err, sel_registerName("userInfo"));
                void* under = info ? reinterpret_cast<MsgKey>(objc_msgSend)(
                                         info, sel_registerName("objectForKey:"),
                                         (void*)CFSTR("NSUnderlyingError"))
                                   : nullptr;
                const long posix =
                    under ? reinterpret_cast<MsgLong>(objc_msgSend)(under, sel_registerName("code"))
                          : -1;
                return std::string(name) + " " + std::to_string(code) + " over " +
                       std::to_string(posix);
            };
            auto said = [&](const char* what, const std::string& v) {
                printf("  %-40s \"%s\"\n", what, v.c_str());
            };

            // ---- the device's own directories, asked how much room there is
            //
            // /var/mobile is on no Mac, and every device had it on the data
            // partition. An app asks its file system for the free space
            // before it unpacks a download, through statfs or through the
            // file manager, and reads no answer as no room. See
            // deviceDataDirectory. A directory the host has (/var) is the
            // host's to answer, and one no device had is still not there.
            {
                const uint32_t fs = scratch + 0x4800;
                auto mounted = [&](const char* path) {
                    memset(memory.host(fs), 0, 2168);
                    const auto [rc, e] = c_call("_statfs", {cstr(0, path), fs});
                    if (rc != 0) return "errno " + std::to_string(e);
                    const char* on = reinterpret_cast<const char*>(memory.host(fs + 88));
                    return std::string(on, strnlen(on, 64)) +
                           (memory.read<uint64_t>(fs + 8) ? ", with blocks" : ", with none");
                };
                said("statfs of /var/mobile", mounted("/var/mobile"));
                said("...of /private/var/mobile/Media/", mounted("/private/var/mobile/Media/"));
                said("...of /var/mobile/Applications", mounted("/var/mobile/Applications"));
                said("...of /var", mounted("/var"));
                said("...of /var/mobile/Nowhere", mounted("/var/mobile/Nowhere"));
                // The file manager's answer: a dictionary with a free size.
                auto room = [&](const char* sel, const char* path, bool with_error) {
                    std::vector<uint32_t> args = {str(path)};
                    if (with_error) args.push_back(0);
                    void* got = bridge.objectFor(send(fm, sel, args));
                    if (!got) return std::string("nil");
                    void* free_size = reinterpret_cast<MsgKey>(objc_msgSend)(
                        got, sel_registerName("objectForKey:"), (void*)CFSTR("NSFileSystemFreeSize"));
                    typedef long long (*MsgLongLong)(void*, SEL);
                    const long long bytes =
                        free_size ? reinterpret_cast<MsgLongLong>(objc_msgSend)(
                                        free_size, sel_registerName("longLongValue"))
                                  : -1;
                    return std::string(bytes > 0 ? "a free size" : "no free size");
                };
                said("the file system of /var/mobile",
                     room("attributesOfFileSystemForPath:error:", "/var/mobile", true));
                said("...of /private/var/mobile/Library",
                     room("attributesOfFileSystemForPath:error:", "/private/var/mobile/Library", true));
                said("...by its 2008 name",
                     room("fileSystemAttributesAtPath:", "/var/mobile", false));
                said("...of /var/mobile/Nowhere",
                     room("attributesOfFileSystemForPath:error:", "/var/mobile/Nowhere", true));
            }

            // ---- the device's media directory is the guest's own
            //
            // /var/mobile/Media was on every device, with DCIM in it, and an
            // app of iPhone OS 2 keeps a library there: it makes a directory
            // under DCIM, copies files in and lists them. Each guest has one
            // in its data directory, beside Documents and Library, and a path
            // that starts there is read as that -- in the C calls, and in a
            // constant string of the guest's, which is what the file manager
            // is handed. /var/mobile/Library is not moved: a jailbreak check
            // has to find it as absent as it was. IOS32_DEVICE_MEDIA=0 moves
            // nothing.
            {
                const std::string media = one + "/Media";
                num("mkdir under DCIM (1)",
                    c_call("_mkdir", {cstr(0, "/var/mobile/Media/DCIM/lib"), 0755}).first == 0 &&
                        kind(media + "/DCIM/lib") == 'd');
                put(media + "/DCIM/lib/one.pat", "1");
                num("...and a file in it is found (1)",
                    c_call("_access", {cstr(0, "/private/var/mobile/Media/DCIM/lib/one.pat"), 0})
                            .first == 0);
                const uint32_t dir = call("_opendir", {cstr(0, "/var/mobile/Media/DCIM/lib/")});
                num("...and the directory opens (1)", dir != 0 && dir != 0xDEADBEEFu);
                if (dir && dir != 0xDEADBEEFu) call("_closedir", {dir});
                num("/var/mobile/Library stays away (1)",
                    c_call("_access", {cstr(0, "/var/mobile/Library"), 0}).first != 0 &&
                        c_call("_access", {cstr(0, "/var/mobile/Media/../Library"), 0}).first != 0 &&
                        c_call("_mkdir", {cstr(0, "/var/mobile/MediaX"), 0755}).first != 0);
                // A constant string as a compiler lays it out: the class
                // word, the flags, the characters and how many.
                uint32_t next_constant = scratch + 0x5800;
                auto constant = [&](const std::string& text, bool wide) {
                    const uint32_t at = next_constant;
                    const uint32_t chars = at + 16;
                    next_constant += 16 + static_cast<uint32_t>((text.size() * 2 + 2 + 15) & ~15u);
                    for (size_t i = 0; i < text.size(); ++i) {
                        if (wide) memory.write<uint16_t>(chars + static_cast<uint32_t>(i) * 2,
                                                      static_cast<uint8_t>(text[i]));
                        else memory.write<uint8_t>(chars + static_cast<uint32_t>(i),
                                                static_cast<uint8_t>(text[i]));
                    }
                    memory.write<uint32_t>(at, 0);
                    memory.write<uint32_t>(at + 4, wide ? 0x7d0u : 0x7c8u);
                    memory.write<uint32_t>(at + 8, chars);
                    memory.write<uint32_t>(at + 12, static_cast<uint32_t>(text.size()));
                    return bridge.bindConstantString(at) ? at : 0u;
                };
                auto text_at = [&](uint32_t handle) {
                    auto s = static_cast<CFStringRef>(bridge.objectFor(handle));
                    char buf[PATH_MAX] = "?";
                    if (s) CFStringGetCString(s, buf, sizeof buf, kCFStringEncodingUTF8);
                    return std::string(buf);
                };
                const uint32_t library = constant("/var/mobile/Media/DCIM/", false);
                num("a constant path into it is moved (1)",
                    library && text_at(library) == media + "/DCIM/");
                num("...and one of two-byte units (1)",
                    text_at(constant("/private/var/mobile/Media", true)) == media);
                num("...and no other constant is (1)",
                    text_at(constant("/var/mobile/Library/Preferences", false)) ==
                            "/var/mobile/Library/Preferences" &&
                        text_at(constant("/var/mobile/Median", false)) == "/var/mobile/Median");
                // What the app does with it: a directory made on the
                // constant, a file copied in, and the directory listed.
                const std::string own = text_at(library) + "ioLibrary";
                const bool made_dir =
                    (send(fm, "createDirectoryAtPath:attributes:", {str(own), 0}) & 0xFF) == 1;
                put(own + "/first.pattern", "p");
                const uint32_t walk = send(fm, "enumeratorAtPath:", {str(own)});
                const uint32_t first = walk ? send(walk, "nextObject", {}) : 0;
                num("made on the constant, and listed (1)",
                    made_dir && first && text_at(first) == "first.pattern");
            }

            // ---- a path that climbs out of the bundle is in the home
            //
            // On a device the bundle was a directory beside Documents, and an
            // app changes to it once and opens "../Documents/settings.dat"
            // from then on, or puts "/../Documents/save.plist" on the end of
            // -bundlePath and hands it to Foundation. The bundle here is a
            // link, and the kernel takes `..` from where it leads: apps, where
            // the next app's settings.dat is the same file.
            {
                char was[PATH_MAX] = "/";
                if (!getcwd(was, sizeof was)) strcpy(was, "/");
                const std::string shared = root + "/apps/Documents";
                const std::string link = home + "/Real.app";
                auto written = [&](const char* leaf) {
                    return kind(real_docs + "/" + leaf) == 'f' && kind(shared) == '-';
                };
                auto c_write = [&](const std::string& path) {
                    const uint32_t f = call("_fopen", {cstr(0, path), cstr(1, "w")});
                    if (f && f != 0xDEADBEEFu) call("_fclose", {f});
                };
                std::string takes;
                for (const char* name :
                     {"writeToFile:atomically:", "fileExistsAtPath:", "archiveRootObject:toFile:",
                      "initWithContentsOfURL:", "stringByStandardizingPath",
                      "createSymbolicLinkAtPath:withDestinationPath:error:",
                      "cellForRowAtIndexPath:", "setValue:forKeyPath:", "destinationPath",
                      "stringByAppendingPathComponent:", "count"})
                    takes += selectorTakesPath(name) ? '1' : '0';
                said("selectors that take a path", takes);
                num("chdir to the bundle (1)", c_call("_chdir", {cstr(0, link)}).first == 0);
                c_write("../Documents/relative.dat");
                num("fopen of ../Documents/x (1)", written("relative.dat"));
                num("...and stat finds it there (1)",
                    c_call("_access", {cstr(0, "../Documents/relative.dat"), 0}).first == 0);
                {
                    const uint32_t f = call("_fopen", {cstr(0, "../Documents/relative.dat"), cstr(1, "r")});
                    const uint32_t g = call("_freopen", {cstr(0, "../Documents/again.dat"), cstr(1, "w"), f});
                    if (g) call("_fclose", {g});
                    const bool copied = c_call("_copyfile", {cstr(0, "../Documents/relative.dat"),
                                                             cstr(1, "../Documents/copied.dat"), 0, 8})
                                            .first == 0;
                    num("freopen and copyfile of one (1)",
                        g && copied && written("again.dat") && written("copied.dat"));
                    num("statvfs and chown of one (1)",
                        c_call("_statvfs", {cstr(0, "../Documents/again.dat"), scratch + 0x4800}).first == 0 &&
                            c_call("_chown", {cstr(0, "../Documents/again.dat"), 501, 501}).first == 0);
                }
                num("mkdir of ../Documents/x (1)",
                    c_call("_mkdir", {cstr(0, "../Documents/made"), 0755}).first == 0 &&
                        kind(real_docs + "/made") == 'd');
                c_write(link + "/../Documents/linked.dat");
                num("...of <bundle>/../Documents/x (1)", written("linked.dat"));
                c_write(bundle + "/../Documents/real.dat");
                num("...by the bundle's real path (1)", written("real.dat"));
                num("a climb inside is the kernel's (1)",
                    c_call("_access", {cstr(0, "Missing/../../Real.app"), 0}).first == 0 &&
                        c_call("_access", {cstr(0, "Missing/../."), 0}).first != 0);
                // The same through Foundation, which has the kernel's answer.
                const uint32_t bytes = send(bridge.handleFor((void*)objc_getClass("NSData")), "data", {});
                auto save = [&](const std::string& path) {
                    return (send(bytes, "writeToFile:atomically:", {str(path), 1}) & 0xFF) == 1;
                };
                num("writeToFile: of ../Documents/x (1)",
                    save("../Documents/relative.plist") && written("relative.plist"));
                num("...of <bundle>/../Documents/x (1)",
                    save(link + "/../Documents/linked.plist") && written("linked.plist"));
                num("...and it exists there (1)",
                    (send(fm, "fileExistsAtPath:", {str("../Documents/relative.plist")}) & 0xFF) == 1);
                num("copyItemAtPath:toPath: to one (1)",
                    (send(fm, "copyItemAtPath:toPath:error:",
                          {str(docs + "/linked.plist"), str(link + "/../Documents/copy.plist"), 0}) &
                     0xFF) == 1 && written("copy.plist"));
                const uint32_t urls = bridge.handleFor((void*)objc_getClass("NSURL"));
                const uint32_t up = send(send(urls, "fileURLWithPath:", {str(link)}),
                                         "URLByAppendingPathComponent:", {str("../Documents/url.plist")});
                num("writeToURL: of one (1)",
                    (send(bytes, "writeToURL:atomically:", {up, 1}) & 0xFF) == 1 && written("url.plist"));
                auto text_of_string = [&](uint32_t handle) {
                    auto s = static_cast<CFStringRef>(bridge.objectFor(handle));
                    char buf[PATH_MAX] = "?";
                    if (s) CFStringGetCString(s, buf, sizeof buf, kCFStringEncodingUTF8);
                    return std::string(buf);
                };
                num("standardised, it is Documents (1)",
                    text_of_string(send(str(link + "/../Documents"), "stringByStandardizingPath", {})) ==
                        docs);
                num("chdir to .. is the home (1)",
                    c_call("_chdir", {cstr(0, "..")}).first == 0 &&
                        c_call("_access", {cstr(0, "Documents/relative.dat"), 0}).first == 0);
                num("nothing was made beside the bundle (1)", kind(shared) == '-');
                if (chdir(was) != 0) fprintf(stderr, "error: could not go back to %s\n", was);
                for (const char* leaf : {"relative.dat", "again.dat", "copied.dat", "linked.dat", "real.dat",
                                         "relative.plist", "linked.plist", "copy.plist", "url.plist"})
                    unlink((real_docs + "/" + leaf).c_str());
                rmdir((real_docs + "/made").c_str());
            }

            put(real_docs + "/a.txt", "a");
            memory.write<uint32_t>(err_at, 0);
            num("a file in Documents moves (1)",
                (send(fm, "moveItemAtPath:toPath:error:",
                      {str(docs + "/a.txt"), str(docs + "/b.txt"), err_at}) & 0xFF) == 1 &&
                    kind(real_docs + "/b.txt") == 'f' && kind(real_docs + "/a.txt") == '-');
            // The move a store library makes of its old files: Documents with
            // a slash after it, into Library.
            memory.write<uint32_t>(err_at, 0);
            num("Documents moved: refused (1)",
                (send(fm, "moveItemAtPath:toPath:error:",
                      {str(docs + "/"), str(home + "/Library/ua/"), err_at}) & 0xFF) == 0);
            said("...with", refusal());
            num("...and the link is there (1)",
                kind(docs) == 'l' && kind(one + "/Library/ua") == '-');
            mend();
            memory.write<uint32_t>(err_at, 0);
            num("Documents removed: refused (1)",
                (send(fm, "removeItemAtPath:error:", {str(docs), err_at}) & 0xFF) == 0);
            said("...with", refusal());
            num("...and the link is there (1)", kind(docs) == 'l');
            mend();
            {
                CFStringRef p = CFStringCreateWithCString(nullptr, (home + "/Library").c_str(),
                                                          kCFStringEncodingUTF8);
                CFURLRef u = CFURLCreateWithFileSystemPath(nullptr, p, kCFURLPOSIXPathStyle, true);
                CFRelease(p);
                made.push_back(u);
                num("Library removed by URL: refused (1)",
                    (send(fm, "removeItemAtURL:error:", {bridge.handleFor((void*)u), 0}) &
                     0xFF) == 0 && kind(home + "/Library") == 'l');
                mend();
            }
            num("a file in Documents is removed (1)",
                (send(fm, "removeItemAtPath:error:", {str(docs + "/b.txt"), 0}) & 0xFF) == 1 &&
                    kind(real_docs + "/b.txt") == '-');

            // The same through the C calls.
            put(real_docs + "/c.txt", "c");
            {
                const auto got = c_call("_rename", {cstr(0, docs + "/c.txt"), cstr(1, docs + "/d.txt")});
                num("rename inside Documents (1)", got.first == 0 && kind(real_docs + "/d.txt") == 'f');
            }
            auto refused = [&](const char* what, const std::pair<int32_t, int>& got,
                               const std::string& entry, char was) {
                num(what, got.first == -1 && got.second == EPERM && kind(entry) == was);
                mend();
            };
            refused("rename of Library: EPERM (1)",
                    c_call("_rename", {cstr(0, home + "/Library"), cstr(1, root + "/gone")}),
                    home + "/Library", 'l');
            refused("rename onto Documents: EPERM (1)",
                    c_call("_rename", {cstr(0, docs + "/d.txt"), cstr(1, docs)}), docs, 'l');
            refused("unlink of tmp: EPERM (1)", c_call("_unlink", {cstr(0, home + "/tmp")}),
                    home + "/tmp", 'l');
            refused("remove of Documents/: EPERM (1)", c_call("_remove", {cstr(0, docs + "/")}),
                    docs, 'l');
            refused("unlink of the bundle: EPERM (1)",
                    c_call("_unlink", {cstr(0, home + "/Real.app")}), home + "/Real.app", 'l');
            // By the directory's own path, which a guest reads off realpath.
            refused("rmdir of the real tmp: EPERM (1)",
                    c_call("_rmdir", {cstr(0, host + "/tmp/probe.one")}), host + "/tmp/probe.one",
                    'd');
            refused("rename of the home: EPERM (1)",
                    c_call("_rename", {cstr(0, home), cstr(1, root + "/h2")}), home, 'd');
            put(real_docs + "/d.txt", "d");
            {
                const auto got = c_call("_unlink", {cstr(0, docs + "/d.txt")});
                num("unlink inside Documents (1)", got.first == 0 && kind(real_docs + "/d.txt") == '-');
            }

            // ---- what the next launch does with what was left
            // A directory where the Documents link was, as a guest that lost
            // the link and went on writing leaves it: a file the guest's
            // Documents has no name for, one it has, and a directory both
            // have.
            mend();
            put(real_docs + "/save.dat", "old");
            mkdir((real_docs + "/sub").c_str(), 0755);
            put(real_docs + "/sub/kept.txt", "kept");
            unlink(docs.c_str());
            mkdir(docs.c_str(), 0755);
            put(docs + "/left.txt", "left");
            put(docs + "/save.dat", "new");
            mkdir((docs + "/sub").c_str(), 0755);
            put(docs + "/sub/more.txt", "more");
            bridge.setGuestContainer("probe.one");
            num("left a directory: a home still (1)", bridge.guestHome() == home);
            num("...Documents is a link again (1)", kind(docs) == 'l');
            num("...what was left is in it (1)",
                text_of(real_docs + "/left.txt") == "left" &&
                    text_of(real_docs + "/sub/more.txt") == "more" &&
                    text_of(real_docs + "/sub/kept.txt") == "kept");
            num("...nothing is written over (1)", text_of(real_docs + "/save.dat") == "old");
            num("...the other is put aside (1)",
                text_of(one + "/Left in home/Documents/save.dat") == "new");

            // Left by one guest and found by the launch of another: it goes to
            // the guest that left it.
            if (kind(home + "/Library") == 'l') unlink((home + "/Library").c_str());
            mkdir((home + "/Library").c_str(), 0755);
            put(home + "/Library/theirs.txt", "theirs");
            bridge.setGuestContainer("probe.two");
            num("another guest's launch: a home (1)",
                bridge.guestHome() == home && kind(home + "/Library") == 'l');
            num("...to the guest that left it (1)",
                text_of(one + "/Library/theirs.txt") == "theirs" &&
                    kind(two + "/Library/theirs.txt") == '-');
            num("...and the links are the new one's (1)", [&] {
                char at[PATH_MAX] = {}, want[PATH_MAX] = {};
                return realpath((home + "/Library").c_str(), at) &&
                       realpath((two + "/Library").c_str(), want) && !strcmp(at, want);
            }());

            // Nobody's: no note of whose the home was. All of it is put aside,
            // and a file is as a directory is.
            unlink((home + ".id").c_str());
            if (kind(home + "/tmp") == 'l') unlink((home + "/tmp").c_str());
            mkdir((home + "/tmp").c_str(), 0755);
            put(home + "/tmp/whose.txt", "whose");
            if (kind(docs) == 'l') unlink(docs.c_str());
            put(docs, "a file");
            bridge.setGuestContainer("probe.two");
            num("nobody's: a home (1)",
                bridge.guestHome() == home && kind(home + "/tmp") == 'l' && kind(docs) == 'l');
            num("...put aside whole (1)",
                text_of(two + "/Left in home/tmp/whose.txt") == "whose" &&
                    text_of(two + "/Left in home/Documents") == "a file" &&
                    kind(host + "/tmp/probe.two/whose.txt") == '-');

            // And none at all: a file stands where the home belongs, or the
            // disk is full. Each says what to tell the person.
            auto text = [](const char* what, const std::string& said) { printf("  %-40s \"%s\"\n", what, said.c_str()); };
            put(root + "/f", "a file");
            bridge.planGuestContainerAt(host, root + "/f");
            text("a file in its place", bridge.setGuestContainer("probe.two"));
            num("...and no home (1)", bridge.guestHome().empty() && text_of(root + "/f") == "a file");
            CFErrorRef full = CFErrorCreate(nullptr, CFSTR("NSCocoaErrorDomain"), 640, nullptr);
            text("a full disk", ObjCBridge::whyNoHome(full));
            CFRelease(full);
            bridge.planGuestContainerAt(host, home);
            text("a home says nothing", bridge.setGuestContainer("probe.two"));

            // A standalone app (docs/standalone.md): the container is the
            // guest's own, laid out as the system lays one out, and what a
            // device kept outside it is in the host's directory in Library.
            const std::string whole = root + "/container";
            mkdir(whole.c_str(), 0755);
            mkdir((whole + "/Documents").c_str(), 0755);
            put(whole + "/Documents/save.dat", "a backup's");
            bridge.planGuestContainerAt(whole, root + "/w");
            bridge.setGuestHasTheContainer(true);
            bridge.setGuestContainer("probe.three");
            auto leads_to = [&](const char* leaf) {
                char at[PATH_MAX] = {}, want[PATH_MAX] = {};
                return realpath((root + "/w" + leaf).c_str(), at) &&
                       realpath((whole + leaf).c_str(), want) && !strcmp(at, want);
            };
            num("a standalone app's home is the container's three (1)",
                leads_to("/Documents") && leads_to("/Library") && leads_to("/tmp"));
            num("...with what a backup put there (1)",
                text_of(root + "/w/Documents/save.dat") == "a backup's");
            num("...and no directory named for the guest (1)",
                kind(whole + "/Documents/data") == '-' && kind(whole + "/tmp/probe.three") == '-');
            num("...nor a note of whose it is (1)",
                kind(home + ".id") == 'f' && kind(root + "/w.id") == '-');
            // What is left in it is the app's, with no note to say so.
            unlink((root + "/w/Documents").c_str());
            mkdir((root + "/w/Documents").c_str(), 0755);
            put(root + "/w/Documents/left.txt", "left");
            put(root + "/w/Documents/save.dat", "new");
            bridge.setGuestContainer("probe.three");
            num("...and what was left in it goes to the app (1)",
                kind(root + "/w/Documents") == 'l' && leads_to("/Documents") &&
                    text_of(whole + "/Documents/left.txt") == "left" &&
                    text_of(whole + "/Documents/save.dat") == "a backup's" &&
                    text_of(whole + "/Library/ios32/Left in home/Documents/save.dat") ==
                        "new");
            bridge.setGuestHasTheContainer(false);

            for (CFTypeRef o : made)
                if (o) CFRelease(o);
            // Everything under the directory this made, and nothing a link in
            // it leads to: links are removed, never followed.
            std::function<void(const std::string&)> clear = [&](const std::string& dir) {
                if (DIR* d = opendir(dir.c_str())) {
                    while (dirent* e = readdir(d)) {
                        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
                        const std::string at = dir + "/" + e->d_name;
                        if (kind(at) == 'd') clear(at);
                        else unlink(at.c_str());
                    }
                    closedir(d);
                }
                rmdir(dir.c_str());
            };
            clear(root);
            return 0;
        }

// Part of core/host/m32run.cpp: main's probe --guestpaths.
        if (do_guestpaths) {
            hdr("paths and URL strings as the guest reads them");
            // Two things a guest does arithmetic on, and so two things whose
            // exact spelling is part of the answer.
            //
            // The first is a path inside its own bundle. It is told the bundle
            // is at a short link, and takes that length off the front of what
            // NSBundle hands it to make a relative name -- so every answer
            // about the bundle has to begin with the link, the ones with a
            // directory or a localisation in them and the lists included.
            //
            // The second is a file URL's string, which the systems before iOS 7
            // spelled "file://localhost/..."; a guest of that age skips
            // sixteen characters of it and calls the rest a path.
            //
            // The link is made here, because the bridge makes one only on iOS:
            // a bundle of this probe's own in the temporary directory, and a
            // symbolic link beside it standing for the one a launch would make.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0500000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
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
                    printf("  %-30s declined\n", sym);
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const char* what, bool v) {
                printf("  %-30s %d\n", what, v ? 1 : 0);
            };
            auto said = [&](const char* what, const std::string& v) {
                printf("  %-30s \"%s\"\n", what, v.c_str());
            };
            // A string of the host's as the guest holds it, and back.
            std::vector<CFTypeRef> made;
            auto str = [&](const std::string& s) {
                CFStringRef cf =
                    CFStringCreateWithCString(nullptr, s.c_str(), kCFStringEncodingUTF8);
                made.push_back(cf);
                return bridge.handleFor((void*)cf);
            };
            auto host_text = [&](CFTypeRef o) {
                std::string s;
                if (!o || CFGetTypeID(o) != CFStringGetTypeID()) return s;
                char buf[2048];
                if (CFStringGetCString((CFStringRef)o, buf, sizeof buf, kCFStringEncodingUTF8))
                    s = buf;
                return s;
            };
            auto text = [&](uint32_t handle) {
                return host_text(handle && handle != 0xDEADBEEFu
                                     ? (CFTypeRef)bridge.objectFor(handle) : nullptr);
            };
            auto send = [&](uint32_t receiver, const char* sel, std::vector<uint32_t> args) {
                args.insert(args.begin(), {receiver, bridge.guestSelector(sel)});
                return call("_objc_msgSend", args);
            };

            // The bundle, another beside it, and the link.
            const char* tmp_env = getenv("TMPDIR");
            std::string root = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (root.back() != '/') root += '/';
            root += "ios32-guestpaths-XXXXXX";
            if (!mkdtemp(root.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", root.c_str());
                return 1;
            }
            const std::string real = root + "/Real.app", other = root + "/Other.app",
                              link = root + "/s";
            std::vector<std::string> files, dirs = {real, real + "/sub", real + "/en.lproj",
                                                    real + "/In.bundle", other, other + "/sub"};
            for (const std::string& d : dirs) mkdir(d.c_str(), 0755);
            for (const char* f : {"/Real.app/sub/b.txt", "/Real.app/sub/c.txt",
                                  "/Real.app/en.lproj/d.txt", "/Other.app/sub/b.txt",
                                  "/Real.app/a.mp3", "/Real.app/In.bundle/e.txt"}) {
                files.push_back(root + f);
                if (FILE* fp = fopen(files.back().c_str(), "w")) {
                    fputs("seven\n", fp);
                    fclose(fp);
                }
            }
            // An executable for it, named by its Info.plist, so that
            // -executablePath has something to answer.
            if (FILE* fp = fopen((real + "/Info.plist").c_str(), "w")) {
                fputs("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                      "<plist version=\"1.0\"><dict><key>CFBundleExecutable</key>"
                      "<string>Real</string><key>CFBundleIdentifier</key>"
                      "<string>probe.real</string></dict></plist>\n", fp);
                fclose(fp);
            }
            if (FILE* fp = fopen((real + "/Real").c_str(), "w")) {
                fputs("#!/bin/sh\n", fp);
                fclose(fp);
            }
            chmod((real + "/Real").c_str(), 0755);
            symlink("Real.app", link.c_str());
            bridge.setGuestBundlePath(real);
            bridge.showGuestBundleAt(link);
            const uint32_t bundle = bridge.handleFor(bridge.guestBundle());

            // What NSBundle answers with a directory or a localisation named.
            const std::string in_dir = text(send(
                bundle, "pathForResource:ofType:inDirectory:", {str("b"), str("txt"), str("sub")}));
            num("in a directory: short (1)", in_dir == link + "/sub/b.txt");
            num("...and it opens (1)", !in_dir.empty() && access(in_dir.c_str(), R_OK) == 0);
            num("for a localization: short (1)",
                text(send(bundle, "pathForResource:ofType:inDirectory:forLocalization:",
                          {str("d"), str("txt"), 0, str("en")})) == link + "/en.lproj/d.txt");
            num("a missing one: nil (1)",
                send(bundle, "pathForResource:ofType:inDirectory:forLocalization:",
                     {str("nothing"), str("txt"), 0, str("en")}) == 0);
            // The bundle path's length off the front, as the guest takes it.
            const std::string shown = text(send(bundle, "bundlePath", {}));
            num("less the bundle path (1)",
                shown == link && in_dir.size() > shown.size() &&
                    in_dir.substr(shown.size()) == "/sub/b.txt");
            // What NSBundle kept, a guest may keep without a retain.
            for (const char* sel : {"bundlePath", "bundleURL"}) {
                const uint32_t told = send(bundle, sel, {});
                bridge.sweepTransientHandles();
                num((std::string("a turn later: ") + sel + " (1)").c_str(),
                    told && bridge.objectFor(told) != nullptr && send(bundle, sel, {}) == told);
            }
            // Its code is what is running, whatever the host's NSBundle finds
            // in the executable. A bundle beside it has none.
            {
                const uint32_t slot = scratch + 0x100;
                auto yes = [&](uint32_t to, const char* sel, std::vector<uint32_t> args = {}) {
                    memory.write<uint32_t>(slot, 1);
                    return (send(to, sel, args) & 0xff) == 1 && memory.read<uint32_t>(slot) == 1;
                };
                num("the bundle is loaded (1)",
                    yes(bundle, "isLoaded") && yes(bundle, "load") && yes(bundle, "loadAndReturnError:", {slot}) &&
                        yes(bundle, "preflightAndReturnError:", {slot}));
                const uint32_t beside =
                    send(bridge.handleFor((void*)objc_getClass("NSBundle")), "bundleWithPath:", {str(other)});
                num("...one beside it is not (0)", yes(beside, "isLoaded"));
            }
            // Where the bundle's dictionary says its Info.plist is: a URL
            // under the same link, as the CFBundle of the guest's day put
            // there, and the same object by either way of asking for it.
            {
                const uint32_t info = send(bundle, "infoDictionary", {});
                const uint32_t url = send(info, "valueForKey:", {str("CFBundleInfoPlistURL")});
                CFTypeRef u = url && url != 0xDEADBEEFu ? (CFTypeRef)bridge.objectFor(url) : nullptr;
                const bool is_url = u && CFGetTypeID(u) == CFURLGetTypeID();
                num("Info.plist URL: a URL (1)", is_url);
                num("...its path: short (1)",
                    is_url && text(send(url, "path", {})) == link + "/Info.plist");
                num("...by its key: the same (1)",
                    is_url && send(bundle, "objectForInfoDictionaryKey:",
                                   {str("CFBundleInfoPlistURL")}) == url);
                num("...the file's keys too (1)",
                    text(send(info, "valueForKey:", {str("CFBundleIdentifier")})) == "probe.real");
            }
            // The executable under the same link, so that its parent's parent
            // is the directory the link is in -- the guest's own home, not the
            // one every guest bundle shares.
            {
                const std::string exe = text(send(bundle, "executablePath", {}));
                num("executablePath: short (1)", exe == link + "/Real");
                num("...two up is its home (1)",
                    exe.size() > link.size() &&
                        exe.substr(0, exe.rfind('/')) == link &&
                        link.substr(0, link.rfind('/')) == root);
                CFTypeRef eu = (CFTypeRef)bridge.objectFor(send(bundle, "executableURL", {}));
                std::string eu_path;
                if (eu && CFGetTypeID(eu) == CFURLGetTypeID()) {
                    char buf[2048];
                    if (CFURLGetFileSystemRepresentation((CFURLRef)eu, false, (UInt8*)buf, sizeof buf))
                        eu_path = buf;
                }
                num("executableURL: short (1)", eu_path == link + "/Real");
                num("...argv agrees (1)",
                    bridge.guestExecutablePath() == link + "/Real");
            }
            {
                CFTypeRef list = (CFTypeRef)bridge.objectFor(send(
                    bundle, "pathsForResourcesOfType:inDirectory:", {str("txt"), str("sub")}));
                bool ok = list && CFGetTypeID(list) == CFArrayGetTypeID() &&
                          CFArrayGetCount((CFArrayRef)list) == 2;
                if (ok) {
                    ok = host_text(CFArrayGetValueAtIndex((CFArrayRef)list, 0)) ==
                             link + "/sub/b.txt" &&
                         host_text(CFArrayGetValueAtIndex((CFArrayRef)list, 1)) ==
                             link + "/sub/c.txt";
                }
                num("a list: short, in order (1)", ok);
            }
            {
                CFTypeRef url = (CFTypeRef)bridge.objectFor(send(
                    bundle, "URLForResource:withExtension:subdirectory:",
                    {str("b"), str("txt"), str("sub")}));
                std::string path;
                if (url && CFGetTypeID(url) == CFURLGetTypeID()) {
                    CFStringRef p = CFURLCopyFileSystemPath((CFURLRef)url, kCFURLPOSIXPathStyle);
                    path = host_text(p);
                    if (p) CFRelease(p);
                }
                num("a URL: short (1)", path == link + "/sub/b.txt");
            }
            // A URL that is a name and a base, as a list's are and those of
            // the directories a bundle keeps: "name in base", or the whole
            // path of one that has no base. The name is the path that is
            // written of it unresolved, which a guest keeps as a sound's own.
            {
                auto shape = [&](uint32_t handle) -> std::string {
                    auto written = [](CFURLRef u) -> std::string {
                        char buf[2048];
                        return CFURLGetFileSystemRepresentation(u, false, (UInt8*)buf, sizeof buf)
                                   ? buf : "no path";
                    };
                    auto one = [&](CFTypeRef o) -> std::string {
                        if (!o || CFGetTypeID(o) != CFURLGetTypeID()) return "no URL";
                        CFURLRef base = CFURLGetBaseURL((CFURLRef)o);
                        const std::string s = written((CFURLRef)o);
                        return base ? s + " in " + written(base) : s;
                    };
                    CFTypeRef o = handle && handle != 0xDEADBEEFu
                                      ? (CFTypeRef)bridge.objectFor(handle) : nullptr;
                    if (!o || CFGetTypeID(o) != CFArrayGetTypeID()) return one(o);
                    std::set<std::string> each;
                    for (CFIndex i = 0; i < CFArrayGetCount((CFArrayRef)o); ++i)
                        each.insert(one(CFArrayGetValueAtIndex((CFArrayRef)o, i)));
                    std::string all;
                    for (const std::string& e : each) all += (all.empty() ? "" : ", ") + e;
                    return all;
                };
                const uint32_t cf = bridge.handleFor(bridge.guestCFBundle());
                num("a list of URLs: a base (1)",
                    shape(send(bundle, "URLsForResourcesWithExtension:subdirectory:",
                               {str("mp3"), 0})) == "a.mp3 in " + link);
                num("...in a directory (1)",
                    shape(send(bundle, "URLsForResourcesWithExtension:subdirectory:",
                               {str("txt"), str("sub")})) ==
                        "b.txt in " + link + "/sub, c.txt in " + link + "/sub");
                num("CFBundle's list: a base (1)",
                    shape(call("_CFBundleCopyResourceURLsOfType", {cf, str("mp3"), 0})) ==
                        "a.mp3 in " + link);
                num("...for a localization (1)",
                    shape(call("_CFBundleCopyResourceURLsOfTypeForLocalization",
                               {cf, str("txt"), 0, str("en")})) == "d.txt in " + link + "/en.lproj");
                num("CFBundle's one: whole (1)",
                    shape(call("_CFBundleCopyResourceURL", {cf, str("b"), str("txt"), str("sub")})) ==
                        link + "/sub/b.txt");
                const std::pair<const char*, const char*> kept[] = {
                    {"PrivateFrameworks", "Frameworks"},
                    {"SharedFrameworks", "SharedFrameworks"},
                    {"SharedSupport", "SharedSupport"},
                    {"BuiltInPlugIns", "PlugIns"},
                };
                bool by_cf = true, by_ns = true, by_path = true;
                for (const auto& [name, in] : kept) {
                    std::string sel = std::string(name);
                    sel[0] = static_cast<char>(tolower(sel[0]));
                    const std::string c = "_CFBundleCopy" + std::string(name) + "URL";
                    by_cf &= shape(call(c.c_str(), {cf})) == std::string(in) + " in " + link;
                    by_ns &= shape(send(bundle, (sel + "URL").c_str(), {})) ==
                             std::string(in) + " in " + link;
                    by_path &= text(send(bundle, (sel + "Path").c_str(), {})) == link + "/" + in;
                }
                num("the directories: CFBundle (1)", by_cf);
                num("...NSBundle (1)", by_ns);
                num("...as paths: short (1)", by_path);
                num("the support files: short (1)",
                    shape(call("_CFBundleCopySupportFilesDirectoryURL", {cf})) == link);
                num("an executable by name (1)",
                    shape(call("_CFBundleCopyAuxiliaryExecutableURL", {cf, str("Real")})) ==
                            "Real in " + link &&
                        shape(send(bundle, "URLForAuxiliaryExecutable:", {str("Real")})) ==
                            "Real in " + link &&
                        text(send(bundle, "pathForAuxiliaryExecutable:", {str("Real")})) ==
                            link + "/Real");
                // A bundle inside the guest's, opened by the path the guest
                // has of it: NSBundle resolves the link.
                const uint32_t inner = send(bridge.handleFor((void*)objc_getClass("NSBundle")),
                                            "bundleWithPath:", {str(link + "/In.bundle")});
                num("a bundle inside: short (1)",
                    text(send(inner, "bundlePath", {})) == link + "/In.bundle" &&
                        text(send(inner, "resourcePath", {})) == link + "/In.bundle" &&
                        shape(send(inner, "bundleURL", {})) == link + "/In.bundle");
                num("...what is in it (1)",
                    text(send(inner, "pathForResource:ofType:", {str("e"), str("txt")})) ==
                            link + "/In.bundle/e.txt" &&
                        shape(send(inner, "URLsForResourcesWithExtension:subdirectory:",
                                   {str("txt"), 0})) == "e.txt in " + link + "/In.bundle");
            }
            // A lookup with no name. NSBundle answers the first resource of
            // the type, and CFBundle the first resource there is when there
            // is no type either; a game makes its music players from the
            // second and a file URL of the answer. Nil was answered for any
            // nil name.
            {
                num("no name, a type (1)",
                    text(send(bundle, "pathForResource:ofType:", {0, str("mp3")})) ==
                        link + "/a.mp3");
                num("...a type nothing has (1)",
                    send(bundle, "pathForResource:ofType:", {0, str("ogg")}) == 0);
                const std::string any = text(send(bundle, "pathForResource:ofType:", {0, 0}));
                num("no name, no type (1)",
                    any.size() > link.size() + 1 &&
                        any.compare(0, link.size() + 1, link + "/") == 0 &&
                        access(any.c_str(), F_OK) == 0);
                auto url_path = [&](uint32_t handle) {
                    CFTypeRef url = handle && handle != 0xDEADBEEFu
                                        ? (CFTypeRef)bridge.objectFor(handle) : nullptr;
                    std::string path;
                    if (url && CFGetTypeID(url) == CFURLGetTypeID()) {
                        CFStringRef p2 = CFURLCopyFileSystemPath((CFURLRef)url, kCFURLPOSIXPathStyle);
                        path = host_text(p2);
                        if (p2) CFRelease(p2);
                    }
                    return path;
                };
                num("...as a URL, a type (1)",
                    url_path(send(bundle, "URLForResource:withExtension:", {0, str("mp3")})) ==
                        link + "/a.mp3");
                const std::string any_url =
                    url_path(send(bundle, "URLForResource:withExtension:", {0, 0}));
                num("...as a URL, no type (1)", !any_url.empty() && any_url == any);
                // And a name is still a name.
                num("a name and a type (1)",
                    text(send(bundle, "pathForResource:ofType:", {str("a"), str("mp3")})) ==
                        link + "/a.mp3");
            }
            {
                // Any other bundle is where it is: the link is the guest's own.
                typedef void* (*Msg1)(void*, SEL, void*);
                CFStringRef at =
                    CFStringCreateWithCString(nullptr, other.c_str(), kCFStringEncodingUTF8);
                made.push_back(at);
                void* second = reinterpret_cast<Msg1>(objc_msgSend)(
                    (void*)objc_getClass("NSBundle"), sel_registerName("bundleWithPath:"),
                    (void*)at);
                const std::string theirs = text(send(
                    bridge.handleFor(second), "pathForResource:ofType:inDirectory:",
                    {str("b"), str("txt"), str("sub")}));
                num("another bundle: as it was (1)",
                    second && theirs.size() > 10 &&
                        theirs.compare(theirs.size() - 20, 20, "/Other.app/sub/b.txt") == 0 &&
                        theirs.compare(0, link.size() + 1, link + "/") != 0);
            }

            // A file URL's string, to a guest linked before iOS 7.
            auto file_url = [&](const std::string& path) {
                CFStringRef p =
                    CFStringCreateWithCString(nullptr, path.c_str(), kCFStringEncodingUTF8);
                CFURLRef u = CFURLCreateWithFileSystemPath(nullptr, p, kCFURLPOSIXPathStyle, false);
                CFRelease(p);
                made.push_back(u);
                return u;
            };
            CFURLRef plain = file_url(files[0]);
            const uint32_t plain_h = bridge.handleFor((void*)plain);
            const std::string today = host_text(CFURLGetString(plain));
            const std::string era = "file://localhost" + files[0];
            num("today's is file:/// (1)", today == "file://" + files[0]);

            ios32::setFileURLsNameLocalhost(true);
            const uint32_t got = call("_CFURLGetString", {plain_h});
            num("CFURLGetString: localhost (1)", text(got) == era);
            num("...the same one twice (1)", got && call("_CFURLGetString", {plain_h}) == got);
            num("...and 16 in is the path (1)",
                text(got).size() > 16 && text(got).substr(16) == files[0]);
            num("absoluteString: localhost (1)", text(send(plain_h, "absoluteString", {})) == era);
            num("relativeString: localhost (1)", text(send(plain_h, "relativeString", {})) == era);
            {
                const uint32_t abs = call("_CFURLCopyAbsoluteURL", {plain_h});
                num("an absolute copy: same (1)", text(call("_CFURLGetString", {abs})) == era);
            }
            said("a space in the name",
                 text(call("_CFURLGetString",
                           {bridge.handleFor((void*)file_url("/tmp/a b.png"))})));
            // Handed back as a string, it is the same file: its path has no
            // host in it, the file is read through it, and its own string is
            // the one it was made from.
            {
                const uint32_t back = call("_CFURLCreateWithString", {0, got, 0});
                CFStringRef p = static_cast<CFStringRef>(
                    bridge.objectFor(call("_CFURLCopyFileSystemPath", {back, 0})));
                num("back via CF: the path (1)", host_text(p) == files[0]);
                const uint32_t ns = send(bridge.handleFor((void*)objc_getClass("NSURL")),
                                         "URLWithString:", {got});
                num("back via NSURL: the path (1)", text(send(ns, "path", {})) == files[0]);
                num("...its string unchanged (1)", text(send(ns, "absoluteString", {})) == era);
                num("...a file URL still (1)", (send(ns, "isFileURL", {}) & 0xFF) == 1);
                const uint32_t data = send(bridge.handleFor((void*)objc_getClass("NSData")),
                                           "dataWithContentsOfURL:", {ns});
                CFTypeRef bytes = data ? (CFTypeRef)bridge.objectFor(data) : nullptr;
                num("...and the file is read (1)",
                    bytes && CFGetTypeID(bytes) == CFDataGetTypeID() &&
                        CFDataGetLength((CFDataRef)bytes) == 6);
                const uint32_t again = send(bridge.handleFor((void*)objc_getClass("NSURL")),
                                            "fileURLWithPath:", {send(ns, "path", {})});
                num("...and its path makes one (1)", text(send(again, "absoluteString", {})) == era);
            }
            {
                // Nothing but a file URL with an empty host is respelled.
                CFStringRef s = CFSTR("http://example.invalid/a");
                CFURLRef web = CFURLCreateWithString(nullptr, s, nullptr);
                made.push_back(web);
                const uint32_t web_h = bridge.handleFor((void*)web);
                num("an http URL: as it was (1)",
                    text(call("_CFURLGetString", {web_h})) == "http://example.invalid/a" &&
                        text(send(web_h, "absoluteString", {})) == "http://example.invalid/a");
            }
            // And a guest of iOS 7 or later reads today's.
            ios32::setFileURLsNameLocalhost(false);
            num("linked later: file:/// (1)",
                text(call("_CFURLGetString", {plain_h})) == today &&
                    text(send(plain_h, "absoluteString", {})) == today);

            for (CFTypeRef o : made)
                if (o) CFRelease(o);
            unlink(link.c_str());
            for (const std::string& f : files) unlink(f.c_str());
            unlink((real + "/Info.plist").c_str());
            unlink((real + "/Real").c_str());
            for (auto d = dirs.rbegin(); d != dirs.rend(); ++d) rmdir(d->c_str());
            rmdir(root.c_str());
            return 0;
        }

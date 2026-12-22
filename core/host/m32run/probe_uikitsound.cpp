// Part of core/host/m32run.cpp: main's probe --uikitsound.
        if (do_uikitsound) {
            hdr("a sound asked of UIKit's own bundle");
            // UIKit.framework of the guest's years carried the keyboard's
            // click as Tock.aiff, and an app took it from there for its own
            // buttons: [[NSBundle bundleWithIdentifier:@"com.apple.UIKit"]
            // pathForResource:@"Tock" ofType:@"aiff"], a file URL of the
            // answer, AudioServicesCreateSystemSoundID. Today's framework
            // holds no sounds; the answer was nil and the URL made of it
            // raised. The click is in /System/Library/Audio/UISounds now, as
            // Tock.caf; see eraUIKitSoundFile.
            //
            // This host has neither a bundle of that identifier nor that
            // directory, so both are of the probe's making: a bundle in the
            // temporary directory whose Info.plist gives the identifier, made
            // before it is asked for, and whatever IPHONE_SIMULATOR_ROOT
            // names, which is where the check puts a Tock.caf of its own (or
            // nothing, to see the answer where the system has no such file).
            // Asked as a guest asks, by objc_msgSend, and the answer opened
            // as a guest opens it, by fopen.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC07C0000u, span = 0x8000u;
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
            auto url_path = [&](uint32_t handle) {
                CFTypeRef url = handle && handle != 0xDEADBEEFu
                                    ? (CFTypeRef)bridge.objectFor(handle) : nullptr;
                std::string path;
                if (url && CFGetTypeID(url) == CFURLGetTypeID()) {
                    CFStringRef p = CFURLCopyFileSystemPath((CFURLRef)url, kCFURLPOSIXPathStyle);
                    path = host_text(p);
                    if (p) CFRelease(p);
                }
                return path;
            };
            auto send = [&](uint32_t receiver, const char* sel, std::vector<uint32_t> args) {
                args.insert(args.begin(), {receiver, bridge.guestSelector(sel)});
                return call("_objc_msgSend", args);
            };
            // The first four bytes a guest's fopen and fread get of a path,
            // or "-" where it does not open.
            auto opened_as = [&](const std::string& path) {
                const uint32_t fp = call("_fopen", {cstr(0, path), cstr(1, "rb")});
                if (!fp || fp == 0xDEADBEEFu) return std::string("-");
                const uint32_t buf = scratch + 0x3000;
                memset(memory.host(buf), 0, 8);
                const uint32_t got = call("_fread", {buf, 1, 4, fp});
                call("_fclose", {fp});
                if (got != 4) return std::string("short");
                return std::string(reinterpret_cast<const char*>(memory.host(buf)), 4);
            };

            // The guest's own bundle, and the one that stands for UIKit's.
            const char* tmp_env = getenv("TMPDIR");
            std::string root = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (root.back() != '/') root += '/';
            root += "ios32-uikitsound-XXXXXX";
            if (!mkdtemp(root.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", root.c_str());
                return 1;
            }
            const std::string app = root + "/Real.app", uikit = root + "/UIKit.framework";
            mkdir(app.c_str(), 0755);
            mkdir(uikit.c_str(), 0755);
            const std::pair<std::string, const char*> plists[] = {
                {app + "/Info.plist", "probe.real"}, {uikit + "/Info.plist", "com.apple.UIKit"}};
            for (const auto& [path, identifier] : plists) {
                if (FILE* fp = fopen(path.c_str(), "w")) {
                    fprintf(fp, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                                "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key>"
                                "<string>%s</string></dict></plist>\n", identifier);
                    fclose(fp);
                }
            }
            // And a file it does hold, which is the bundle's own to answer.
            const std::string held = uikit + "/Held.txt";
            if (FILE* fp = fopen(held.c_str(), "w")) {
                fputs("seven\n", fp);
                fclose(fp);
            }
            bridge.setGuestBundlePath(app);
            const uint32_t mine = bridge.handleFor(bridge.guestBundle());
            typedef void* (*Msg1)(void*, SEL, void*);
            CFStringRef at = CFStringCreateWithCString(nullptr, uikit.c_str(), kCFStringEncodingUTF8);
            made.push_back(at);
            void* stands = reinterpret_cast<Msg1>(objc_msgSend)(
                (void*)objc_getClass("NSBundle"), sel_registerName("bundleWithPath:"), (void*)at);
            // Asked what it is, which is when it becomes one that can be found
            // by its identifier.
            typedef void* (*Msg0)(void*, SEL);
            if (stands)
                (void)reinterpret_cast<Msg0>(objc_msgSend)(stands,
                                                           sel_registerName("bundleIdentifier"));

            const uint32_t found = send(bridge.handleFor((void*)objc_getClass("NSBundle")),
                                        "bundleWithIdentifier:", {str("com.apple.UIKit")});
            num("UIKit's bundle, by its identifier (1)",
                stands && found && found != 0xDEADBEEFu && bridge.objectFor(found) == stands);

            const char* sys = getenv("IPHONE_SIMULATOR_ROOT");
            const std::string click =
                std::string(sys ? sys : "") + "/System/Library/Audio/UISounds/Tock.caf";
            const std::string path =
                text(send(found, "pathForResource:ofType:", {str("Tock"), str("aiff")}));
            num("Tock.aiff: the system's click (1)", path == click);
            num("...or nil (1)", path.empty());
            num("...which the guest's fopen opens (1)", !path.empty() && opened_as(path) == "caff");
            num("...by a URL too (1)",
                !path.empty() &&
                    url_path(send(found, "URLForResource:withExtension:",
                                  {str("Tock"), str("aiff")})) == click);
            num("...and with the type in the name (1)",
                !path.empty() &&
                    text(send(found, "pathForResource:ofType:", {str("Tock.aiff"), 0})) == click);
            // Nothing else is made up: a name the table does not have, and
            // the same name asked of the guest's own bundle.
            num("a name UIKit never held: nil (1)",
                send(found, "pathForResource:ofType:", {str("Tuck"), str("aiff")}) == 0);
            num("the guest's own bundle: nil (1)",
                send(mine, "pathForResource:ofType:", {str("Tock"), str("aiff")}) == 0);
            // And what the bundle holds is the bundle's own answer.
            {
                const std::string own =
                    text(send(found, "pathForResource:ofType:", {str("Held"), str("txt")}));
                const char kTail[] = "/UIKit.framework/Held.txt";
                num("a file it holds: its own answer (1)",
                    own.size() >= sizeof kTail - 1 &&
                        own.compare(own.size() - (sizeof kTail - 1), sizeof kTail - 1, kTail) == 0);
            }

            for (CFTypeRef o : made)
                if (o) CFRelease(o);
            unlink(held.c_str());
            for (const auto& [plist, identifier] : plists) unlink(plist.c_str());
            rmdir(app.c_str());
            rmdir(uikit.c_str());
            rmdir(root.c_str());
        }

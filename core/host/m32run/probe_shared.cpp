// Part of core/host/m32run.cpp: main's probe --shared.
        if (do_shared) {
            hdr("what an app shares with others and with other devices");
            // A preference suite, the directory of a group of apps and the store
            // in iCloud: first as the launcher's guest has them, then as an app
            // whose process is its own (docs/standalone.md) does. The system's
            // answers about a group and about iCloud are this probe's, so nothing
            // of a person's is asked for: it is of one group, and iCloud keeps a
            // store for it if the probe is told so.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC07B0000u, span = 0x8000u;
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
                for (size_t i = 0; i < args.size(); ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) {
                    printf("  %-60s declined\n", sym);
                    return 0u;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const char* what, long long v) { printf("  %-60s %lld\n", what, v); };
            auto say = [&](const char* what, const std::string& v) {
                printf("  %-60s \"%s\"\n", what, v.c_str());
            };
            std::vector<CFTypeRef> made;
            auto str = [&](const std::string& s) {
                made.push_back(CFStringCreateWithCString(nullptr, s.c_str(), kCFStringEncodingUTF8));
                return bridge.handleFor((void*)made.back());
            };
            auto send = [&](uint32_t receiver, const char* sel, std::vector<uint32_t> args = {}) {
                args.insert(args.begin(), {receiver, bridge.guestSelector(sel)});
                return call("_objc_msgSend", args);
            };
            auto text_of = [&](uint32_t string) -> std::string {
                const uint32_t utf8 = string ? send(string, "UTF8String") : 0;
                return utf8 && memory.isMapped(utf8)
                           ? reinterpret_cast<const char*>(memory.host(utf8)) : "nothing";
            };
            auto there = [](const std::string& at) {
                struct stat st {};
                return stat(at.c_str(), &st) == 0;
            };

            const char* tmp_env = getenv("TMPDIR");
            std::string root = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (root.back() != '/') root += '/';
            root += "ios32-shared-XXXXXX";
            if (!mkdtemp(root.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", root.c_str());
                return 1;
            }
            const std::string library = root + "/Library", prefs = library + "/Preferences";
            mkdir(library.c_str(), 0700);
            mkdir(prefs.c_str(), 0700);
            // Asked for once there are preferences of the guest's: until then the
            // name is the system's class, whose store on this Mac is a person's.
            uint32_t defaults = 0;
            auto prefer = [&](const std::string& domain) {
                ObjCBridge::setGuestPreferencesFile("com.example.probe", library, domain);
                defaults = call("_NSClassFromString", {str("NSUserDefaults")});
                Class c = defaults ? (Class)bridge.objectFor(defaults) : nil;
                if (c && !strcmp(class_getName(c), "Ios32UserDefaults")) return true;
                fprintf(stderr, "error: the guest's preferences are not its own\n");
                return false;
            };
            auto suite = [&](const std::string& name) {
                return send(send(defaults, "alloc"), "initWithSuiteName:", {name.empty() ? 0 : str(name)});
            };
            auto sets = [&](uint32_t store, const char* key, const char* value) {
                send(store, "setObject:forKey:", {str(value), str(key)});
            };
            auto reads = [&](uint32_t store, const char* key) {
                return text_of(send(store, "stringForKey:", {str(key)}));
            };

            printf("-- a suite, kept in a file\n");
            {
                const std::string name = "group.com.example.probe";
                if (!prefer("")) return 1;
                const uint32_t own = send(defaults, "standardUserDefaults");
                const uint32_t group = suite(name);
                sets(own, "level", "3");
                sets(group, "level", "7");
                say("the suite holds what was written to it", reads(group, "level"));
                say("...and the app's own store what was written there", reads(own, "level"));
                num("the suite is a file of its own (1)", there(prefs + "/" + name + ".plist"));
                say("another object for the suite reads what the first wrote", reads(suite(name), "level"));
                num("the app's identifier, and no name, are its own store (1)",
                    reads(suite("com.example.probe"), "level") == "3" && reads(suite(""), "level") == "3");
                sets(group, "of the group", "shared");
                say("what only the suite has is not in the app's own store", reads(own, "of the group"));
                send(own, "addSuiteNamed:", {str(name)});
                say("...and is found there once the suite is added", reads(own, "of the group"));
                say("...after the app's own", reads(own, "level"));
                num("...and is in the whole of it (1)",
                    text_of(send(send(own, "dictionaryRepresentation"), "objectForKey:",
                                 {str("of the group")})) == "shared");
                send(own, "removeSuiteNamed:", {str(name)});
                say("...and no longer once it is removed", reads(own, "of the group"));
                say("a name that leads out of the directory is the app's own store", reads(suite("../out"), "level"));
                if (!prefer("")) return 1;
                say("the next session reads the suite", reads(suite(name), "level"));
            }

            printf("-- a suite, kept by the system\n");
            {
                // Domains named by a path, where nothing of a person's is.
                const std::string own_domain = root + "/own", name = root + "/shared";
                auto domain_of = [&](const std::string& at) {
                    made.push_back(CFStringCreateWithCString(nullptr, at.c_str(), kCFStringEncodingUTF8));
                    return (CFStringRef)made.back();
                };
                const CFStringRef shared = domain_of(name), mine = domain_of(own_domain);
                auto host_reads = [&](CFStringRef domain) -> std::string {
                    CFTypeRef v = CFPreferencesCopyValue(CFSTR("level"), domain, kCFPreferencesCurrentUser,
                                                         kCFPreferencesAnyHost);
                    char text[64] = "nothing";
                    if (v && CFGetTypeID(v) == CFStringGetTypeID())
                        CFStringGetCString((CFStringRef)v, text, sizeof text, kCFStringEncodingUTF8);
                    if (v) CFRelease(v);
                    return text;
                };
                auto host_sets = [&](CFStringRef value) {
                    CFPreferencesSetValue(CFSTR("level"), value, shared, kCFPreferencesCurrentUser,
                                          kCFPreferencesAnyHost);
                    CFPreferencesSynchronize(shared, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
                };
                host_sets(CFSTR("another app's"));
                if (!prefer(own_domain)) return 1;
                const uint32_t own = send(defaults, "standardUserDefaults"), group = suite(name);
                say("what another app of the group kept is read", reads(group, "level"));
                sets(group, "level", "8");
                sets(own, "level", "4");
                say("what the guest sets in the suite is in the suite's domain", host_reads(shared));
                say("...and what it sets of its own in its own", host_reads(mine));
                host_sets(CFSTR("another app's again"));
                ObjCBridge::takePreferencesOthersChanged();
                say("back at the front, what the other app set is read", reads(group, "level"));
                for (CFStringRef domain : {shared, mine}) {
                    CFPreferencesSetValue(CFSTR("level"), nullptr, domain, kCFPreferencesCurrentUser,
                                          kCFPreferencesAnyHost);
                    CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
                }
                ObjCBridge::setGuestPreferencesFile("", "");
            }

            printf("-- a group's directory, and iCloud's store\n");
            {
                static std::string group_directory;
                static int asked;
                static bool icloud;
                static id empty;
                icloud = shared_icloud;
                group_directory = root + "/group";
                method_setImplementation(
                    class_getInstanceMethod(objc_getClass("NSFileManager"),
                                            sel_registerName("containerURLForSecurityApplicationGroupIdentifier:")),
                    (IMP)+[](id, SEL, CFStringRef group) -> CFURLRef {
                        ++asked;
                        if (!CFEqual(group, CFSTR("group.com.example.probe"))) return nullptr;
                        return (CFURLRef)CFAutorelease(CFURLCreateFromFileSystemRepresentation(
                            nullptr, (const UInt8*)group_directory.data(), (CFIndex)group_directory.size(), true));
                    });
                empty = (id)CFDictionaryCreate(nullptr, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
                const Class store = objc_getClass("NSUbiquitousKeyValueStore");
                method_setImplementation(class_getClassMethod(store, sel_registerName("defaultStore")),
                                         (IMP)+[](Class c, SEL) -> id {
                                             static const id one = class_createInstance(c, 0);
                                             return one;
                                         });
                method_setImplementation(
                    class_getInstanceMethod(store, sel_registerName("dictionaryRepresentation")),
                    (IMP)+[](id, SEL) -> id { return icloud ? empty : nil; });

                const std::string host = root + "/host", home = root + "/h", bundle = root + "/Real.app";
                mkdir(host.c_str(), 0755);
                mkdir(bundle.c_str(), 0755);
                bridge.setGuestBundlePath(bundle);
                bridge.planGuestContainerAt(host, home);
                bridge.setGuestContainer("com.example.probe");
                bridge.setEmbedded(true);
                const uint32_t files = send(call("_NSClassFromString", {str("NSFileManager")}), "defaultManager");
                auto directory = [&](const char* group) {
                    std::string at = text_of(send(send(files, "containerURLForSecurityApplicationGroupIdentifier:",
                                                       {str(group)}), "path"));
                    for (const auto& [from, to] : {std::pair{home, "<home>"}, std::pair{root, "<system>"}})
                        if (at.compare(0, from.size(), from) == 0) return to + at.substr(from.size());
                    return at;
                };
                auto store_class = [&] {
                    const uint32_t cls = call("_NSClassFromString", {str("NSUbiquitousKeyValueStore")});
                    return std::string(cls ? class_getName((Class)bridge.objectFor(cls)) : "none");
                };
                say("the launcher's guest: its group's directory", directory("group.com.example.probe"));
                num("...which the system was not asked for (0)", asked);
                say("...and its store in iCloud", store_class());
                actAsAStandaloneApp("com.example.probe.host", "com.example.probe.addon");
                say("an app of its own: its group's directory", directory("group.com.example.probe"));
                say("...a group its signature has not", directory("group.com.example.other"));
                say("...and its store in iCloud", store_class());
                bridge.setEmbedded(false);
            }
            for (CFTypeRef cf : made) CFRelease(cf);
            std::error_code ignored;
            std::filesystem::remove_all(root, ignored);
            return 0;
        }

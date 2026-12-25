// Part of core/host/m32run.cpp: main's probe --kvstore.
        if (do_kvstore) {
            hdr("the iCloud key-value store with no account");
            // NSUbiquitousKeyValueStore on a device with nobody signed in was
            // a file in the app's container: what was written was read back,
            // -dictionaryRepresentation was never nil, and nothing ever
            // arrived from outside. Foundation's own class, in a process with
            // no iCloud entitlement, keeps nothing. So the guest is given a
            // store of this side's, and this asks it what a guest asks: the
            // class by name, the shared store, each kind of value written and
            // read, the whole store as a dictionary, and the file.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0790000u, span = 0x8000u;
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
                    printf("  %-44s declined\n", sym);
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const char* what, long long v) {
                printf("  %-44s %lld\n", what, v);
            };
            auto say = [&](const char* what, const std::string& v) {
                printf("  %-44s \"%s\"\n", what, v.c_str());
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
            auto text_of = [&](uint32_t string) -> std::string {
                if (!string || string == 0xDEADBEEFu) return "(nil)";
                const uint32_t utf8 = send(string, "UTF8String", {});
                return utf8 && memory.isMapped(utf8)
                           ? reinterpret_cast<const char*>(memory.host(utf8)) : "(unreadable)";
            };
            // Whether anything is posted under the one name the class has.
            static int posted = 0;
            posted = 0;
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetLocalCenter(), &posted,
                [](CFNotificationCenterRef, void*, CFNotificationName, const void*,
                   CFDictionaryRef) { ++posted; },
                CFSTR("NSUbiquitousKeyValueStoreDidChangeExternallyNotification"), nullptr,
                CFNotificationSuspensionBehaviorDeliverImmediately);

            const uint32_t cls =
                call("_NSClassFromString", {str("NSUbiquitousKeyValueStore")});
            {
                void* c = cls && cls != 0xDEADBEEFu ? bridge.objectFor(cls) : nullptr;
                say("the class asked for by name is",
                    c ? class_getName(static_cast<Class>(c)) : "(none)");
            }
            const uint32_t store = send(cls, "defaultStore", {});
            num("the shared store is one object (1)",
                store && store == send(cls, "defaultStore", {}));
            {
                const uint32_t all = send(store, "dictionaryRepresentation", {});
                num("an empty store's dictionary is not nil", all != 0);
                num("...and is empty (0)", all ? send(all, "count", {}) : -1);
            }
            const uint32_t key = str("currentLoadout");
            num("a key nobody wrote reads as nil (0)", send(store, "objectForKey:", {key}));
            send(store, "setString:forKey:", {str("pistol"), key});
            say("a string written is read back", text_of(send(store, "stringForKey:", {key})));
            {
                // The question a preferences plugin asks for "has this key?".
                const uint32_t all = send(store, "dictionaryRepresentation", {});
                const uint32_t keys = all ? send(all, "allKeys", {}) : 0;
                num("...and the dictionary's keys hold it (1)",
                    keys ? send(keys, "containsObject:", {key}) & 0xff : -1);
            }
            num("...as an array it is nil (0)", send(store, "arrayForKey:", {key}));
            // A long long is two words, r2 and r3, and the key is on the stack.
            send(store, "setLongLong:forKey:", {0x9abcdef0u, 0x12345678u, str("big")});
            {
                const uint32_t lo = send(store, "longLongForKey:", {str("big")});
                const uint32_t hi = probe.cpu().r[1];
                printf("  %-44s 0x%08x%08x\n", "a long long written is read back", hi, lo);
            }
            {
                const double d = 2.5;
                uint32_t words[2];
                memcpy(words, &d, sizeof d);
                send(store, "setDouble:forKey:", {words[0], words[1], str("ratio")});
                words[0] = send(store, "doubleForKey:", {str("ratio")});
                words[1] = probe.cpu().r[1];
                double back = 0;
                memcpy(&back, words, sizeof back);
                printf("  %-44s %.2f\n", "a double written is read back", back);
            }
            send(store, "setBool:forKey:", {1, str("seen")});
            num("a bool written is read back (1)",
                send(store, "boolForKey:", {str("seen")}) & 0xff);
            {
                const uint32_t arr = send(send(call("_objc_getClass",
                                                    {[&] {
                                                        const uint32_t at = scratch + 0x1000;
                                                        memcpy(memory.host(at), "NSArray", 8);
                                                        return at;
                                                    }()}),
                                               "arrayWithObject:", {str("one")}),
                                          "self", {});
                send(store, "setArray:forKey:", {arr, str("list")});
                const uint32_t back = send(store, "arrayForKey:", {str("list")});
                num("an array written is read back (1)", back ? send(back, "count", {}) : -1);
                send(store, "setObject:forKey:", {arr, str("thing")});
                num("...and an object, by objectForKey: (1)",
                    send(store, "objectForKey:", {str("thing")}) != 0);
            }
            num("the store holds what was written (6)",
                send(send(store, "dictionaryRepresentation", {}), "count", {}));
            send(store, "removeObjectForKey:", {str("seen")});
            num("a key removed reads as nil (0)", send(store, "objectForKey:", {str("seen")}));
            num("synchronize answers YES (1)", send(store, "synchronize", {}) & 0xff);

            // The file. The harness has no container, so the store above was
            // memory alone; it is told a file as setGuestContainer tells a
            // guest's, and the next ask for the shared store is over it.
            const char* tmp_env = getenv("TMPDIR");
            std::string root = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (root.back() != '/') root += '/';
            root += "ios32-kvstore-XXXXXX";
            if (!mkdtemp(root.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", root.c_str());
                return 1;
            }
            const std::string dir = root + "/SyncedPreferences", file = dir + "/probe.one.plist";
            auto there = [](const std::string& path) {
                struct stat st {};
                return stat(path.c_str(), &st) == 0;
            };
            ObjCBridge::setGuestKeyValueStoreFile(file);
            const uint32_t filed = send(cls, "defaultStore", {});
            num("a guest with a container has its own (1)", filed && filed != store);
            num("...which starts empty (0)",
                send(send(filed, "dictionaryRepresentation", {}), "count", {}));
            num("...with no file until it writes (0)", there(dir));
            send(filed, "setString:forKey:", {str("rifle"), key});
            num("a write makes the file (1)", there(file));
            // The next session's store, over the same file.
            ObjCBridge::setGuestKeyValueStoreFile(file);
            const uint32_t next = send(cls, "defaultStore", {});
            num("the next session's store is another (1)", next && next != filed);
            say("...and reads what the last one wrote",
                text_of(send(next, "stringForKey:", {key})));
            ObjCBridge::setGuestKeyValueStoreFile("");
            num("nothing was ever posted (0)", posted);

            CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetLocalCenter(),
                                                    &posted);
            unlink(file.c_str());
            rmdir(dir.c_str());
            rmdir(root.c_str());

            // The other store a guest has, asked the one question the two
            // share. -[NSUserDefaults dictionaryRepresentation] answered a
            // dictionary the caller could write to, and a guest does: one
            // archives it to a file, reads the archive back and sends the
            // result -setValue:forKey:, which is only answered if the
            // archive says the dictionary was mutable. The guest's own
            // defaults class, made without a container, so memory alone.
            printf("-- the preferences, as a dictionary\n");
            const uint32_t prefs_cls = call("_NSClassFromString", {str("Ios32UserDefaults")});
            const uint32_t prefs =
                prefs_cls && prefs_cls != 0xDEADBEEFu
                    ? send(send(prefs_cls, "alloc", {}), "init", {}) : 0;
            num("the guest's preferences can be made (1)", prefs && prefs != 0xDEADBEEFu);
            if (prefs && prefs != 0xDEADBEEFu) {
                const uint32_t level = str("level"), extra = str("extra");
                send(prefs, "setObject:forKey:", {str("seven"), level});
                const uint32_t rep = send(prefs, "dictionaryRepresentation", {});
                say("the preferences' dictionary holds a key set",
                    text_of(rep ? send(rep, "objectForKey:", {level}) : 0));
                // Written to as a guest writes to it.
                if (rep) send(rep, "setValue:forKey:", {str("added"), extra});
                say("...and a key written into it is kept",
                    text_of(rep ? send(rep, "objectForKey:", {extra}) : 0));
                num("...which the preferences do not see (0)",
                    send(prefs, "objectForKey:", {extra}));
                num("...nor the next dictionary asked for (0)",
                    send(send(prefs, "dictionaryRepresentation", {}), "objectForKey:",
                         {extra}));
                // Through an archive and back, as the guest's file goes.
                const uint32_t fresh = send(prefs, "dictionaryRepresentation", {});
                const uint32_t data =
                    send(call("_NSClassFromString", {str("NSKeyedArchiver")}),
                         "archivedDataWithRootObject:", {fresh});
                const uint32_t back =
                    data && data != 0xDEADBEEFu
                        ? send(call("_NSClassFromString", {str("NSKeyedUnarchiver")}),
                               "unarchiveObjectWithData:", {data}) : 0;
                say("archived and read back it holds the key",
                    text_of(back ? send(back, "objectForKey:", {level}) : 0));
                if (back) send(back, "setValue:forKey:", {str("later"), extra});
                say("...and is still one to write into",
                    text_of(back ? send(back, "objectForKey:", {extra}) : 0));
            }

            // What an earlier session left in the preferences file. A
            // dictionary or an array read back from it is the defaults' own:
            // mutable, nested ones included, and the same object each time
            // it is asked for. A guest keeps -objectForKey:'s answer as its
            // settings and writes into it at every save, and hands it back
            // with -setObject:forKey: when it wants it on disk. The harness
            // has no container, so it names a file as setGuestContainer
            // names a guest's, with a session's worth of values in it.
            printf("-- the preferences an earlier session left\n");
            std::string home = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (home.back() != '/') home += '/';
            home += "ios32-prefs-XXXXXX";
            if (!mkdtemp(home.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", home.c_str());
                return 1;
            }
            const std::string library = home + "/Library",
                              prefs_dir = library + "/Preferences",
                              prefs_file = prefs_dir + "/probe.two.plist";
            mkdir(library.c_str(), 0700);
            mkdir(prefs_dir.c_str(), 0700);
            {
                // { settings = { first = yes }; records = { a = 1 };
                //   packs = { done = ( one ) }; name = player }
                auto cfstr = [](const char* s) {
                    return CFStringCreateWithCString(nullptr, s, kCFStringEncodingUTF8);
                };
                auto dict1 = [&](const char* k, CFTypeRef v) {
                    CFStringRef key = cfstr(k);
                    CFDictionaryRef d = CFDictionaryCreate(
                        nullptr, (const void**)&key, (const void**)&v, 1,
                        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
                    CFRelease(key);
                    return d;
                };
                CFStringRef yes = cfstr("yes"), one = cfstr("1"), first = cfstr("one"),
                            player = cfstr("player");
                CFArrayRef done = CFArrayCreate(nullptr, (const void**)&first, 1,
                                                &kCFTypeArrayCallBacks);
                CFDictionaryRef settings = dict1("first", yes), records = dict1("a", one),
                                packs = dict1("done", done);
                CFStringRef keys[] = {cfstr("settings"), cfstr("records"), cfstr("packs"),
                                      cfstr("name")};
                CFTypeRef values[] = {settings, records, packs, player};
                CFDictionaryRef root_dict = CFDictionaryCreate(
                    nullptr, (const void**)keys, (const void**)values, 4,
                    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
                CFDataRef bytes = CFPropertyListCreateData(
                    nullptr, root_dict, kCFPropertyListBinaryFormat_v1_0, 0, nullptr);
                FILE* f = bytes ? fopen(prefs_file.c_str(), "wb") : nullptr;
                if (f) {
                    fwrite(CFDataGetBytePtr(bytes), 1,
                           static_cast<size_t>(CFDataGetLength(bytes)), f);
                    fclose(f);
                }
                num("a preferences file is there to read (1)", f != nullptr);
                if (bytes) CFRelease(bytes);
                for (CFTypeRef cf : {(CFTypeRef)root_dict, (CFTypeRef)settings,
                                     (CFTypeRef)records, (CFTypeRef)packs, (CFTypeRef)done,
                                     (CFTypeRef)yes, (CFTypeRef)one, (CFTypeRef)first,
                                     (CFTypeRef)player, (CFTypeRef)keys[0],
                                     (CFTypeRef)keys[1], (CFTypeRef)keys[2],
                                     (CFTypeRef)keys[3]}) {
                    CFRelease(cf);
                }
            }
            auto session = [&]() -> uint32_t {
                ObjCBridge::setGuestPreferencesFile("probe.two", library);
                const uint32_t made_one =
                    prefs_cls && prefs_cls != 0xDEADBEEFu
                        ? send(send(prefs_cls, "alloc", {}), "init", {}) : 0;
                return made_one == 0xDEADBEEFu ? 0 : made_one;
            };
            auto count_of = [&](uint32_t container) -> long long {
                return container && container != 0xDEADBEEFu
                           ? static_cast<long long>(send(container, "count", {})) : -1;
            };
            if (const uint32_t second = session()) {
                const uint32_t k_settings = str("settings"), k_records = str("records"),
                               k_packs = str("packs"), k_first = str("first"),
                               k_done = str("done");
                say("a string an earlier session left is read",
                    text_of(send(second, "stringForKey:", {str("name")})));
                // The settings, written as a guest's save writes them.
                const uint32_t settings = send(second, "objectForKey:", {k_settings});
                if (settings) send(settings, "setValue:forKey:", {str("no"), k_first});
                say("a dictionary read back is written into",
                    text_of(send(send(second, "objectForKey:", {k_settings}),
                                 "objectForKey:", {k_first})));
                num("...and is the same object each time (1)",
                    settings && settings == send(second, "objectForKey:", {k_settings}) &&
                        settings == send(second, "dictionaryForKey:", {k_settings}));
                // By the typed read, and with the other spelling of a write.
                const uint32_t records = send(second, "dictionaryForKey:", {k_records});
                if (records) send(records, "setObject:forKey:", {str("2"), str("b")});
                num("...by -dictionaryForKey: too (2)",
                    count_of(send(second, "dictionaryForKey:", {k_records})));
                // An array inside a dictionary: the containers all the way down.
                const uint32_t inner =
                    send(send(second, "objectForKey:", {k_packs}), "objectForKey:", {k_done});
                if (inner) send(inner, "addObject:", {str("two")});
                num("an array inside one takes another member (2)",
                    count_of(send(send(second, "objectForKey:", {k_packs}),
                                  "objectForKey:", {k_done})));
                // Handed back: kept, not copied, and written to the file.
                send(second, "setObject:forKey:", {settings, k_settings});
                num("handed back it is still the one kept (1)",
                    settings && settings == send(second, "objectForKey:", {k_settings}));
                // A dictionary the guest sets this session is a copy of the
                // guest's, as it was: not the guest's object, and not one to
                // write into.
                const uint32_t mine = settings ? send(settings, "mutableCopy", {}) : 0;
                if (mine && mine != 0xDEADBEEFu) {
                    send(second, "setObject:forKey:", {mine, str("fresh")});
                    const uint32_t fresh = send(second, "objectForKey:", {str("fresh")});
                    num("a dictionary set this session is a copy (1)",
                        fresh && fresh != mine);
                    if (fresh) send(fresh, "setValue:forKey:", {str("x"), str("added")});
                    num("...which is not written into (0)",
                        fresh ? send(fresh, "objectForKey:", {str("added")}) : -1);
                }

                // The next session reads what this one's containers held.
                const uint32_t third = session();
                num("the next session's preferences are another (1)",
                    third && third != second);
                const uint32_t settings3 = send(third, "objectForKey:", {k_settings});
                say("...and read what was written into the dictionary",
                    text_of(settings3 ? send(settings3, "objectForKey:", {k_first}) : 0));
                num("...and into the array inside one (2)",
                    count_of(send(send(third, "objectForKey:", {k_packs}), "objectForKey:",
                                  {k_done})));
                // A value no preference can hold, put into the container:
                // the file is written without it, and with the rest.
                const uint32_t null_obj =
                    send(call("_NSClassFromString", {str("NSNull")}), "null", {});
                if (settings3) {
                    send(settings3, "setObject:forKey:", {null_obj, str("nothing")});
                    send(settings3, "setValue:forKey:", {str("kept"), str("beside")});
                }
                send(third, "setObject:forKey:", {settings3, k_settings});
                const uint32_t fourth = session();
                const uint32_t settings4 =
                    fourth ? send(fourth, "objectForKey:", {k_settings}) : 0;
                say("a value beside one no preference holds is kept",
                    text_of(settings4 ? send(settings4, "objectForKey:", {str("beside")})
                                      : 0));
                num("...and that one is left out of the file (0)",
                    settings4 ? send(settings4, "objectForKey:", {str("nothing")}) : -1);
                num("...which still has every key (5)",
                    fourth ? count_of(send(fourth, "persistentDomainForName:",
                                           {str("probe.two")}))
                           : -1);
            } else {
                num("the guest's preferences can be made over a file (1)", 0);
            }

            // The same store kept by the system, as a standalone app's is
            // (docs/standalone.md): in a domain the preferences daemon writes,
            // here one named by a path in the temporary directory. Others
            // write there too -- a framework in the process, the Settings app
            // -- and neither side may lose the other's keys.
            printf("-- the preferences, kept in the system's domain\n");
            const std::string dom = home + "/domain", dom_file = dom + ".plist";
            CFStringRef domain = CFStringCreateWithCString(nullptr, dom.c_str(),
                                                           kCFStringEncodingUTF8);
            made.push_back(domain);
            auto host_set = [&](const char* key, const char* value) {
                CFStringRef k = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8);
                CFStringRef v = value ? CFStringCreateWithCString(nullptr, value,
                                                                  kCFStringEncodingUTF8)
                                      : nullptr;
                CFPreferencesSetValue(k, v, domain, kCFPreferencesCurrentUser,
                                      kCFPreferencesAnyHost);
                CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser,
                                         kCFPreferencesAnyHost);
                CFRelease(k);
                if (v) CFRelease(v);
            };
            auto host_reads = [&](const char* key) -> std::string {
                CFStringRef k = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8);
                CFTypeRef v = CFPreferencesCopyValue(k, domain, kCFPreferencesCurrentUser,
                                                     kCFPreferencesAnyHost);
                CFRelease(k);
                char text[64] = "nothing";
                if (v && CFGetTypeID(v) == CFStringGetTypeID())
                    CFStringGetCString((CFStringRef)v, text, sizeof text, kCFStringEncodingUTF8);
                else if (v)
                    snprintf(text, sizeof text, "something else");
                if (v) CFRelease(v);
                return text;
            };
            host_set("kept by a device", "a save");
            ObjCBridge::setGuestPreferencesFile("probe.two", library, dom);
            // The shared ones, which are what the guest is told of a change by.
            const uint32_t own = prefs_cls && prefs_cls != 0xDEADBEEFu
                                     ? send(prefs_cls, "standardUserDefaults", {}) : 0;
            if (own && own != 0xDEADBEEFu) {
                auto guest_reads = [&](const char* key) {
                    return text_of(send(own, "stringForKey:", {str(key)}));
                };
                auto guest_sets = [&](const char* key, const char* value) {
                    send(own, "setObject:forKey:", {str(value), str(key)});
                };
                say("what a device kept there is read", guest_reads("kept by a device"));
                guest_sets("level", "3");
                say("what the guest sets is in the domain", host_reads("level"));
                host_set("a framework's", "its own");
                guest_sets("level", "4");
                say("a framework's key is there after the guest's next write",
                    host_reads("a framework's"));
                say("...which the guest is not told of yet", guest_reads("a framework's"));
                host_set("volume", "loud");
                host_set("kept by a device", nullptr);
                ObjCBridge::takePreferencesOthersChanged();
                say("back at the front, what others set is read", guest_reads("volume"));
                num("...and what they removed is gone (0)",
                    send(own, "objectForKey:", {str("kept by a device")}));
                host_set("volume", "quiet");
                send(own, "synchronize", {});
                say("and so it is synchronised", guest_reads("volume"));
                send(own, "removeObjectForKey:", {str("volume")});
                say("what the guest removes leaves the domain", host_reads("volume"));
                say("...and nothing else does", host_reads("level"));
                struct stat st{};
                num("the guest's file is not written (0)",
                    stat((prefs_dir + "/probe.two.plist").c_str(), &st) == 0 &&
                        st.st_mtime > 0 && [&] {
                            CFURLRef url = CFURLCreateFromFileSystemRepresentation(
                                nullptr, (const UInt8*)prefs_file.c_str(),
                                static_cast<CFIndex>(prefs_file.size()), false);
                            CFReadStreamRef in = CFReadStreamCreateWithFile(nullptr, url);
                            CFPropertyListRef list = nullptr;
                            if (in && CFReadStreamOpen(in))
                                list = CFPropertyListCreateWithStream(nullptr, in, 0, 0, nullptr,
                                                                      nullptr);
                            const bool has = list && CFDictionaryContainsKey(
                                                         (CFDictionaryRef)list, CFSTR("level"));
                            if (list) CFRelease(list);
                            if (in) CFRelease(in);
                            CFRelease(url);
                            return has;
                        }());
            } else {
                num("the guest's preferences can be made in a domain (1)", 0);
            }
            {
                CFArrayRef keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser,
                                                           kCFPreferencesAnyHost);
                if (keys) {
                    CFPreferencesSetMultiple(nullptr, keys, domain, kCFPreferencesCurrentUser,
                                             kCFPreferencesAnyHost);
                    CFRelease(keys);
                }
                CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            }
            unlink(dom_file.c_str());
            ObjCBridge::setGuestPreferencesFile("", "");
            unlink(prefs_file.c_str());
            rmdir(prefs_dir.c_str());
            rmdir(library.c_str());
            rmdir(home.c_str());
            for (CFTypeRef cf : made) CFRelease(cf);
        }

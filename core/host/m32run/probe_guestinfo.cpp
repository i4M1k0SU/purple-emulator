// Part of core/host/m32run.cpp: main's probe --guestinfo.
        if (do_guestinfo) {
            hdr("a bundle's Info.plist, read on the guest's device");
            // A key of an Info.plist may be written for one device or one
            // platform -- `key~ipad`, `key-iphoneos` -- and a bundle answers
            // with those folded into the plain key for the device it is on.
            // The guest's bundle is a real bundle in this process, whose
            // device is not the guest's. So a bundle is made here with keys
            // of each kind and asked about, as a guest asks, once told it is
            // an iPad and once a phone: through -objectForInfoDictionaryKey:,
            // -infoDictionary and CoreFoundation's two calls. Then as the
            // launcher would tell it, from the family it names and the device
            // under it -- see guestRunsAsPadFor, whose whole table is printed
            // first.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC07A0000u, span = 0x8000u;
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
                    printf("  %-44s declined\n", sym);
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            // CoreFoundation's calls, which this image does not import: asked
            // of the bridge that answers them.
            auto cf = [&](const char* sym, const std::vector<uint32_t>& args) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = scratch + 0x7000;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().lr() = 0;
                std::string serr;
                if (!bridge.cg().call(sym, probe, memory, bridge, &serr)) {
                    printf("  %-44s declined\n", sym);
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const char* what, long v) { printf("  %-44s %ld\n", what, v); };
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
            // A string of the host's behind a handle, or what stands there.
            auto text = [&](uint32_t handle) -> std::string {
                if (!handle) return "(nil)";
                if (handle == 0xDEADBEEFu) return "(declined)";
                CFTypeRef o = (CFTypeRef)bridge.objectFor(handle);
                if (!o || CFGetTypeID(o) != CFStringGetTypeID()) return "(not a string)";
                char buf[256] = {};
                CFStringGetCString((CFStringRef)o, buf, sizeof buf, kCFStringEncodingUTF8);
                return buf;
            };
            // An array's strings, joined, or what stands there.
            auto list = [&](uint32_t handle) -> std::string {
                if (!handle) return "(nil)";
                if (handle == 0xDEADBEEFu) return "(declined)";
                CFTypeRef o = (CFTypeRef)bridge.objectFor(handle);
                if (!o || CFGetTypeID(o) != CFArrayGetTypeID()) return "(not an array)";
                std::string joined;
                for (CFIndex i = 0; i < CFArrayGetCount((CFArrayRef)o); ++i) {
                    char buf[128] = {};
                    CFTypeRef e = CFArrayGetValueAtIndex((CFArrayRef)o, i);
                    if (CFGetTypeID(e) == CFStringGetTypeID())
                        CFStringGetCString((CFStringRef)e, buf, sizeof buf,
                                           kCFStringEncodingUTF8);
                    joined += (joined.empty() ? "" : " ") + std::string(buf);
                }
                return joined;
            };

            const char* tmp_env = getenv("TMPDIR");
            std::string root = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (root.back() != '/') root += '/';
            root += "ios32-guestinfo-XXXXXX";
            if (!mkdtemp(root.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", root.c_str());
                return 1;
            }
            const std::string app = root + "/Pad.app";
            mkdir(app.c_str(), 0755);
            if (FILE* fp = fopen((app + "/Info.plist").c_str(), "w")) {
                fputs("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                      "<plist version=\"1.0\"><dict>"
                      "<key>CFBundleExecutable</key><string>Pad</string>"
                      "<key>CFBundleIdentifier</key><string>probe.pad</string>"
                      // Both devices, a universal app's. The fold reads no
                      // family: what each ask below is answered with is the
                      // device the guest is told it is on.
                      "<key>UIDeviceFamily</key><array><integer>1</integer>"
                      "<integer>2</integer></array>"
                      // Only the suffixed forms, and one for each device.
                      "<key>UISupportedInterfaceOrientations~ipad</key><array>"
                      "<string>UIInterfaceOrientationLandscapeLeft</string>"
                      "<string>UIInterfaceOrientationLandscapeRight</string></array>"
                      "<key>UISupportedInterfaceOrientations~iphone</key><array>"
                      "<string>UIInterfaceOrientationPortrait</string></array>"
                      // The plain form and two more particular ones.
                      "<key>NSMainNibFile</key><string>Plain</string>"
                      "<key>NSMainNibFile~ipad</key><string>Pad</string>"
                      "<key>NSMainNibFile-iphoneos~ipad</key><string>PadOS</string>"
                      // The platform's alone, and another platform's.
                      "<key>UILaunchImageFile-iphoneos</key><string>LaunchOS</string>"
                      "<key>UILaunchImageFile-macos</key><string>LaunchMac</string>"
                      // A device neither guest is, and a name that only looks
                      // suffixed.
                      "<key>ProbeOnly~ipod</key><string>pod</string>"
                      "<key>probe-key~custom</key><string>kept</string>"
                      "</dict></plist>\n", fp);
                fclose(fp);
            }
            bridge.setGuestBundlePath(app);
            const uint32_t bundle = bridge.handleFor(bridge.guestBundle());
            // The bundle CFBundleGetMainBundle answers a guest with.
            const uint32_t cf_bundle = bridge.handleFor(bridge.guestCFBundle());
            // Every key of a dictionary that carries a device or a platform.
            auto suffixed = [&](uint32_t dict) -> long {
                CFTypeRef o = dict && dict != 0xDEADBEEFu ? (CFTypeRef)bridge.objectFor(dict)
                                                          : nullptr;
                if (!o || CFGetTypeID(o) != CFDictionaryGetTypeID()) return -1;
                const CFIndex n = CFDictionaryGetCount((CFDictionaryRef)o);
                std::vector<const void*> keys(static_cast<size_t>(n));
                CFDictionaryGetKeysAndValues((CFDictionaryRef)o, keys.data(), nullptr);
                long found = 0;
                for (const void* k : keys) {
                    char buf[128] = {};
                    CFStringGetCString((CFStringRef)k, buf, sizeof buf, kCFStringEncodingUTF8);
                    const std::string key = buf;
                    for (const char* s : {"~ipad", "~iphone", "~ipod", "-iphoneos", "-macos"})
                        if (key.size() >= strlen(s) &&
                            key.compare(key.size() - strlen(s), strlen(s), s) == 0)
                            ++found;
                }
                return found;
            };
            auto ask = [&](const char* who, bool pad) {
                ios32::setGuestIsPad(pad);
                printf("  -- %s\n", who);
                const uint32_t key = str("UISupportedInterfaceOrientations");
                say("objectForInfoDictionaryKey: orientations",
                    list(send(bundle, "objectForInfoDictionaryKey:", {key})));
                say("...the main nib",
                    text(send(bundle, "objectForInfoDictionaryKey:", {str("NSMainNibFile")})));
                say("...the launch image",
                    text(send(bundle, "objectForInfoDictionaryKey:",
                              {str("UILaunchImageFile")})));
                say("...a key with no such form",
                    text(send(bundle, "objectForInfoDictionaryKey:", {str("ProbeOnly")})));
                const uint32_t info = send(bundle, "infoDictionary", {});
                say("infoDictionary: orientations",
                    list(info ? send(info, "objectForKey:", {key}) : 0));
                num("...keys still carrying a suffix (0)", suffixed(info));
                say("...a name that only looks suffixed",
                    text(info ? send(info, "objectForKey:", {str("probe-key~custom")}) : 0));
                say("...and the identifier, untouched",
                    text(info ? send(info, "objectForKey:", {str("CFBundleIdentifier")}) : 0));
                num("...one object however often asked (1)",
                    info && info == send(bundle, "infoDictionary", {}));
                say("CFBundleGetValueForInfoDictionaryKey",
                    list(cf("_CFBundleGetValueForInfoDictionaryKey", {cf_bundle, key})));
                const uint32_t cf_info = cf("_CFBundleGetInfoDictionary", {cf_bundle});
                num("CFBundleGetInfoDictionary is the same (1)", cf_info && cf_info == info);
                // And it is the bundle's own dictionary, which a guest may write
                // to, as a device's could be: an SDK's plugin puts its key
                // there for the SDK to find. What is written is what each
                // route then answers, and the object is still the one.
                const uint32_t wrote = str(pad ? "written on an iPad" : "written on a phone");
                const uint32_t written = str("ProbeWritten");
                if (info) send(info, "setValue:forKey:", {wrote, written});
                say("a key the guest wrote: objectForKey:",
                    text(info ? send(info, "objectForKey:", {written}) : 0));
                say("...objectForInfoDictionaryKey:",
                    text(send(bundle, "objectForInfoDictionaryKey:", {written})));
                say("...CFBundleGetValueForInfoDictionaryKey",
                    text(cf("_CFBundleGetValueForInfoDictionaryKey", {cf_bundle, written})));
                const uint32_t cf_after = cf("_CFBundleGetInfoDictionary", {cf_bundle});
                say("...CFBundleGetInfoDictionary",
                    text(cf_after ? send(cf_after, "objectForKey:", {written}) : 0));
                num("...and it is still the one object (1)",
                    info && info == send(bundle, "infoDictionary", {}) && info == cf_after);
            };
            // Who is told an iPad: by the family a bundle names and the device
            // under it. A phone under it decides it as iPad-only did, for
            // every family, which is the whole of what the phone sees of this.
            {
                struct Family { const char* what; bool pad, phone; };
                const Family families[] = {
                    {"a bundle that names no device", false, false},
                    {"a phone app", false, true},
                    {"an iPad-only app", true, false},
                    {"a universal app", true, true},
                };
                printf("  %-44s %s\n", "runs as an iPad", "on a phone, on an iPad");
                bool phone_is_pad_only = true;
                for (const Family& f : families) {
                    const bool on_phone = ios32::guestRunsAsPadFor(f.pad, f.phone, false);
                    const bool on_pad = ios32::guestRunsAsPadFor(f.pad, f.phone, true);
                    printf("  %-44s %d %d\n", f.what, on_phone, on_pad);
                    if (on_phone != (f.pad && !f.phone)) phone_is_pad_only = false;
                }
                num("...on a phone, iPad-only alone (1)", phone_is_pad_only);
            }
            ask("told it is an iPad", true);
            ask("told it is a phone", false);
            // And this bundle, universal, as the launcher tells it on each.
            ask("a universal app on an iPad", ios32::guestRunsAsPadFor(true, true, true));
            ask("a universal app on a phone", ios32::guestRunsAsPadFor(true, true, false));

            unlink((app + "/Info.plist").c_str());
            rmdir(app.c_str());
            rmdir(root.c_str());
            for (CFTypeRef cf : made) CFRelease(cf);
        }

// Part of core/host/m32run.cpp: main's probe --keychain.
        if (do_keychain) {
            hdr("the system's keychain, for a guest whose process this is");
            // A standalone app (docs/standalone.md) has the system's keychain,
            // which the host hands over as its four calls. Here the four are
            // this probe's own and write down what they are asked: a person's
            // keychain is on this Mac, and nothing of the suite's goes near it.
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
                for (size_t i = 0; i < args.size(); ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) {
                    printf("  %-44s declined\n", sym);
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const char* what, long long v) { printf("  %-60s %lld\n", what, v); };

            // What the last call was asked, and what it is to answer.
            static std::string asked;
            static CFDictionaryRef query, changes;
            static bool has_place;
            static CFTypeRef answer;
            static int32_t status;
            auto keep = [](const char* which, const void* q, const void* c, const void** result) {
                asked += which;
                query = q ? CFDictionaryCreateCopy(nullptr, (CFDictionaryRef)q) : nullptr;
                changes = c ? CFDictionaryCreateCopy(nullptr, (CFDictionaryRef)c) : nullptr;
                has_place = result != nullptr;
                // The Create rule: what is handed over is the caller's to release.
                if (result && answer) *result = CFRetain(answer);
                return status;
            };
            static const auto kept = keep;
            static const ObjCBridge::Keychain fake = {
                [](const void* q, const void** r) { return kept("copy ", q, nullptr, r); },
                [](const void* q, const void** r) { return kept("add ", q, nullptr, r); },
                [](const void* q, const void* c) { return kept("update ", q, c, nullptr); },
                [](const void* q) { return kept("delete ", q, nullptr, nullptr); },
            };

            // A query as a wrapper of the day makes one, with a password whose
            // bytes are the guest's own memory, and a value no property list has.
            const char* const secret = "a secret";
            memcpy(memory.host(scratch + 0x100), secret, 8);
            CFDataRef data = CFDataCreateWithBytesNoCopy(
                nullptr, (const UInt8*)memory.host(scratch + 0x100), 8, kCFAllocatorNull);
            CFMutableDictionaryRef item = CFDictionaryCreateMutable(
                nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            CFDictionarySetValue(item, CFSTR("class"), CFSTR("genp"));
            CFDictionarySetValue(item, CFSTR("acct"), CFSTR("somebody"));
            CFDictionarySetValue(item, CFSTR("v_Data"), data);
            CFDictionarySetValue(item, CFSTR("u_AuthCtx"), kCFNull);
            CFMutableDictionaryRef change = CFDictionaryCreateMutable(
                nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            CFDictionarySetValue(change, CFSTR("acct"), CFSTR("somebody else"));
            const uint32_t q = bridge.handleFor((void*)item), c = bridge.handleFor((void*)change);
            const uint32_t place = scratch + 0x40;
            auto word = [&] { return memory.read<uint32_t>(place); };
            auto same = [&](CFDictionaryRef d, CFStringRef key, CFTypeRef want) {
                CFTypeRef v = d ? CFDictionaryGetValue(d, key) : nullptr;
                return v && CFEqual(v, want);
            };

            // Without it: the store that forgets, which is this harness's.
            num("without it nothing is found (-25300)",
                (int32_t)call("_SecItemCopyMatching", {q, place}));
            num("...and nobody was asked (0)", (long long)asked.size());

            bridge.setGuestKeychain(&fake);
            // Not a small string or a number: one of those has no count to read.
            UInt8 bytes[64] = {7};
            answer = CFDataCreate(nullptr, bytes, sizeof bytes);
            status = 0;
            memory.write<uint32_t>(place, 0xFFFFFFFFu);
            num("a search is the system's to answer (0)",
                (int32_t)call("_SecItemCopyMatching", {q, place}));
            num("...asked once, of a search (1)", asked == "copy ");
            num("...with the guest's words in it (1)", same(query, CFSTR("class"), CFSTR("genp")) &&
                                                          same(query, CFSTR("acct"), CFSTR("somebody")));
            num("...and what is no property list as it is (1)",
                query && CFDictionaryGetValue(query, CFSTR("u_AuthCtx")) == kCFNull);
            CFDataRef sent = query ? (CFDataRef)CFDictionaryGetValue(query, CFSTR("v_Data")) : nullptr;
            memcpy(memory.host(scratch + 0x100), "XXXXXXXX", 8);
            num("...its bytes out of the guest's reach (1)",
                sent && CFDataGetLength(sent) == 8 && !memcmp(CFDataGetBytePtr(sent), secret, 8));
            num("the guest is handed the very answer (1)",
                word() && bridge.objectFor(word()) == (void*)answer);
            // The handle's own references stay for the session; the guest's
            // goes as it is given back, and the ledger has no other of it.
            const CFIndex handed = CFGetRetainCount(answer);
            call("_CFRelease", {word()});
            num("...with a reference of its own to give back (1)",
                handed - CFGetRetainCount(answer));
            num("...and no other (0)", bridge.guestMayRelease(answer));

            asked.clear();
            status = -25299;
            num("what the system refuses is refused (-25299)", (int32_t)call("_SecItemAdd", {q, 0}));
            num("...and no place for an answer is made up (1)", asked == "add " && !has_place);
            asked.clear();
            status = 0;
            num("a change is the system's too (0)", (int32_t)call("_SecItemUpdate", {q, c}));
            num("...of what, and to what (1)",
                asked == "update " && same(query, CFSTR("acct"), CFSTR("somebody")) &&
                    same(changes, CFSTR("acct"), CFSTR("somebody else")));
            asked.clear();
            num("and so is taking one away (0)", (int32_t)call("_SecItemDelete", {q}));
            num("...of the same words (1)",
                asked == "delete " && same(query, CFSTR("acct"), CFSTR("somebody")));

            asked.clear();
            memory.write<uint32_t>(place, 0xFFFFFFFFu);
            num("what is no query is told so (-50)", (int32_t)call("_SecItemCopyMatching", {0, place}));
            num("...with its place left as it was (1)", word() == 0xFFFFFFFFu);
            num("...a change to nothing too (-50)", (int32_t)call("_SecItemUpdate", {q, 0}));
            num("...and the system is not asked (0)", (long long)asked.size());
            status = -34018;
            num("a group that is not the app's is the system's no (-34018)",
                (int32_t)call("_SecItemCopyMatching", {q, place}));
            bridge.setGuestKeychain(nullptr);
        }

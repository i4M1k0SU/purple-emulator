// Part of core/host/m32run.cpp: main's probe --keychain-refs.
        if (do_keychain_refs) {
            hdr("keys and certificates of a guest's own keychain");
            // The launcher's store for a guest, in a directory of this probe's
            // own: the Mac's keychain is asked nothing.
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
            const char* tmp_env = getenv("TMPDIR");
            std::string root = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (root.back() != '/') root += '/';
            root += "ios32-keychain-XXXXXX";
            if (!mkdtemp(root.data())) return 1;
            auto launch = [&](const char* who) {
                ObjCBridge::openGuestKeychainForProbe(who, root + "/" + who + "/Keychain");
            };
            launch("probe.one");

            const uint32_t place = scratch + 0x40, second = scratch + 0x44;
            auto word = [&](uint32_t at) { return memory.read<uint32_t>(at); };
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> int32_t {
                memory.write<uint32_t>(place, 0xFFFFFFFFu);
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                for (size_t i = 4; i < args.size(); ++i)
                    memory.write<uint32_t>(scratch + 0x7000 + uint32_t(i - 4) * 4, args[i]);
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return -1;
                return (int32_t)probe.cpu().r[0];
            };
            auto num = [&](const char* what, long long v) { printf("  %-62s %lld\n", what, v); };
            using Pairs = std::vector<std::pair<CFTypeRef, CFTypeRef>>;
            auto dict = [&](const Pairs& pairs) {
                CFMutableDictionaryRef d = CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                                                                     &kCFTypeDictionaryValueCallBacks);
                for (const auto& [k, v] : pairs) CFDictionarySetValue(d, k, v);
                return bridge.handleFor((void*)d);
            };
            auto got = [&] { return word(place) ? (CFTypeRef)bridge.objectFor(word(place)) : nullptr; };
            auto kind = [&](CFTypeRef v) {
                if (!v) return std::string("nothing");
                const CFTypeID t = CFGetTypeID(v);
                return std::string(t == SecKeyGetTypeID()           ? "a key"
                                   : t == SecCertificateGetTypeID() ? "a certificate"
                                   : t == CFDictionaryGetTypeID()   ? "a dictionary"
                                   : t == CFDataGetTypeID()         ? "data"
                                                                    : "something else");
            };
            auto text = [&](const char* what, const std::string& v) { printf("  %-62s %s\n", what, v.c_str()); };
            auto bytesOf = [](CFTypeRef key) {
                return key && CFGetTypeID(key) == SecKeyGetTypeID()
                           ? SecKeyCopyExternalRepresentation((SecKeyRef)key, nullptr) : nullptr;
            };
            auto count = [&](CFStringRef cls) -> long long {
                call("_SecItemCopyMatching", {dict({{kSecClass, cls}, {kSecMatchLimit, kSecMatchLimitAll},
                                                    {kSecReturnAttributes, kCFBooleanTrue}}), place});
                CFTypeRef all = got();
                return all && CFGetTypeID(all) == CFArrayGetTypeID() ? CFArrayGetCount((CFArrayRef)all) : 0;
            };
            const int bits = 1024;
            CFNumberRef size = CFNumberCreate(nullptr, kCFNumberIntType, &bits);
            CFDataRef open_tag = CFDataCreate(nullptr, (const UInt8*)"the public one", 14);
            CFDataRef secret_tag = CFDataCreate(nullptr, (const UInt8*)"the private one", 15);
            CFDataRef peer_tag = CFDataCreate(nullptr, (const UInt8*)"a server's", 10);
            auto half = [&](CFTypeRef tag) {
                return (CFTypeRef)bridge.objectFor(dict({{kSecAttrIsPermanent, kCFBooleanTrue},
                                                         {kSecAttrApplicationTag, tag}}));
            };

            num("a pair of keys is made (0)",
                call("_SecKeyGeneratePair",
                     {dict({{kSecAttrKeyType, kSecAttrKeyTypeRSA}, {kSecAttrKeySizeInBits, size},
                            {kSecPublicKeyAttrs, half(open_tag)}, {kSecPrivateKeyAttrs, half(secret_tag)}}),
                      place, second}));
            CFTypeRef open = got(), secret = word(second) ? (CFTypeRef)bridge.objectFor(word(second)) : nullptr;
            text("...and handed over", kind(open) + ", " + kind(secret));
            num("...both of them kept (2)", count(kSecClassKey));
            CFDataRef open_bytes = bytesOf(open), secret_bytes = bytesOf(secret);

            const uint32_t by_tag = dict({{kSecClass, kSecClassKey}, {kSecAttrApplicationTag, open_tag},
                                          {kSecAttrKeyType, kSecAttrKeyTypeRSA}, {kSecReturnRef, kCFBooleanTrue}});
            num("the public one is found by its tag (0)", call("_SecItemCopyMatching", {by_tag, place}));
            CFTypeRef found = got();
            CFDataRef found_bytes = bytesOf(found);
            text("...as", kind(found));
            num("...and is that key (1)", open_bytes && found_bytes && CFEqual(open_bytes, found_bytes));
            const uint32_t by_other = dict({{kSecClass, kSecClassKey}, {kSecAttrApplicationTag, secret_tag},
                                            {kSecReturnRef, kCFBooleanTrue}});
            call("_SecItemCopyMatching", {by_other, place});
            CFTypeRef private_found = got();
            CFDataRef private_bytes = bytesOf(private_found);
            num("the private one too (1)", secret_bytes && private_bytes && CFEqual(secret_bytes, private_bytes));
            {
                CFDataRef plain = CFDataCreate(nullptr, (const UInt8*)"a secret", 8);
                CFDataRef sealed = found && kind(found) == "a key"
                    ? SecKeyCreateEncryptedData((SecKeyRef)found, kSecKeyAlgorithmRSAEncryptionPKCS1, plain, nullptr)
                    : nullptr;
                CFDataRef back = sealed && kind(private_found) == "a key"
                    ? SecKeyCreateDecryptedData((SecKeyRef)private_found, kSecKeyAlgorithmRSAEncryptionPKCS1, sealed,
                                                nullptr)
                    : nullptr;
                num("...and it reads what the public one wrote (1)", back && CFEqual(back, plain));
            }

            // A server's public key, as an app of the day adds one: its bytes,
            // with no word of which half it is, for a name that lasts.
            const Pairs peer = {{kSecClass, kSecClassKey}, {kSecAttrKeyType, kSecAttrKeyTypeRSA},
                                {kSecAttrApplicationTag, peer_tag}, {kSecValueData, open_bytes},
                                {kSecReturnPersistentRef, kCFBooleanTrue}};
            num("a key is added by its bytes (0)", call("_SecItemAdd", {dict(peer), place}));
            CFTypeRef name = got();
            text("...for", kind(name));
            num("...of twelve bytes that say its class (1)",
                name && CFGetTypeID(name) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)name) == 12 &&
                    !memcmp(CFDataGetBytePtr((CFDataRef)name), "keys", 4));
            num("...once (-25299)", call("_SecItemAdd", {dict(peer), place}));
            CFTypeRef const lasting = name ? name : (CFTypeRef)kCFNull;
            const uint32_t by_name = dict({{kSecValuePersistentRef, lasting},
                                           {kSecAttrKeyType, kSecAttrKeyTypeRSA}, {kSecReturnRef, kCFBooleanTrue}});
            num("the name finds it (0)", call("_SecItemCopyMatching", {by_name, place}));
            const uint32_t peer_key = word(place);
            text("...as", kind(got()));
            num("...which a call that takes a key takes: 128 bytes a block (128)",
                call("_SecKeyGetBlockSize", {peer_key}));
            // This harness has no SecKeyEncrypt and says -4 of a key; what is
            // no key gets no further than the question.
            memory.write<uint32_t>(scratch + 0x80, 128);
            num("encrypting with a key gets as far as the call (-4)",
                call("_SecKeyEncrypt", {peer_key, 1, scratch + 0x100, 8, scratch + 0x200, scratch + 0x80}));
            memory.write<uint32_t>(scratch + 0x80, 128);
            num("...and with a dictionary it is refused (-50)",
                call("_SecKeyEncrypt", {by_name, 1, scratch + 0x100, 8, scratch + 0x200, scratch + 0x80}));

            num("bytes that are no key are kept (0)",
                call("_SecItemAdd", {dict({{kSecClass, kSecClassKey}, {kSecAttrApplicationTag, CFSTR("no key")},
                                           {kSecValueData, open_tag}}), 0}));
            num("...and found (0)",
                call("_SecItemCopyMatching", {dict({{kSecClass, kSecClassKey}, {kSecAttrApplicationTag, CFSTR("no key")},
                                                    {kSecReturnRef, kCFBooleanTrue}}), place}));
            text("...as", kind(got()));

            const Pairs password = {{kSecClass, kSecClassGenericPassword}, {kSecAttrAccount, CFSTR("somebody")},
                                    {kSecValueData, peer_tag}};
            call("_SecItemAdd", {dict(password), 0});
            auto asked = [&](Pairs more) {
                more.insert(more.end(), {{kSecClass, kSecClassGenericPassword}, {kSecAttrAccount, CFSTR("somebody")}});
                call("_SecItemCopyMatching", {dict(more), place});
                return got();
            };
            text("a password's data, its reference, its lasting name",
                 kind(asked({{kSecReturnData, kCFBooleanTrue}})) + ", " +
                     kind(asked({{kSecReturnRef, kCFBooleanTrue}})) + ", " +
                     kind(asked({{kSecReturnPersistentRef, kCFBooleanTrue}})));
            CFTypeRef two = asked({{kSecReturnData, kCFBooleanTrue}, {kSecReturnPersistentRef, kCFBooleanTrue}});
            num("...and two of them in a dictionary of the two (2)",
                two && CFGetTypeID(two) == CFDictionaryGetTypeID() ? CFDictionaryGetCount((CFDictionaryRef)two) : 0);

            static const UInt8 der[] = {
                0x30, 0x82, 0x01, 0x5a, 0x30, 0x82, 0x01, 0x00, 0xa0, 0x03, 0x02, 0x01, 0x02, 0x02, 0x14, 0x08, 0xce, 0x2e, 0x69, 0xfe, 0x18, 0xef, 0xe4, 0xc2,
                0x10, 0x2a, 0x41, 0x40, 0x38, 0x15, 0x4b, 0xea, 0x36, 0x09, 0xa7, 0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02, 0x30,
                0x12, 0x31, 0x10, 0x30, 0x0e, 0x06, 0x03, 0x55, 0x04, 0x03, 0x0c, 0x07, 0x45, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65, 0x30, 0x20, 0x17, 0x0d, 0x32,
                0x36, 0x31, 0x32, 0x32, 0x37, 0x31, 0x38, 0x33, 0x31, 0x31, 0x38, 0x5a, 0x18, 0x0f, 0x32, 0x31, 0x32, 0x36, 0x31, 0x32, 0x30, 0x33, 0x31, 0x38,
                0x33, 0x31, 0x31, 0x38, 0x5a, 0x30, 0x12, 0x31, 0x10, 0x30, 0x0e, 0x06, 0x03, 0x55, 0x04, 0x03, 0x0c, 0x07, 0x45, 0x78, 0x61, 0x6d, 0x70, 0x6c,
                0x65, 0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07,
                0x03, 0x42, 0x00, 0x04, 0x90, 0xfc, 0x2f, 0x99, 0x2d, 0xc1, 0x88, 0xf1, 0xf3, 0x8d, 0xc2, 0x19, 0x69, 0x5f, 0xea, 0x38, 0x4d, 0x28, 0x2f, 0x82,
                0x9a, 0x65, 0x52, 0x9f, 0xc2, 0x71, 0xb0, 0xca, 0xb4, 0xbb, 0x63, 0x95, 0x89, 0x40, 0x0f, 0x27, 0xdc, 0x1e, 0x3f, 0x43, 0x8f, 0x52, 0xae, 0xd1,
                0x3d, 0x49, 0x4e, 0xf2, 0x81, 0x6f, 0xc4, 0xbd, 0xfb, 0xcf, 0xa8, 0x99, 0x9d, 0x7a, 0x22, 0x41, 0x8b, 0x7c, 0xb6, 0x6a, 0xa3, 0x32, 0x30, 0x30,
                0x30, 0x1d, 0x06, 0x03, 0x55, 0x1d, 0x0e, 0x04, 0x16, 0x04, 0x14, 0x8e, 0x9f, 0xde, 0x54, 0xbd, 0x73, 0x73, 0xf5, 0xa8, 0x84, 0x81, 0x8c, 0xe6,
                0xf9, 0x01, 0x70, 0xd5, 0x16, 0x33, 0x20, 0x30, 0x0f, 0x06, 0x03, 0x55, 0x1d, 0x13, 0x01, 0x01, 0xff, 0x04, 0x05, 0x30, 0x03, 0x01, 0x01, 0xff,
                0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02, 0x03, 0x48, 0x00, 0x30, 0x45, 0x02, 0x21, 0x00, 0xcb, 0xd7, 0x69, 0x4c,
                0x8e, 0xfc, 0xa0, 0xef, 0x68, 0x4a, 0x40, 0x76, 0xa4, 0x93, 0xec, 0xa1, 0x1d, 0x1e, 0xbf, 0xb5, 0x83, 0x66, 0x11, 0xe1, 0x86, 0xf8, 0xc7, 0x15,
                0xad, 0xf4, 0x05, 0x04, 0x02, 0x20, 0x15, 0xda, 0x0f, 0x62, 0x0c, 0xf3, 0xed, 0x3a, 0xd0, 0xe8, 0xaf, 0x04, 0xfa, 0xce, 0xaa, 0x34, 0x35, 0x13,
                0x15, 0xcb, 0x0a, 0x30, 0x41, 0x6e, 0xfb, 0x41, 0xf5, 0xf0, 0x6c, 0xd5, 0xb3, 0x1a,
            };
            SecCertificateRef cert =
                SecCertificateCreateWithData(nullptr, CFDataCreate(nullptr, der, sizeof der));
            num("a certificate is added as itself (0)",
                call("_SecItemAdd", {dict({{kSecValueRef, cert}}), 0}));
            call("_SecItemCopyMatching", {dict({{kSecClass, kSecClassCertificate}, {kSecAttrLabel, CFSTR("Example")},
                                                {kSecReturnRef, kCFBooleanTrue}}), place});
            text("...and found by its subject as", kind(got()));
            num("...the same one (1)", got() && CFEqual(got(), cert));

            // The next launch.
            launch("probe.two");
            num("another guest has none of it (0)", count(kSecClassKey));
            launch("probe.one");
            num("the next launch has all the keys (4)", count(kSecClassKey));
            num("...and the lasting name still finds its own (0)", call("_SecItemCopyMatching", {by_name, place}));
            CFDataRef again = bytesOf(got());
            num("...with the same bytes (1)", again && open_bytes && CFEqual(again, open_bytes));
            num("a key is taken away by its name (0)",
                call("_SecItemDelete", {dict({{kSecValuePersistentRef, lasting}})}));
            num("...and by itself (0)",
                call("_SecItemDelete", {dict({{kSecValueRef, secret ? secret : (CFTypeRef)kCFNull}})}));
            num("...each of them alone (2)", count(kSecClassKey));
            num("...the password where it was (1)", count(kSecClassGenericPassword));
            num("what is neither a key nor a certificate is not added (-50)",
                call("_SecItemAdd", {dict({{kSecValueRef, CFSTR("neither")}}), 0}));
            num("...and names nothing to take away (-25300)",
                call("_SecItemDelete", {dict({{kSecValueRef, CFSTR("neither")}})}));
            std::error_code gone;
            std::filesystem::remove_all(root, gone);
        }

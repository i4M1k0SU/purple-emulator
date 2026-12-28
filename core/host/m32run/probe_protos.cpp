// Part of core/host/m32run.cpp: main's probe --protos.
        if (do_protos) {
            hdr("protocols");
            // The protocol runtime calls, asked about the image's own records.
            //
            // Two shapes of argument reach these, and the interesting one is
            // the guest's: @protocol(Foo) is the address of a protocol_t the
            // app's image carries, and answering for it means walking that
            // structure by hand. Every offset in that walk is somewhere a
            // wrong constant reads a plausible word rather than failing, so
            // what is driven below is the real records -- named out of
            // __objc_protolist, in the image the rest of the suite uses -- and
            // every expected value is one that can be read off the binary.
            //
            // The other shape is here too, because both really occur: of the
            // sixty call sites in the corpus fifty-six load the protocol from
            // __objc_protorefs, two call objc_getProtocol, and two take one
            // out of a message result. The last two arrive as a token and a
            // handle, which is the branch objc_getProtocol below stands for.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0300000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);

            // A C string out of guest memory, bounded by the region it starts
            // in the way every shim's own reader is.
            auto gstr = [&](uint32_t at) {
                std::string s;
                if (!at || !memory.isMapped(at)) return s;
                const uint32_t end = memory.regionEnd(at);
                for (uint32_t a = at; a < end && s.size() < 200; ++a) {
                    char c = static_cast<char>(memory.read<uint8_t>(a));
                    if (!c) break;
                    s.push_back(c);
                }
                return s;
            };
            // Straight into ObjCBridge::dispatch, which is where these live --
            // there is no libc-side entry for them the way there is for
            // SQLite. The trap is asked for by name rather than found among
            // the image's binds, so a probe runs whether or not this
            // particular app imports the call.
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
            auto num = [&](const char* what, uint32_t v) {
                printf("  %-46s %d\n", what, static_cast<int32_t>(v));
            };
            auto text = [&](const char* what, uint32_t at) {
                printf("  %-46s \"%s\"\n", what, gstr(at).c_str());
            };
            // A description comes back through a buffer the caller owns; these
            // two read the words the callee wrote into it.
            const uint32_t desc = scratch + 0x200, out = scratch + 0x300,
                           name_at = scratch + 0x400;
            auto describe = [&](uint32_t proto, const char* selector,
                                bool required, bool instance) {
                memcpy(memory.host(name_at), selector, strlen(selector) + 1);
                memory.write<uint32_t>(desc, 0);
                memory.write<uint32_t>(desc + 4, 0);
                call("_protocol_getMethodDescription",
                     {desc, proto, name_at, required ? 1u : 0u, instance ? 1u : 0u});
            };

            // Every protocol the image declares, by the name in its own
            // record. The section is the registration table; the code itself
            // goes through __objc_protorefs, and both name the same records.
            std::map<std::string, uint32_t> protos;
            if (const ImageSection* list =
                    img.findSection("__DATA", "__objc_protolist")) {
                for (uint32_t i = 0; i < list->size / 4; ++i) {
                    const uint32_t p = memory.read<uint32_t>(list->addr + i * 4);
                    if (p && memory.isMapped(p)) {
                        protos[gstr(memory.read<uint32_t>(p + 4))] = p;
                    }
                }
            }
            num("protocols the image declares",
                static_cast<uint32_t>(protos.size()));
            const uint32_t app_delegate = protos.count("UIApplicationDelegate")
                                              ? protos["UIApplicationDelegate"]
                                              : 0;
            const uint32_t ns_object =
                protos.count("NSObject") ? protos["NSObject"] : 0;
            const uint32_t coding =
                protos.count("NSCoding") ? protos["NSCoding"] : 0;
            text("the name in the record", call("_protocol_getName", {app_delegate}));
            // And the same name as an NSString: a guest can key a container
            // by NSStringFromProtocol(@protocol(...)), which is this record.
            {
                const uint32_t h = call("_NSStringFromProtocol", {app_delegate});
                char name[128] = "";
                if (void* o = h ? bridge.objectFor(h) : nullptr)
                    CFStringGetCString((CFStringRef)o, name, sizeof name, kCFStringEncodingUTF8);
                printf("  %-46s \"%s\"\n", "NSStringFromProtocol of the record", name);
            }
            // class_conformsToProtocol asks the one class, and class_addProtocol
            // is what makes it say yes. Both answered yes to anything: Firebase
            // walks objc_copyClassList asking UIApplicationDelegate of each class
            // and swizzled its delegate methods into some 790 of a guest's.
            {
                Class pc = (Class)objc_getClass("Ios32ConformsProbe");
                Class sub = (Class)objc_getClass("Ios32ConformsSubProbe");
                if (!pc) {
                    pc = objc_allocateClassPair((Class)objc_getClass("NSObject"),
                                                "Ios32ConformsProbe", 0);
                    objc_registerClassPair(pc);
                    sub = objc_allocateClassPair(pc, "Ios32ConformsSubProbe", 0);
                    objc_registerClassPair(sub);
                }
                const uint32_t pc_h = bridge.handleFor((void*)pc);
                const uint32_t sub_h = bridge.handleFor((void*)sub);
                const uint32_t nso_h = bridge.handleFor((void*)objc_getClass("NSObject"));
                num("class_conformsToProtocol of NSObject (0)",
                    call("_class_conformsToProtocol", {nso_h, app_delegate}));
                num("class_addProtocol of the record adds it (1)",
                    call("_class_addProtocol", {pc_h, app_delegate}));
                num("...after which the class conforms (1)",
                    call("_class_conformsToProtocol", {pc_h, app_delegate}));
                num("...its subclass is not counted (0)",
                    call("_class_conformsToProtocol", {sub_h, app_delegate}));
                num("...and a second add is refused (0)",
                    call("_class_addProtocol", {pc_h, app_delegate}));
                // -conformsToProtocol: with what objc_getProtocol answered:
                // an opaque token, which the send read neither as a handle
                // nor as a protocol_t of the guest's, so every answer was no.
                const uint32_t pname = scratch + 0x6100;
                memcpy(memory.host(pname), "NSCopying", 10);
                const uint32_t tok = call("_objc_getProtocol", {pname});
                const uint32_t str_h = bridge.handleFor((void*)CFSTR("conforms"));
                num("-conformsToProtocol: of a protocol token (1)",
                    call("_objc_msgSend", {str_h, bridge.guestSelector("conformsToProtocol:"), tok}));
                num("...and of one it does not conform to (0)",
                    call("_objc_msgSend", {pc_h, bridge.guestSelector("conformsToProtocol:"), tok}));
            }
            // SecRandomCopyBytes(kSecRandomDefault, ...), where the default is
            // the NULL the guest is handed for it: a guest can decrypt its
            // configuration with bytes from it.
            {
                const uint32_t buf = scratch + 0x6000;
                for (uint32_t k = 0; k < 32; ++k) memory.write<uint8_t>(buf + k, 0);
                const uint32_t rc = call("_SecRandomCopyBytes", {0, 32, buf});
                uint32_t written = 0;
                for (uint32_t k = 0; k < 32; ++k) written += memory.read<uint8_t>(buf + k) != 0;
                printf("  %-46s %d\n", "SecRandomCopyBytes of the default source", (int)rc);
                printf("  %-46s %d\n", "...bytes of 32 it left non-zero (about 32)",
                       written >= 24 ? 32 : (int)written);
            }
            // SecTrustCreateWithCertificates with an empty array of policies,
            // which the era's Security took and today's answers errSecParam
            // for, writing no trust: a game player makes its licence's trust
            // that way, and the word left in its local went on as a trust.
            // Given on as no policies, the trust is made and its
            // certificate's key comes out of it. And a Security call that is
            // refused -- here for a word that names nothing -- answers
            // errSecParam where it answers an OSStatus, not the zero that
            // reads as success: SecKeyRawVerify refused for such a key read
            // as a signature that verified. A Boolean answer stays false.
            {
                // A self-signed RSA-1024 certificate made for this probe,
                // valid from 2009 to 2019 ("expired test").
                static const uint8_t kCertificate[] = {
                    0x30, 0x82, 0x01, 0x9d, 0x30, 0x82, 0x01, 0x06, 0x02, 0x01, 0x01, 0x30,
                    0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x05,
                    0x05, 0x00, 0x30, 0x17, 0x31, 0x15, 0x30, 0x13, 0x06, 0x03, 0x55, 0x04,
                    0x03, 0x0c, 0x0c, 0x65, 0x78, 0x70, 0x69, 0x72, 0x65, 0x64, 0x20, 0x74,
                    0x65, 0x73, 0x74, 0x30, 0x1e, 0x17, 0x0d, 0x30, 0x39, 0x30, 0x31, 0x30,
                    0x31, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x5a, 0x17, 0x0d, 0x31, 0x39,
                    0x30, 0x31, 0x30, 0x31, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x5a, 0x30,
                    0x17, 0x31, 0x15, 0x30, 0x13, 0x06, 0x03, 0x55, 0x04, 0x03, 0x0c, 0x0c,
                    0x65, 0x78, 0x70, 0x69, 0x72, 0x65, 0x64, 0x20, 0x74, 0x65, 0x73, 0x74,
                    0x30, 0x81, 0x9f, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7,
                    0x0d, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x81, 0x8d, 0x00, 0x30, 0x81,
                    0x89, 0x02, 0x81, 0x81, 0x00, 0xd8, 0xa2, 0x4b, 0x21, 0x0d, 0x36, 0x3c,
                    0x4a, 0x2d, 0xe8, 0x74, 0x84, 0x5e, 0x05, 0x00, 0x3c, 0xd3, 0x05, 0x73,
                    0x35, 0xcf, 0xa7, 0x79, 0x46, 0x4f, 0x6c, 0xbf, 0xcb, 0xf0, 0x27, 0xee,
                    0x03, 0x91, 0x70, 0x47, 0xc8, 0xe9, 0x72, 0x80, 0xde, 0xb8, 0x3f, 0x2e,
                    0xd7, 0xcf, 0xc5, 0x09, 0x0a, 0xa8, 0x16, 0xfd, 0x1a, 0x16, 0xb4, 0x6b,
                    0xf4, 0xa5, 0x2a, 0x30, 0x53, 0xfe, 0x3f, 0x94, 0xec, 0x5e, 0x9f, 0x00,
                    0xd9, 0xdb, 0x51, 0x09, 0xbf, 0xe0, 0x37, 0x3b, 0x15, 0xcf, 0x23, 0x34,
                    0xe7, 0x17, 0x18, 0x24, 0xa7, 0x43, 0x64, 0x24, 0x40, 0xa5, 0xda, 0x2c,
                    0x1c, 0x3d, 0x62, 0xfd, 0x5c, 0x2a, 0x2e, 0x12, 0x1c, 0xe1, 0xd6, 0x14,
                    0x4e, 0x91, 0x35, 0x9c, 0xab, 0xb4, 0x67, 0x24, 0x99, 0xd3, 0x8b, 0xb1,
                    0x20, 0x6b, 0xae, 0x42, 0x39, 0x88, 0x56, 0xc5, 0xe7, 0xc6, 0x29, 0x0a,
                    0x71, 0x02, 0x03, 0x01, 0x00, 0x01, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86,
                    0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x05, 0x05, 0x00, 0x03, 0x81, 0x81,
                    0x00, 0xb4, 0x82, 0x21, 0xe2, 0xf6, 0xe4, 0x2c, 0x9d, 0x91, 0x03, 0x23,
                    0xc6, 0x34, 0xfb, 0xff, 0x12, 0x48, 0x63, 0x4a, 0xd1, 0x39, 0x4c, 0xb7,
                    0x03, 0xbf, 0x10, 0x0e, 0x8d, 0x16, 0x08, 0x3c, 0x2b, 0x15, 0x5d, 0xb1,
                    0xf9, 0x9a, 0xef, 0x50, 0x8e, 0xd7, 0x67, 0x5f, 0x9a, 0x68, 0x29, 0x87,
                    0x5c, 0xb2, 0xc4, 0xc7, 0xe0, 0xc9, 0x57, 0x89, 0xa0, 0xbb, 0x98, 0xfb,
                    0x9d, 0x3b, 0xab, 0x9c, 0xd9, 0xf9, 0x98, 0x4d, 0x48, 0xcc, 0x61, 0xe2,
                    0xb8, 0x6a, 0x16, 0x93, 0x30, 0xcf, 0xb7, 0xce, 0xb0, 0xdb, 0x65, 0x19,
                    0x0b, 0x20, 0x90, 0xaa, 0xc2, 0x67, 0x6d, 0x0f, 0x5d, 0x7f, 0x88, 0x8c,
                    0x31, 0xea, 0x9c, 0x6b, 0x78, 0x70, 0x5e, 0xdd, 0xf8, 0xaf, 0x86, 0xa8,
                    0x9a, 0x14, 0x73, 0x3a, 0xe7, 0xc6, 0x6d, 0x13, 0x27, 0x81, 0x9e, 0x26,
                    0xd9, 0xa4, 0xc6, 0x08, 0x79, 0x32, 0x85, 0xdd, 0x2c
                };
                CFDataRef der = CFDataCreate(nullptr, kCertificate, sizeof kCertificate);
                SecCertificateRef cert = SecCertificateCreateWithData(nullptr, der);
                const void* one[] = {cert};
                CFArrayRef certs =
                    cert ? CFArrayCreate(nullptr, one, 1, &kCFTypeArrayCallBacks) : nullptr;
                CFArrayRef none = CFArrayCreate(nullptr, nullptr, 0, &kCFTypeArrayCallBacks);
                const uint32_t slot = scratch + 0x6100;
                const uint32_t stale = 0x5EC0FFEEu;
                memory.write<uint32_t>(slot, stale);
                const uint32_t certs_h = certs ? bridge.handleFor((void*)certs) : 0;
                const uint32_t rc = certs_h
                    ? call("_SecTrustCreateWithCertificates",
                           {certs_h, bridge.handleFor((void*)none), slot})
                    : 0xDEADBEEFu;
                const uint32_t trust = memory.read<uint32_t>(slot);
                num("a trust made with an empty policies array (0)", rc);
                num("...a trust is written for it (1)", trust != stale && trust != 0);
                const uint32_t key = trust != stale && trust
                    ? call("_SecTrustCopyPublicKey", {trust}) : 0;
                num("...whose certificate's key comes out (1)", key != 0 && key != 0xDEADBEEFu);
                num("...of the certificate's size (128)",
                    key && key != 0xDEADBEEFu ? call("_SecKeyGetBlockSize", {key}) : 0);
                // A word no one handed out, where a trust belongs.
                memory.write<uint32_t>(slot, 0);
                num("a refused SecTrustGetTrustResult (-50)",
                    call("_SecTrustGetTrustResult", {0x5EC0FFEEu, slot}));
                num("...a refused SecTrustSetPolicies (-50)",
                    call("_SecTrustSetPolicies", {0x5EC0FFEEu, bridge.handleFor((void*)none)}));
                num("...a refused Boolean stays false (0)",
                    call("_SecKeyIsAlgorithmSupported",
                         {0x5EC0FFEEu, 0, bridge.handleFor((void*)CFSTR("algorithm"))}));
                num("...and one that is not Security's zero (0)",
                    call("_CFDataGetLength", {0x5EC0FFEEu}));
                if (certs) CFRelease(certs);
                if (cert) CFRelease(cert);
                CFRelease(none);
                CFRelease(der);
            }
            // ARC on the guest's own instance. Its +alloc writes nothing in
            // the ledger of host references, so the objc_release that
            // balances it was being declined and no instance an ARC guest
            // released ever died (an FMStatement, for one, whose -dealloc is
            // its sqlite3_finalize). And a __weak variable naming one reads
            // nil once it is gone, as the runtime's weak table makes it.
            {
                const char* cname = "Ios32ArcProbe";
                memcpy(memory.host(name_at), cname, strlen(cname) + 1);
                const uint32_t cls = call("_objc_allocateClassPair",
                                          {bridge.handleFor((void*)objc_getClass("NSObject")),
                                           name_at, 0});
                call("_objc_registerClassPair", {cls});
                const uint32_t obj = call("_class_createInstance", {cls, 0});
                auto rc = [&] {
                    void* o = bridge.objectFor(obj);
                    return o ? static_cast<int>(CFGetRetainCount((CFTypeRef)o)) : -1;
                };
                const uint32_t slot = scratch + 0x500;
                call("_objc_initWeak", {slot, obj});
                const uint32_t loaded = call("_objc_loadWeakRetained", {slot});
                printf("  %-46s %d\n", "objc_loadWeakRetained answers the instance",
                       loaded == obj ? 1 : 0);
                printf("  %-46s %d\n", "...at +1 (its count, 2)", rc());
                call("_objc_release", {obj});
                printf("  %-46s %d\n", "an ARC release reaches it (count 1)", rc());
                // The return handshake: a callee's objc_autoreleaseReturnValue
                // whose caller's next instruction is `mov r7, r7` hands its
                // reference to the objc_retainAutoreleasedReturnValue that
                // follows, and nothing is retained or put in a pool. Without
                // the marker the two are an autorelease and a retain.
                {
                    const uint32_t marker = scratch + 0x600;
                    memory.write<uint16_t>(marker, 0x463f);  // mov r7, r7
                    auto from = [&](uint32_t lr, const char* sym) {
                        for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                        probe.cpu().r[0] = obj;
                        probe.cpu().sp() = scratch + 0x7000;
                        probe.cpu().lr() = lr;
                        const uint32_t idx =
                            loader.importIndexForTrap(loader.trapForSymbol(sym));
                        if (idx != UINT32_MAX) bridge.dispatch(probe, idx);
                    };
                    using Make = void* (*)(void*, SEL);
                    void* pool = reinterpret_cast<Make>(objc_msgSend)(
                        reinterpret_cast<Make>(objc_msgSend)(
                            (void*)objc_getClass("NSAutoreleasePool"), sel_registerName("alloc")),
                        sel_registerName("init"));
                    from(marker | 1, "_objc_autoreleaseReturnValue");
                    from(0, "_objc_retainAutoreleasedReturnValue");
                    printf("  %-46s %d\n", "a marked return hands its reference over (1)",
                           rc());
                    from(0, "_objc_autoreleaseReturnValue");
                    from(0, "_objc_retainAutoreleasedReturnValue");
                    printf("  %-46s %d\n", "...an unmarked one is retained (2)", rc());
                    reinterpret_cast<Make>(objc_msgSend)(pool, sel_registerName("drain"));
                    printf("  %-46s %d\n", "...and its pool lets the other go (1)", rc());
                }
                call("_objc_release", {obj});
                printf("  %-46s %d\n", "...and the last one frees it: the weak slot",
                       static_cast<int>(memory.read<uint32_t>(slot) != 0));
            }
            // A typed release is a release the guest's ledger hears of, and a
            // typed retain is a reference it writes down. The guest takes a
            // reference of its own with objc_retain and gives it back with
            // CGColorRelease, after which an objc_release has nothing of the
            // guest's to give back and is declined. Unheard, the ledger still
            // said the guest held one, so the objc_release went through, and
            // the session's end would have given back one more on top.
            {
                CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
                const CGFloat parts[4] = {1, 0, 0, 1};
                CGColorRef made = CGColorCreate(rgb, parts);
                CGColorSpaceRelease(rgb);
                const uint32_t c = bridge.handleFor((void*)made);
                CGColorRelease(made);  // the handle table's references now
                auto rc = [&] {
                    void* o = bridge.objectFor(c);
                    return o ? static_cast<int>(CFGetRetainCount((CFTypeRef)o)) : -1;
                };
                // Each step from where the last one left the count.
                int before = rc();
                call("_objc_retain", {c});
                call("_CGColorRelease", {c});
                call("_objc_release", {c});
                num("a typed release gives the guest's back (0)",
                    static_cast<uint32_t>(rc() - before));
                before = rc();
                call("_CGColorRetain", {c});
                call("_objc_release", {c});
                num("...a typed retain is written down (0)",
                    static_cast<uint32_t>(rc() - before));
                before = rc();
                call("_CVBufferRetain", {c});
                call("_objc_release", {c});
                num("...and a refused one takes nothing (0)",
                    static_cast<uint32_t>(rc() - before));
            }
            // A tag a guest keeps in an object's observation info. Answered by
            // the bridge and not by Foundation, whose process-wide table keeps
            // a word past the object and past the session: the guest reads its
            // own word back, and NSObject's own answer stays empty.
            {
                void* obj = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                    reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                        (void*)objc_getClass("NSObject"), sel_registerName("alloc")),
                    sel_registerName("init"));
                const uint32_t h = bridge.handleFor(obj);
                call("_objc_msgSend", {h, bridge.guestSelector("setObservationInfo:"), 0x40011110u});
                const uint32_t back = call("_objc_msgSend", {h, bridge.guestSelector("observationInfo")});
                void* host = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                    obj, sel_registerName("observationInfo"));
                call("_objc_msgSend", {h, bridge.guestSelector("setObservationInfo:"), 0});
                const uint32_t cleared = call("_objc_msgSend", {h, bridge.guestSelector("observationInfo")});
                num("an observation tag stays the guest's (1)",
                    back == 0x40011110u && host == nullptr && cleared == 0 ? 1 : 0);
            }
            // A file handle's descriptor is lent to the guest: read(2) on the
            // number -fileDescriptor answered reads the file, and the guest's
            // close() forgets the loan without closing what the handle owns.
            {
                char tmpl[] = "/tmp/ios32-protos-fh-XXXXXX";
                const int tfd = mkstemp(tmpl);
                if (tfd >= 0) {
                    (void)!write(tfd, "handle bytes", 12);
                    close(tfd);
                }
                using Msg1 = void* (*)(void*, SEL, void*);
                void* path = reinterpret_cast<Msg1>(objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), (void*)tmpl);
                void* fh = reinterpret_cast<Msg1>(objc_msgSend)(
                    (void*)objc_getClass("NSFileHandle"), sel_registerName("fileHandleForReadingAtPath:"), path);
                const uint32_t h = fh ? bridge.handleFor(fh) : 0;
                const uint32_t fd = call("_objc_msgSend", {h, bridge.guestSelector("fileDescriptor")});
                const uint32_t buf = scratch + 0x7e00;
                memset(memory.host(buf), 0, 32);
                const int32_t got = static_cast<int32_t>(call("_read", {fd, buf, 32}));
                const bool read_it = got == 12 && memcmp(memory.host(buf), "handle bytes", 12) == 0;
                const int32_t closed = static_cast<int32_t>(call("_close", {fd}));
                const int32_t after = static_cast<int32_t>(call("_read", {fd, buf, 32}));
                const bool still_open = fcntl(static_cast<int>(fd), F_GETFD) != -1;
                num("a file handle's descriptor reads the file (1)", read_it ? 1 : 0);
                num("...and a guest close forgets it, leaving it open (1)",
                    closed == 0 && after == -1 && still_open ? 1 : 0);
                if (fh) reinterpret_cast<void (*)(void*, SEL)>(objc_msgSend)(fh, sel_registerName("closeFile"));
                unlink(tmpl);
            }
            // A C string argument that points into nothing. A guest passed
            // +[NSString stringWithUTF8String:] an address no mapping holds,
            // and strlen in Foundation faulted outside the guest; the send is
            // refused as the guest's instead, and the process goes on.
            {
                const uint32_t str_cls = bridge.handleFor((void*)objc_getClass("NSString"));
                const uint32_t got = call("_objc_msgSend",
                                          {str_cls, bridge.guestSelector("stringWithUTF8String:"),
                                           0xE4818000u});
                const uint32_t ok_at = scratch + 0x6780;
                memcpy(memory.host(ok_at), "fine", 5);
                const uint32_t fine = call("_objc_msgSend",
                                           {str_cls, bridge.guestSelector("stringWithUTF8String:"),
                                            ok_at});
                CFTypeRef back = static_cast<CFTypeRef>(bridge.objectFor(fine));
                num("a C string into nothing is refused (1)",
                    (got == 0xDEADBEEFu || got == 0) && back && CFEqual(back, CFSTR("fine")) ? 1 : 0);
            }
            // An exception with no reason, raised by a guest send. Its reason
            // is nil, and the message the bridge composed for the raise
            // appended nil's UTF8String -- a strlen of address zero that took
            // the launcher down. Said by its name instead.
            {
                const uint32_t exc_cls = bridge.handleFor((void*)objc_getClass("NSException"));
                const uint32_t name = bridge.handleFor((void*)CFSTR("Ios32ProbeNoReason"));
                const uint32_t ex = call("_objc_msgSend",
                                         {exc_cls,
                                          bridge.guestSelector("exceptionWithName:reason:userInfo:"),
                                          name, 0, 0});
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().r[0] = ex;
                probe.cpu().r[1] = bridge.guestSelector("raise");
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx =
                    loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                const auto res = bridge.dispatch(probe, idx);
                const bool named = res.error.find("Ios32ProbeNoReason") != std::string::npos;
                if (!named) printf("  (the raise was said as: %s)\n", res.error.c_str());
                num("a raise with no reason is said by name (1)", named ? 1 : 0);
            }
            // An initialiser answered by hand is written into the ledger once.
            // +[NSData alloc] answers one shared placeholder, so a second
            // +alloc before the first is initialised leaves the placeholder
            // with a reference to spare; -initWithBytes:length: on the
            // placeholder is built by hand, and was written down there and
            // again by msgSend afterwards. The guest released its data once
            // and the session's end gave the other back from whoever else
            // held it -- ImageIO, for an image made from it.
            {
                const uint32_t data_cls = bridge.handleFor((void*)objc_getClass("NSData"));
                const uint32_t first = call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                const uint32_t bytes = scratch + 0x6700;
                for (uint32_t k = 0; k < 16; ++k) memory.write<uint8_t>(bytes + k, static_cast<uint8_t>(k));
                const uint32_t made = call(
                    "_objc_msgSend",
                    {first, bridge.guestSelector("initWithBytes:length:"), bytes, 16});
                int given = -1;
                if (void* o = bridge.objectFor(made)) {
                    CFRetain((CFTypeRef)o);  // so that what is measured cannot free it
                    const long before = CFGetRetainCount((CFTypeRef)o);
                    call("_objc_release", {made});
                    call("_objc_release", {made});
                    given = static_cast<int>(before - CFGetRetainCount((CFTypeRef)o));
                }
                num("an initialiser built by hand is owed once (1)", static_cast<uint32_t>(given));
            }
            // What +[NSData alloc] answers is the caller's own, and is the
            // data once an initialiser has answered. Code written against
            // the Foundation of iPhone OS 2 drops what the initialiser
            // answers and goes on with what +alloc gave it; that was the one
            // placeholder every caller shares, and its -length raises. Asked
            // each way an initialiser is answered: built by hand over the
            // guest's bytes, through the marshalled send, by an initialiser
            // that answers an object the process shares, and of the instance
            // +[NSMutableData alloc] answers.
            {
                using LenOf = unsigned long (*)(void*, SEL);
                auto lengthOf = [&](uint32_t word) -> uint32_t {
                    void* o = bridge.objectFor(word);
                    if (!o) return 0xFFFFu;
                    // An Objective-C raise is a C++ exception on this ABI.
                    try {
                        return static_cast<uint32_t>(reinterpret_cast<LenOf>(objc_msgSend)(
                            o, sel_registerName("length")));
                    } catch (...) {
                        return 0xEEEEu;  // "-length only defined for abstract class"
                    }
                };
                const uint32_t data_cls = bridge.handleFor((void*)objc_getClass("NSData"));
                const uint32_t a = call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                const uint32_t b = call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                num("two +[NSData alloc] are two words", a && b && a != b ? 1 : 0);
                const uint32_t bytes = scratch + 0x6700;
                for (uint32_t k = 0; k < 16; ++k) memory.write<uint8_t>(bytes + k, static_cast<uint8_t>(k));
                const uint32_t a_made = call(
                    "_objc_msgSend",
                    {a, bridge.guestSelector("initWithBytesNoCopy:length:"), bytes, 16});
                num("...and the first, initialised over bytes, has them", lengthOf(a));
                num("...which is the word its initialiser answers", a_made == a ? 1 : 0);
                num("...while the second is still its own", lengthOf(b) == 0xEEEEu ? 1 : 0);
                // The marshalled send: nothing here answers this one by hand.
                using StrOf = void* (*)(void*, SEL, const char*);
                void* text64 = reinterpret_cast<StrOf>(objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                    "aGVsbG8=");
                const uint32_t b_made = call(
                    "_objc_msgSend",
                    {b, bridge.guestSelector("initWithBase64EncodedString:options:"),
                     bridge.handleFor(text64), 0});
                num("an initialiser the send marshals fills it too", lengthOf(b));
                num("...and answers the same word", b_made == b ? 1 : 0);
                // One release is the guest's, and reaches the data; a second
                // is not owed.
                int given = -1;
                if (void* o = bridge.objectFor(b)) {
                    CFRetain((CFTypeRef)o);
                    const long before = CFGetRetainCount((CFTypeRef)o);
                    call("_objc_release", {b});
                    call("_objc_release", {b});
                    given = static_cast<int>(before - CFGetRetainCount((CFTypeRef)o));
                    CFRelease((CFTypeRef)o);
                }
                num("...whose one release is the guest's", static_cast<uint32_t>(given));
                // -init answers the empty data, which the process shares and
                // may have a handle already: the allocation names it as well.
                const uint32_t c = call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                const uint32_t c_made = call("_objc_msgSend", {c, bridge.guestSelector("init")});
                const uint32_t c2 = call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                call("_objc_msgSend", {c2, bridge.guestSelector("init")});
                num("a bare -init leaves an empty data, twice over",
                    lengthOf(c) == 0 && lengthOf(c2) == 0 && lengthOf(c_made) == 0 ? 1 : 0);
                // A file, read by hand over guest memory.
                char tmpl[] = "/tmp/ios32-data-alloc-XXXXXX";
                const int tfd = mkstemp(tmpl);
                if (tfd >= 0) {
                    (void)!write(tfd, "seven b", 7);
                    close(tfd);
                }
                void* path = reinterpret_cast<StrOf>(objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                    tmpl);
                const uint32_t f = call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                call("_objc_msgSend",
                     {f, bridge.guestSelector("initWithContentsOfFile:"), bridge.handleFor(path)});
                num("a file read into one is there", lengthOf(f));
                unlink(tmpl);
                // And the mutable one, whose +alloc is an instance the
                // bridge then builds another in place of.
                const uint32_t mut_cls =
                    bridge.handleFor((void*)objc_getClass("NSMutableData"));
                const uint32_t m = call("_objc_msgSend", {mut_cls, bridge.guestSelector("alloc")});
                const uint32_t m_made =
                    call("_objc_msgSend", {m, bridge.guestSelector("initWithLength:"), 8});
                const uint32_t at = call("_objc_msgSend", {m, bridge.guestSelector("mutableBytes")});
                num("a mutable data initialised in place has its length", lengthOf(m));
                num("...its bytes in guest memory, and one word",
                    m_made == m && at && memory.isMapped(at) ? 1 : 0);
                // A length the bytes do not have. A loader leaves its
                // out-parameter unwritten on one path and the guest hands
                // the stack's leavings over as the count; the allocation is
                // kept and given to an image decoder, which today walks as
                // far as it was told. The data has what its block has, at a
                // count past the end of the guest's memory and at one inside
                // it; a pointer into a block has what is mapped from there.
                // And none of them is a data that frees a guest address.
                auto& heap = bridge.libc().heap();
                const uint32_t block = heap.alloc(40);
                const uint32_t has = heap.blockSize(block);
                const uint32_t g = call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                const uint32_t g_made = call(
                    "_objc_msgSend",
                    {g, bridge.guestSelector("initWithBytesNoCopy:length:"), block, 0xBFFFDEA0u});
                num("a count past the guest's memory is the block's",
                    block && has >= 40 && g_made == g && lengthOf(g) == has ? 1 : 0);
                const uint32_t h = call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                call("_objc_msgSend",
                     {h, bridge.guestSelector("initWithBytesNoCopy:length:"), block, 0x10000u});
                num("...and so is one past the block alone", lengthOf(h) == has ? 1 : 0);
                const uint32_t in = call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                call("_objc_msgSend",
                     {in, bridge.guestSelector("initWithBytesNoCopy:length:"), block + 8,
                      0xBFFFDEA0u});
                num("...a pointer into a block has what is mapped from it",
                    lengthOf(in) == memory.regionEnd(block + 8) - (block + 8) ? 1 : 0);
                const uint32_t fit = call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                call("_objc_msgSend",
                     {fit, bridge.guestSelector("initWithBytesNoCopy:length:"), block, 24});
                num("...and a count the block has is the guest's", lengthOf(fit));
                call("_objc_release", {g});
                call("_objc_release", {h});
                call("_objc_release", {in});
                call("_objc_release", {fit});
                num("...and the block is still the guest's to free",
                    heap.blockSize(block) == has ? 1 : 0);
                // An allocation nothing initialised raises for whoever asks
                // it, a framework reading it as a CFData included, as the
                // placeholder did -- never a length that is not there.
                {
                    const uint32_t raw =
                        call("_objc_msgSend", {data_cls, bridge.guestSelector("alloc")});
                    void* o = bridge.objectFor(raw);
                    int raised = 0;
                    try {
                        (void)CFDataGetLength((CFDataRef)o);
                    } catch (...) {
                        ++raised;
                    }
                    try {
                        (void)CFDataGetBytePtr((CFDataRef)o);
                    } catch (...) {
                        ++raised;
                    }
                    try {
                        using Get = void (*)(void*, SEL, void*, unsigned long);
                        char into[4];
                        reinterpret_cast<Get>(objc_msgSend)(
                            o, sel_registerName("getBytes:length:"), into, 4);
                    } catch (...) {
                        ++raised;
                    }
                    num("an allocation never initialised raises when read", raised);
                }
            }
            // A directory's listing, in the order an iPhone OS volume gave it:
            // by name. Twenty-four files named 00 to 17 in hexadecimal, as a
            // guest's picture directory can be, listed through the guest's send.
            {
                char dir[] = "/tmp/ios32-listing-XXXXXX";
                int listed = -1, in_order = 0;
                if (mkdtemp(dir)) {
                    for (int k = 23; k >= 0; --k) {
                        char path[64];
                        snprintf(path, sizeof path, "%s/%02X.png", dir, k);
                        if (FILE* f = fopen(path, "w")) fclose(f);
                    }
                    using Make = void* (*)(void*, SEL);
                    void* fm = reinterpret_cast<Make>(objc_msgSend)(
                        (void*)objc_getClass("NSFileManager"), sel_registerName("defaultManager"));
                    CFStringRef where =
                        CFStringCreateWithCString(nullptr, dir, kCFStringEncodingUTF8);
                    const uint32_t got = call(
                        "_objc_msgSend",
                        {bridge.handleFor(fm),
                         bridge.guestSelector("contentsOfDirectoryAtPath:error:"),
                         bridge.handleFor((void*)where), 0});
                    if (CFArrayRef names = (CFArrayRef)bridge.objectFor(got)) {
                        listed = static_cast<int>(CFArrayGetCount(names));
                        in_order = 1;
                        for (CFIndex k = 1; k < listed; ++k) {
                            if (CFStringCompare((CFStringRef)CFArrayGetValueAtIndex(names, k - 1),
                                                (CFStringRef)CFArrayGetValueAtIndex(names, k),
                                                0) != kCFCompareLessThan)
                                in_order = 0;
                        }
                    }
                    CFRelease(where);
                    for (int k = 0; k < 24; ++k) {
                        char path[64];
                        snprintf(path, sizeof path, "%s/%02X.png", dir, k);
                        unlink(path);
                    }
                    rmdir(dir);
                }
                num("a directory listing names every file (24)", static_cast<uint32_t>(listed));
                num("...in the order of their names (1)", static_cast<uint32_t>(in_order));
            }
            // Fast enumeration of a guest's own instance whose class takes the
            // framework's -countByEnumeratingWithState:objects:count:, as an
            // analytics library's NSMutableDictionary subclass does: it
            // defines -count and -keyEnumerator and nothing more. The state
            // the guest reads afterwards has to be in its own memory -- a
            // mutations pointer it can load, and the keys as handles.
            {
                const char* cname = "Ios32EnumDictProbe";
                memcpy(memory.host(name_at), cname, strlen(cname) + 1);
                const uint32_t cls = call(
                    "_objc_allocateClassPair",
                    {bridge.handleFor((void*)objc_getClass("NSMutableDictionary")), name_at, 0});
                Class host_cls = (Class)bridge.objectFor(cls);
                using Make = void* (*)(void*, SEL);
                static void* keys = nullptr;
                if (!keys) {
                    const void* both[2] = {CFSTR("a"), CFSTR("b")};
                    keys = (void*)CFArrayCreate(nullptr, both, 2, &kCFTypeArrayCallBacks);
                }
                using Count = unsigned long (*)(id, SEL);
                using Keys = id (*)(id, SEL);
                const Count count_imp = [](id, SEL) -> unsigned long { return 2; };
                const Keys keys_imp = [](id, SEL) -> id {
                    return (id)reinterpret_cast<Make>(objc_msgSend)(
                        keys, sel_registerName("objectEnumerator"));
                };
                if (host_cls) {
                    class_addMethod(host_cls, sel_registerName("count"), (IMP)count_imp,
                                    "Q16@0:8");
                    class_addMethod(host_cls, sel_registerName("keyEnumerator"),
                                    (IMP)keys_imp, "@16@0:8");
                }
                call("_objc_registerClassPair", {cls});
                const uint32_t obj = call("_class_createInstance", {cls, 0});
                const uint32_t state = scratch + 0x6600, buf = scratch + 0x6680;
                for (uint32_t k = 0; k < 32; k += 4) memory.write<uint32_t>(state + k, 0);
                const uint32_t n = call(
                    "_objc_msgSend",
                    {obj, bridge.guestSelector("countByEnumeratingWithState:objects:count:"),
                     state, buf, 16});
                num("guest dictionary subclass enumerates (2)", n);
                const uint32_t mutations = memory.read<uint32_t>(state + 8);
                num("...its mutations pointer is guest memory (1)",
                    mutations && memory.isMapped(mutations) ? 1u : 0u);
                const uint32_t items = memory.read<uint32_t>(state + 4);
                int named = 0;
                for (uint32_t k = 0; k < 2 && n == 2 && items && memory.isMapped(items); ++k) {
                    void* key = bridge.objectFor(memory.read<uint32_t>(items + 4 * k));
                    if (key && CFGetTypeID((CFTypeRef)key) == CFStringGetTypeID() &&
                        CFStringCompare((CFStringRef)key, k ? CFSTR("b") : CFSTR("a"), 0) ==
                            kCFCompareEqualTo)
                        ++named;
                }
                num("...and its keys come over as handles (2)",
                    static_cast<uint32_t>(named));
            }
            // An int ivar a guest adds to a class it makes, the way MonoTouch's
            // registrar keeps a managed peer's GC handle: what
            // object_setInstanceVariable wrote, object_getInstanceVariable and
            // object_getIvar read back as the word it is, not as the handle of
            // an object at that address.
            {
                const char* cname = "Ios32IntIvarProbe";
                memcpy(memory.host(name_at), cname, strlen(cname) + 1);
                const uint32_t cls = call("_objc_allocateClassPair",
                                          {bridge.handleFor((void*)objc_getClass("NSObject")),
                                           name_at, 0});
                const uint32_t iname = scratch + 0x6100;
                const uint32_t itype = scratch + 0x6140;
                memcpy(memory.host(iname), "__monoObjectGCHandle", 21);
                memcpy(memory.host(itype), "i", 2);
                const uint32_t added = call("_class_addIvar", {cls, iname, 4, 2, itype});
                call("_objc_registerClassPair", {cls});
                const uint32_t obj = call("_class_createInstance", {cls, 0});
                const uint32_t iv = call("_object_setInstanceVariable", {obj, iname, 3});
                const uint32_t out = scratch + 0x6180;
                memory.write<uint32_t>(out, 0xDEADBEEF);
                call("_object_getInstanceVariable", {obj, iname, out});
                printf("  %-46s %d\n", "an int ivar a guest added (1)", added ? 1 : 0);
                printf("  %-46s %u\n", "...reads back what was set in it (3)",
                       memory.read<uint32_t>(out));
                call("_object_setIvar", {obj, iv, 0x80000022u});
                printf("  %-46s %u\n", "...and by its Ivar (2147483682)",
                       call("_object_getIvar", {obj, iv}));
                call("_objc_release", {obj});
            }
            // Two object ivars a guest adds to a class it makes, the way
            // MonoTouch's registrar adds a view controller's outlets: four
            // bytes each. Passed on as `@` they were read and written as
            // eight, and connecting the second outlet after the first read
            // half of the first as its old value. Registered opaque, key-value
            // coding sets each through the fallback, as the guest word it is.
            {
                const char* cname = "Ios32OutletIvarProbe";
                memcpy(memory.host(name_at), cname, strlen(cname) + 1);
                const uint32_t cls = call("_objc_allocateClassPair",
                                          {bridge.handleFor((void*)objc_getClass("NSObject")),
                                           name_at, 0});
                const uint32_t handle_name = scratch + 0x6100, handle_type = scratch + 0x6140;
                const uint32_t first = scratch + 0x6200, second = scratch + 0x6240,
                               object_type = scratch + 0x6280;
                memcpy(memory.host(handle_name), "__monoObjectGCHandle", 21);
                memcpy(memory.host(handle_type), "i", 2);
                memcpy(memory.host(first), "first", 6);
                memcpy(memory.host(second), "second", 7);
                memcpy(memory.host(object_type), "@", 2);
                call("_class_addIvar", {cls, handle_name, 4, 2, handle_type});
                call("_class_addIvar", {cls, first, 4, 2, object_type});
                call("_class_addIvar", {cls, second, 4, 2, object_type});
                call("_objc_registerClassPair", {cls});
                Class host = (Class)bridge.objectFor(cls);
                Ivar host_first = host ? class_getInstanceVariable(host, "first") : nullptr;
                const bool opaque = host_first && ivar_getTypeEncoding(host_first)[0] != '@';
                printf("  %-46s %d\n", "a guest's object ivar is opaque here (1)",
                       opaque ? 1 : 0);
                const uint32_t obj = call("_class_createInstance", {cls, 0});
                call("_object_setInstanceVariable", {obj, handle_name, 3});
                // Only once it is opaque: as `@` the sets below are the
                // overrun this is about, and the probe would end with it.
                if (opaque) {
                    auto send = [](id o, const char* sel) {
                        return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel));
                    };
                    id a = send(send((id)objc_getClass("NSObject"), "alloc"), "init");
                    id b = send(send((id)objc_getClass("NSObject"), "alloc"), "init");
                    id instance = (id)bridge.objectFor(obj);
                    auto setKey = [&](id value, CFStringRef key) {
                        ((void (*)(id, SEL, id, id))objc_msgSend)(
                            instance, sel_registerName("setValue:forKey:"), value, (id)key);
                    };
                    setKey(b, CFSTR("second"));
                    setKey(a, CFSTR("first"));
                    const uint32_t out = scratch + 0x6180;
                    call("_object_getInstanceVariable", {obj, first, out});
                    const bool first_ok = memory.read<uint32_t>(out) == bridge.handleFor((void*)a);
                    call("_object_getInstanceVariable", {obj, second, out});
                    const bool second_ok = memory.read<uint32_t>(out) == bridge.handleFor((void*)b);
                    call("_object_getInstanceVariable", {obj, handle_name, out});
                    const uint32_t gc = memory.read<uint32_t>(out);
                    id back = ((id (*)(id, SEL, id))objc_msgSend)(
                        instance, sel_registerName("valueForKey:"), (id)CFSTR("first"));
                    printf("  %-46s %d\n", "...outlets set by key land in their own (1)",
                           first_ok && second_ok ? 1 : 0);
                    printf("  %-46s %u\n", "...the int beside them is untouched (3)", gc);
                    printf("  %-46s %d\n", "...and read back by key (1)", back == a ? 1 : 0);
                } else {
                    printf("  %-46s %d\n", "...outlets set by key land in their own (1)", 0);
                }
                text("...and the guest is told it is an object",
                     call("_ivar_getTypeEncoding",
                          {call("_class_getInstanceVariable", {cls, first})}));
            }
            // A pair an earlier launch of the same app made. The process keeps
            // it registered under the app's name, and this session has none
            // of its own: MonoTouch was told nil for every class it
            // makes at run time when its app was launched a second time. The
            // leftover stands in for that launch's class.
            {
                const char* cname = "Ios32RelaunchProbe";
                const std::string left = bridge.classPrefix() + cname;
                if (!objc_getClass(left.c_str())) {
                    Class old = objc_allocateClassPair((Class)objc_getClass("NSObject"),
                                                       left.c_str(), 0);
                    if (old) objc_registerClassPair(old);
                }
                memcpy(memory.host(name_at), cname, strlen(cname) + 1);
                const uint32_t nsobject = bridge.handleFor((void*)objc_getClass("NSObject"));
                const uint32_t cls = call("_objc_allocateClassPair", {nsobject, name_at, 0});
                void* made = cls ? bridge.objectFor(cls) : nullptr;
                printf("  %-46s %d\n", "a name an earlier launch left gets a pair (1)",
                       made && made != (void*)objc_getClass(left.c_str()) ? 1 : 0);
                if (cls) call("_objc_registerClassPair", {cls});
                text("...which the guest is told is called", call("_class_getName", {cls}));
                printf("  %-46s %d\n", "...and objc_getClass of the name finds it (1)",
                       cls && call("_objc_getClass", {name_at}) == cls ? 1 : 0);
                printf("  %-46s %d\n", "...a second pair this session is nil (0)",
                       static_cast<int>(call("_objc_allocateClassPair",
                                             {nsobject, name_at, 0})));
            }
            // A framework class's ivar, reached through the offset symbol the
            // frameworks of the guest's day exported for it: a subclass's own
            // setter is `ldr r3, =site; ldr r3, [r3]; ldr r3, [r3]; str r2,
            // [r0, r3]`. Unbound, the offset read as zero and the store went
            // over the instance's isa. Bound, it is the offset of a slot every
            // class of the guest's below that framework class carries. The
            // store and the load here are the guest's own instructions.
            {
                Class op = (Class)objc_getClass("NSOperation");
                const uint32_t cell = bridge.frameworkIvarCell("_OBJC_IVAR_$_NSOperation._ios32First");
                const uint32_t cell2 = bridge.frameworkIvarCell("_OBJC_IVAR_$_NSOperation._ios32Second");
                bridge.layOutFrameworkIvars();
                const uint32_t at = cell ? memory.read<uint32_t>(cell) : 0;
                const uint32_t at2 = cell2 ? memory.read<uint32_t>(cell2) : 0;
                printf("  %-46s %d\n", "a framework ivar is put past the class (1)",
                       op && at >= class_getInstanceSize(op) ? 1 : 0);
                printf("  %-46s %d\n", "...a second one is past the first (1)",
                       at && at2 >= at + 4 ? 1 : 0);
                printf("  %-46s %d\n", "...the same symbol is the same cell (1)",
                       cell && bridge.frameworkIvarCell("_OBJC_IVAR_$_NSOperation._ios32First") == cell ? 1 : 0);
                const uint32_t isa_cell = bridge.frameworkIvarCell("_OBJC_IVAR_$_NSObject.isa");
                printf("  %-46s %d\n", "...the isa's is a cell holding zero (0)",
                       isa_cell ? static_cast<int>(memory.read<uint32_t>(isa_cell)) : -1);
                printf("  %-46s %d\n", "...a class nobody has is not answered (0)",
                       static_cast<int>(bridge.frameworkIvarCell("_OBJC_IVAR_$_Ios32NoSuchClass._x")));
                // Two classes: one below the framework class, and one below
                // that with an ivar of its own, which must not share the room.
                const char* base_name = "Ios32IvarImportProbe";
                memcpy(memory.host(name_at), base_name, strlen(base_name) + 1);
                const uint32_t base_cls = call("_objc_allocateClassPair",
                                               {bridge.handleFor((void*)op), name_at, 0});
                call("_objc_registerClassPair", {base_cls});
                const char* sub_name = "Ios32IvarImportSubProbe";
                memcpy(memory.host(name_at), sub_name, strlen(sub_name) + 1);
                const uint32_t sub_cls = call("_objc_allocateClassPair", {base_cls, name_at, 0});
                const uint32_t own_name = bridge.guestCString("own");
                const uint32_t own_type = bridge.guestCString("i");
                call("_class_addIvar", {sub_cls, own_name, 4, 2, own_type});
                call("_objc_registerClassPair", {sub_cls});
                Class sub_host = (Class)bridge.objectFor(sub_cls);
                Ivar own = sub_host ? class_getInstanceVariable(sub_host, "own") : nullptr;
                printf("  %-46s %d\n", "a subclass's own ivar is past the slots (1)",
                       own && at2 && static_cast<uint32_t>(ivar_getOffset(own)) >= at2 + 4 ? 1 : 0);
                const uint32_t count_at = scratch + 0x5B0;
                memory.write<uint32_t>(count_at, 99);
                call("_class_copyIvarList", {base_cls, count_at});
                printf("  %-46s %d\n", "...and the room is no ivar of the guest's (0)",
                       static_cast<int>(memory.read<uint32_t>(count_at)));
                // The guest's own two instructions for it, out of the image:
                // the tail of a setter, `str r2, [r0, r1]; bx lr`, and of a
                // getter, `ldr r0, [r0, r1]; bx lr`, each entered at the
                // access with the offset in r1 -- which is the word the two
                // loads through the import site end in, read here as they
                // read it. Code is lowered where the guest arrives, and only
                // inside the image, so the instructions cannot be written
                // into scratch memory and run from there.
                const uint32_t site = scratch + 0x5F0;
                uint32_t setter = 0, getter = 0;
                if (const ImageSection* text = img.findSection("__TEXT", "__text")) {
                    for (uint32_t a = text->addr;
                         !(setter && getter) && a + 4 <= text->addr + text->size; a += 2) {
                        if (memory.read<uint16_t>(a + 2) != 0x4770) continue;
                        const uint16_t hw = memory.read<uint16_t>(a);
                        if (hw == 0x5042 && !setter) setter = a | 1u;
                        if (hw == 0x5840 && !getter) getter = a | 1u;
                    }
                }
                if (!setter || !getter)
                    printf("  this app has no store or load at [r0, r1] before a bx lr\n");
                for (const uint32_t cls : {base_cls, sub_cls}) {
                    const bool is_sub = cls == sub_cls;
                    const uint32_t obj = call("_class_createInstance", {cls, 0});
                    void* host = obj && obj != 0xDEADBEEFu && setter && getter
                                     ? bridge.objectFor(obj) : nullptr;
                    Class was = host ? object_getClass((id)host) : nil;
                    auto through = [&](uint32_t fn, uint32_t c, uint32_t value) {
                        // ldr r3, =site; ldr r3, [r3]; ldr r3, [r3]
                        memory.write<uint32_t>(site, c);
                        const uint32_t offset = memory.read<uint32_t>(memory.read<uint32_t>(site));
                        probe.cpu().sp() = scratch + 0x7000;
                        StopReason r = probe.callPointer(fn, {obj, offset, value}, 64);
                        return r == StopReason::Returned ? probe.cpu().r[0] : 0xBAD0BAD0u;
                    };
                    const uint32_t before = host ? through(getter, cell, 0) : 0xBAD0BAD0u;
                    if (host) through(setter, cell, 0x12345678u);
                    if (host) through(setter, cell2, 0x0BADF00Du);
                    const uint32_t first = host ? through(getter, cell, 0) : 0xBAD0BAD0u;
                    const uint32_t second = host ? through(getter, cell2, 0) : 0xBAD0BAD0u;
                    printf("  %-46s \"%x %x %x\"\n",
                           is_sub ? "...and on an instance of a class below it"
                                  : "a store through the offset is read back",
                           before, first, second);
                    printf("  %-46s %d\n",
                           is_sub ? "...which is what it was too (1)"
                                  : "...and the instance is still what it was (1)",
                           host && was && object_getClass((id)host) == was &&
                               bridge.objectFor(obj) == host &&
                               was == (Class)bridge.objectFor(cls) ? 1 : 0);
                }
            }
            // sel_isMapped: a guest SEL is the address of its name, so a name
            // is a selector and NULL is not. MonoTouch's -respondsToSelector:
            // asks it first.
            {
                const uint32_t sel = bridge.guestCString("respondsToSelector:");
                printf("  %-46s %d\n", "sel_isMapped of a selector's name (1)",
                       static_cast<int>(call("_sel_isMapped", {sel})));
                printf("  %-46s %d\n", "...and of NULL (0)",
                       static_cast<int>(call("_sel_isMapped", {0})));
            }
            // A C string the bridge copied out, written in by the guest: the
            // next one with the same text is a copy that says it, as a phone's
            // -UTF8String answers a fresh buffer each time.
            {
                const uint32_t first = bridge.guestCString("ios32 copied text");
                if (first) memory.write<uint8_t>(first, 'X');
                const uint32_t again = bridge.guestCString("ios32 copied text");
                printf("  %-46s \"%s\"\n", "a copied string written over is made anew",
                       again ? reinterpret_cast<const char*>(memory.host(again)) : "(NULL)");
                printf("  %-46s \"%s\"\n", "...the first left as the guest wrote it",
                       first ? reinterpret_cast<const char*>(memory.host(first)) : "(NULL)");
                printf("  %-46s %d\n", "...the same text unwritten, one copy (1)",
                       bridge.guestCString("ios32 copied text") == again ? 1 : 0);
            }
            // asl_open answers a client and asl_new a message, and NULL is the
            // failure: Apigee's logger reports a failed asl_open through
            // itself, and a guest's worker recursed until its stack ran over
            // the object heap. asl_log's zero is success.
            {
                const uint32_t client = call("_asl_open", {0, 0, 0});
                printf("  %-46s %d\n", "asl_open answers a client (1)",
                       client && client != 0xDEADBEEFu ? 1 : 0);
                const uint32_t msg = call("_asl_new", {0});
                printf("  %-46s %d\n", "asl_new answers a message (1)",
                       msg && msg != 0xDEADBEEFu ? 1 : 0);
                num("asl_log succeeds (0)", call("_asl_log", {client, msg, 5, 0}));
            }
            // libcompression's buffer calls, six arguments with two on the
            // stack: a guest can decode its data with them. A round trip
            // through zlib (COMPRESSION_ZLIB, 0x205) gives the bytes back.
            {
                const uint32_t src = scratch + 0x5000, packed = scratch + 0x5400,
                               back = scratch + 0x5800;
                const char* text = "wait times, wait times, wait times";
                const uint32_t n = static_cast<uint32_t>(strlen(text));
                memcpy(memory.host(src), text, n);
                const uint32_t made = call("_compression_encode_buffer",
                                           {packed, 0x400, src, n, 0, 0x205});
                const uint32_t got = call("_compression_decode_buffer",
                                          {back, 0x400, packed, made, 0, 0x205});
                num("compression_encode_buffer packs it (1)", made > 0 && made < n ? 1 : 0);
                num("...and decode_buffer gives it back (1)",
                    got == n && memcmp(memory.host(back), text, n) == 0 ? 1 : 0);
            }
            // A framework NSValue's -objCType in the guest's spelling. A 32-bit
            // @encode(CGSize) is {CGSize=ff}; the host's value says
            // {CGSize=dd}, and a guest's -CGSizeValue can answer zero
            // unless the two strings match. -getValue: then writes the two
            // floats the spelling promises.
            {
                using MakeSize = void* (*)(void*, SEL, CGSize);
                void* v = reinterpret_cast<MakeSize>(objc_msgSend)(
                    (void*)objc_getClass("NSValue"), sel_registerName("valueWithCGSize:"),
                    CGSizeMake(474, 655));
                const uint32_t h = bridge.handleFor(v);
                const uint32_t send = loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                auto sendTo = [&](const char* sel, uint32_t a2) {
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = h;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = a2;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    if (send == UINT32_MAX || !bridge.dispatch(probe, send).handled) return 0u;
                    return probe.cpu().r[0];
                };
                text("a framework NSValue's objCType", sendTo("objCType", 0));
                const uint32_t out = scratch + 0x700;
                for (uint32_t k = 0; k < 16; ++k) memory.write<uint8_t>(out + k, 0xAA);
                sendTo("getValue:", out);
                float w = 0, hgt = 0;
                memcpy(&w, memory.host(out), 4);
                memcpy(&hgt, memory.host(out + 4), 4);
                num("...getValue: writes its width (474)", static_cast<uint32_t>(w));
                num("...and its height (655)", static_cast<uint32_t>(hgt));
                num("...and nothing past the eight bytes (170)", memory.read<uint8_t>(out + 8));
                // A pointer value is a guest word as well. Read back from
                // +valueWithPointer: into a four-byte local, the host's eight
                // bytes put zero in the r4 saved beside it.
                using MakePtr = void* (*)(void*, SEL, const void*);
                void* pv = reinterpret_cast<MakePtr>(objc_msgSend)(
                    (void*)objc_getClass("NSValue"), sel_registerName("valueWithPointer:"),
                    reinterpret_cast<const void*>(uintptr_t{0x12345678}));
                const uint32_t ph = bridge.handleFor(pv);
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                for (uint32_t k = 0; k < 16; ++k) memory.write<uint8_t>(out + k, 0xAA);
                probe.cpu().r[0] = ph;
                probe.cpu().r[1] = bridge.guestSelector("getValue:");
                probe.cpu().r[2] = out;
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                if (send != UINT32_MAX) bridge.dispatch(probe, send);
                num("a pointer value's getValue: (305419896)",
                    memory.read<uint32_t>(out));
                num("...and nothing past the four bytes (170)", memory.read<uint8_t>(out + 4));
                // And the other way: four bytes in the guest become the
                // pointer, not that word and whatever follows it.
                memory.write<uint32_t>(out, 0x12345678u);
                memory.write<uint32_t>(out + 4, 0xAAAAAAAAu);
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().r[0] = bridge.handleFor((void*)objc_getClass("NSValue"));
                probe.cpu().r[1] = bridge.guestSelector("valueWithBytes:objCType:");
                probe.cpu().r[2] = out;
                probe.cpu().r[3] = scratch + 0x780;
                memcpy(memory.host(scratch + 0x780), "^v", 3);
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                uint64_t back = 0;
                unsigned long made_count = 0;
                if (send != UINT32_MAX && bridge.dispatch(probe, send).handled) {
                    if (void* made = bridge.objectFor(probe.cpu().r[0])) {
                        using PtrOf = const void* (*)(void*, SEL);
                        using CountOf = unsigned long (*)(void*, SEL);
                        back = reinterpret_cast<uintptr_t>(reinterpret_cast<PtrOf>(objc_msgSend)(
                            made, sel_registerName("pointerValue")));
                        made_count = reinterpret_cast<CountOf>(objc_msgSend)(
                            made, sel_registerName("retainCount"));
                    }
                }
                printf("  %-46s %llu\n", "...valueWithBytes: of one takes four bytes",
                       static_cast<unsigned long long>(back));
                // And through the initialiser, sent to what +alloc answered:
                // the same four bytes, whatever word the frame keeps after
                // them. Two values made of one pointer beside two different
                // words are equal, as the keys of a dictionary have to be.
                {
                    using Alloc = void* (*)(void*, SEL);
                    auto initWith = [&](uint32_t beside) -> void* {
                        memory.write<uint32_t>(out, 0x12345678u);
                        memory.write<uint32_t>(out + 4, beside);
                        for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                        probe.cpu().r[0] = bridge.handleFor(reinterpret_cast<Alloc>(objc_msgSend)(
                            (void*)objc_getClass("NSValue"), sel_registerName("alloc")));
                        probe.cpu().r[1] = bridge.guestSelector("initWithBytes:objCType:");
                        probe.cpu().r[2] = out;
                        probe.cpu().r[3] = scratch + 0x780;
                        probe.cpu().sp() = scratch + 0x7000;
                        probe.cpu().lr() = 0;
                        if (send == UINT32_MAX || !bridge.dispatch(probe, send).handled)
                            return nullptr;
                        return bridge.objectFor(probe.cpu().r[0]);
                    };
                    void* first = initWith(0xAAAAAAAAu);
                    void* second = initWith(0x55555555u);
                    using PtrOf = const void* (*)(void*, SEL);
                    using Same = BOOL (*)(void*, SEL, void*);
                    using Count = unsigned long (*)(void*, SEL);
                    const uint64_t held = first
                        ? reinterpret_cast<uintptr_t>(reinterpret_cast<PtrOf>(objc_msgSend)(
                              first, sel_registerName("pointerValue")))
                        : 0;
                    printf("  %-46s %llu\n", "...initWithBytes: of one takes four bytes",
                           static_cast<unsigned long long>(held));
                    num("...and two of one pointer are equal (1)",
                        first && second &&
                            reinterpret_cast<Same>(objc_msgSend)(
                                first, sel_registerName("isEqual:"), second) ? 1 : 0);
                    // The initialiser's answer is its caller's: one reference
                    // more than the class method's answer has.
                    num("...and it is its caller's to release (1)",
                        first && made_count &&
                            reinterpret_cast<Count>(objc_msgSend)(
                                first, sel_registerName("retainCount")) == made_count + 1
                            ? 1 : 0);
                }
                // A struct of the guest's own with a selector and a double in
                // it, the way comScore keeps a timer: thirty-six bytes on the
                // device, because APCS puts the double on a word and the
                // struct with it. A guest's frame can have its saved registers
                // right behind the thirty-six, and -getValue: wrote sixty-four.
                {
                    const uint32_t in = scratch + 0x7a0, back_at = scratch + 0x800,
                                   enc = scratch + 0x880;
                    memcpy(memory.host(enc), "{CSTimer=@:@cdc@@}", 19);
                    for (uint32_t k = 0; k < 48; ++k) {
                        memory.write<uint8_t>(in + k, 0);
                        memory.write<uint8_t>(back_at + k, 0xAA);
                    }
                    const double interval = 86400.5;
                    memory.write<uint32_t>(in + 0, 0x40000010u);   // @
                    memory.write<uint32_t>(in + 4, enc);           // :
                    memory.write<uint8_t>(in + 12, 1);             // c
                    memcpy(memory.host(in + 16), &interval, 8);    // d, on a word
                    memory.write<uint8_t>(in + 24, 1);             // c
                    memory.write<uint32_t>(in + 28, 0x40000020u);  // @
                    memory.write<uint32_t>(in + 32, 0x40000030u);  // @
                    memory.write<uint32_t>(in + 36, 0xBBBBBBBBu);  // not the struct's
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = bridge.handleFor((void*)objc_getClass("NSValue"));
                    probe.cpu().r[1] = bridge.guestSelector("valueWithBytes:objCType:");
                    probe.cpu().r[2] = in;
                    probe.cpu().r[3] = enc;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    uint32_t timer = 0;
                    if (send != UINT32_MAX && bridge.dispatch(probe, send).handled)
                        timer = probe.cpu().r[0];
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = timer;
                    probe.cpu().r[1] = bridge.guestSelector("getValue:");
                    probe.cpu().r[2] = back_at;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    if (send != UINT32_MAX && timer) bridge.dispatch(probe, send);
                    double got = 0;
                    memcpy(&got, memory.host(back_at + 16), 8);
                    num("a guest struct's selector comes back (1)",
                        memory.read<uint32_t>(back_at + 4) == enc ? 1 : 0);
                    num("...its double, on a word (86400)", static_cast<uint32_t>(got));
                    num("...its last object (1073741872)", memory.read<uint32_t>(back_at + 32));
                    num("...and nothing past 36 bytes (170)", memory.read<uint8_t>(back_at + 36));
                }
            }
            // A framework method the guest exchanged with a twin of its own and
            // then sent by the twin's name, which now runs the framework's
            // body. A guest can do this to +[UIView animateWithDuration:delay:
            // options:animations:completion:]. The NSTimeInterval lists know
            // only the framework's name, so the twin's doubles were read as
            // one CGFloat word each. Here on a class of this side's own: one
            // name from the list and a twin that is not on it.
            {
                static double named_got = -1;
                Class pc = (Class)objc_getClass("Ios32ExchangeWidthsProbe");
                if (!pc) {
                    pc = objc_allocateClassPair((Class)objc_getClass("NSObject"),
                                                "Ios32ExchangeWidthsProbe", 0);
                    objc_registerClassPair(pc);
                    using Imp = id (*)(id, SEL, double);
                    const Imp named = [](id, SEL, double t) -> id {
                        named_got = t;
                        return nil;
                    };
                    const Imp twin = [](id, SEL, double) -> id { return nil; };
                    Class meta = object_getClass((id)pc);
                    class_addMethod(meta, sel_registerName("dateWithTimeIntervalSince1970:"),
                                    (IMP)named, "@24@0:8d16");
                    class_addMethod(meta,
                                    sel_registerName("ios32twin_dateWithTimeIntervalSince1970:"),
                                    (IMP)twin, "@24@0:8d16");
                }
                const uint32_t cls_h = bridge.handleFor((void*)pc);
                const uint32_t ma = call(
                    "_class_getClassMethod",
                    {cls_h, bridge.guestSelector("dateWithTimeIntervalSince1970:")});
                const uint32_t mb = call(
                    "_class_getClassMethod",
                    {cls_h, bridge.guestSelector("ios32twin_dateWithTimeIntervalSince1970:")});
                call("_method_exchangeImplementations", {ma, mb});
                const double when = 86400.5;
                uint64_t bits = 0;
                memcpy(&bits, &when, 8);
                call("_objc_msgSend",
                     {cls_h, bridge.guestSelector("ios32twin_dateWithTimeIntervalSince1970:"),
                      static_cast<uint32_t>(bits), static_cast<uint32_t>(bits >> 32)});
                num("an exchanged twin sends its double (86400)",
                    static_cast<uint32_t>(named_got));
                call("_method_exchangeImplementations", {ma, mb});

                // And a block with no signature, whose shape only the
                // framework's name is listed with.
                static int block_got = -1;
                Class bc = (Class)objc_getClass("Ios32ExchangeBlockProbe");
                if (!bc) {
                    bc = objc_allocateClassPair((Class)objc_getClass("NSObject"),
                                                "Ios32ExchangeBlockProbe", 0);
                    objc_registerClassPair(bc);
                    using BImp = void (*)(id, SEL, id);
                    const BImp named = [](id, SEL, id blk) { block_got = blk != nil; };
                    const BImp twin = [](id, SEL, id) {};
                    Class meta = object_getClass((id)bc);
                    class_addMethod(meta, sel_registerName("enumerateIndexesUsingBlock:"),
                                    (IMP)named, "v24@0:8@?16");
                    class_addMethod(meta,
                                    sel_registerName("ios32twin_enumerateIndexesUsingBlock:"),
                                    (IMP)twin, "v24@0:8@?16");
                }
                const uint32_t bc_h = bridge.handleFor((void*)bc);
                const uint32_t ba = call(
                    "_class_getClassMethod",
                    {bc_h, bridge.guestSelector("enumerateIndexesUsingBlock:")});
                const uint32_t bb = call(
                    "_class_getClassMethod",
                    {bc_h, bridge.guestSelector("ios32twin_enumerateIndexesUsingBlock:")});
                call("_method_exchangeImplementations", {ba, bb});
                // isa, flags (no signature), reserved, invoke, descriptor.
                const uint32_t lit = scratch + 0x6400, bdesc = scratch + 0x6440;
                memory.write<uint32_t>(bdesc, 0);
                memory.write<uint32_t>(bdesc + 4, 20);
                memory.write<uint32_t>(lit, bridge.handleFor((void*)objc_getClass("NSObject")));
                memory.write<uint32_t>(lit + 4, 0);
                memory.write<uint32_t>(lit + 8, 0);
                memory.write<uint32_t>(lit + 12, scratch + 0x6501);
                memory.write<uint32_t>(lit + 16, bdesc);
                call("_objc_msgSend",
                     {bc_h, bridge.guestSelector("ios32twin_enumerateIndexesUsingBlock:"), lit});
                num("...and its unsigned block gets a shape (1)",
                    static_cast<uint32_t>(block_got));
                call("_method_exchangeImplementations", {ba, bb});
            }
            // A native call that waited for the turn is looked up again: what
            // the receiver's classes answer its selector with now, or nothing
            // where the implementation it came in by is still one of theirs. A
            // guest exchanged -objectAtIndex: twice over in its +load methods,
            // and a framework thread's call that arrived between the two ran
            // the guest's method after the second, which then named itself.
            {
                using VImp = void (*)(id, SEL);
                const VImp first = [](id, SEL) {};
                const VImp second = [](id, SEL) {};
                const VImp own = [](id, SEL) {};
                const SEL s1 = sel_registerName("ios32MovedFirst");
                const SEL s2 = sel_registerName("ios32MovedSecond");
                Class base = (Class)objc_getClass("Ios32MovedBaseProbe");
                Class sub = (Class)objc_getClass("Ios32MovedSubProbe");
                if (!base) {
                    base = objc_allocateClassPair((Class)objc_getClass("NSObject"),
                                                  "Ios32MovedBaseProbe", 0);
                    objc_registerClassPair(base);
                    class_addMethod(base, s1, (IMP)first, "v16@0:8");
                    class_addMethod(base, s2, (IMP)second, "v16@0:8");
                    sub = objc_allocateClassPair(base, "Ios32MovedSubProbe", 0);
                    objc_registerClassPair(sub);
                    class_addMethod(sub, s1, (IMP)own, "v16@0:8");
                }
                id base_obj = class_createInstance(base, 0);
                id sub_obj = class_createInstance(sub, 0);
                num("a waited call still reached is left (1)",
                    movedWhileWaiting(base_obj, s1, (void*)first) == nullptr ? 1u : 0u);
                num("...and one a send to super came in by (1)",
                    movedWhileWaiting(sub_obj, s1, (void*)first) == nullptr ? 1u : 0u);
                Method m1 = class_getInstanceMethod(base, s1);
                Method m2 = class_getInstanceMethod(base, s2);
                method_exchangeImplementations(m1, m2);
                num("an exchanged-away one gets what is there (1)",
                    movedWhileWaiting(base_obj, s1, (void*)first) == (void*)second ? 1u : 0u);
                num("...the subclass by its own (1)",
                    movedWhileWaiting(sub_obj, s1, (void*)first) == (void*)own ? 1u : 0u);
                num("...its body under the new name is left (1)",
                    movedWhileWaiting(base_obj, s2, (void*)first) == nullptr ? 1u : 0u);
                method_exchangeImplementations(m1, m2);
                num("a selector nothing answers is left (1)",
                    movedWhileWaiting(base_obj, sel_registerName("ios32MovedNone"),
                                      (void*)first) == nullptr
                        ? 1u
                        : 0u);
                object_dispose(base_obj);
                object_dispose(sub_obj);
            }
            // A mutable data read from a file is the guest's to write: what
            // goes in through -mutableBytes is what -bytes reads on this side.
            // A guest can decrypt each texture in place that way and give
            // the data to UIImage, which was given the ciphertext.
            {
                const uint32_t send =
                    loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                const char* tmpd = getenv("TMPDIR");
                const std::string path = std::string(tmpd && *tmpd ? tmpd : "/tmp") +
                                         "/ios32-mutable-data-probe.bin";
                if (FILE* f = ::fopen(path.c_str(), "wb")) {
                    ::fwrite("cipher", 1, 6, f);
                    ::fclose(f);
                }
                auto sendTo = [&](uint32_t to, const char* sel, uint32_t a2) {
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = to;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = a2;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    if (send == UINT32_MAX || !bridge.dispatch(probe, send).handled) return 0u;
                    return probe.cpu().r[0];
                };
                using StrOf = void* (*)(void*, SEL, const char*);
                void* str = reinterpret_cast<StrOf>(objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                    path.c_str());
                const uint32_t data = sendTo(
                    bridge.handleFor((void*)objc_getClass("NSMutableData")),
                    "dataWithContentsOfFile:", bridge.handleFor(str));
                const uint32_t p = data ? sendTo(data, "mutableBytes", 0) : 0;
                bool same = false;
                if (p && memory.isMapped(p) && memcmp(memory.host(p), "cipher", 6) == 0) {
                    memcpy(memory.host(p), "PLAIN!", 6);
                    if (void* d = bridge.objectFor(data)) {
                        using LenOf = unsigned long (*)(void*, SEL);
                        using BytesOf = const void* (*)(void*, SEL);
                        const unsigned long n = reinterpret_cast<LenOf>(objc_msgSend)(
                            d, sel_registerName("length"));
                        const void* b = reinterpret_cast<BytesOf>(objc_msgSend)(
                            d, sel_registerName("bytes"));
                        same = n == 6 && b && memcmp(b, "PLAIN!", 6) == 0;
                    }
                }
                num("a file's mutable data keeps guest writes",
                    same ? 1 : 0);
                // And an immutable data, written through -bytes: a guest can
                // XOR every XML file it reads in place in
                // what -[NSData initWithData:] made, and NSXMLParser was given
                // the ciphertext. Both the placeholder's initialiser and the
                // class's convenience method, and the block goes back to the
                // heap with the data.
                auto writes = [&](uint32_t d) {
                    const uint32_t q = d ? sendTo(d, "bytes", 0) : 0;
                    if (!q || !memory.isMapped(q) || memcmp(memory.host(q), "cipher", 6) != 0) return 0;
                    memcpy(memory.host(q), "PLAIN!", 6);
                    void* o = bridge.objectFor(d);
                    if (!o) return 0;
                    using BytesOf = const void* (*)(void*, SEL);
                    const void* b = reinterpret_cast<BytesOf>(objc_msgSend)(
                        o, sel_registerName("bytes"));
                    return b && memcmp(b, "PLAIN!", 6) == 0 ? 1 : 0;
                };
                using ObjOf = void* (*)(void*, SEL, void*);
                void* src_data = reinterpret_cast<ObjOf>(objc_msgSend)(
                    (void*)objc_getClass("NSData"), sel_registerName("dataWithContentsOfFile:"),
                    str);
                // +alloc through the bridge, as the guest sends it, so the
                // ledger hears of the placeholder the initialiser consumes.
                const uint32_t placeholder =
                    sendTo(bridge.handleFor((void*)objc_getClass("NSData")), "alloc", 0);
                const uint32_t copied = placeholder
                    ? sendTo(placeholder, "initWithData:", bridge.handleFor(src_data)) : 0;
                num("an immutable data's -bytes keeps guest writes", writes(copied));
                // What an initialiser answers is the guest's to release; a
                // reference the ledger never heard of is declined.
                void* made = copied ? bridge.objectFor(copied) : nullptr;
                num("...and is the guest's to release", made && bridge.guestMayRelease(made) ? 1 : 0);
                // The block goes back to the heap when the data goes. Asked of
                // one made directly, because a handle holds what it names for
                // the session. Given back means held back: the heap quarantines
                // a freed block before it hands it out again.
                auto& heap = bridge.libc().heap();
                if (void* direct = bridge.makeGuestData("cipher", 6)) {
                    const uint64_t held_with = heap.quarantineBytes();
                    const size_t free_with = heap.freeBlocks();
                    using Release = void (*)(void*, SEL);
                    reinterpret_cast<Release>(objc_msgSend)(direct, sel_registerName("release"));
                    num("...and its block goes back with it",
                        heap.quarantineBytes() > held_with || heap.freeBlocks() > free_with ? 1 : 0);
                }
                const uint32_t read = sendTo(bridge.handleFor((void*)objc_getClass("NSData")),
                                             "dataWithContentsOfFile:", bridge.handleFor(str));
                num("...as a file's immutable data does", writes(read));
                ::remove(path.c_str());
            }
            // A CFMutableData the guest makes keeps what it writes through
            // CFDataGetMutableBytePtr: a guest can fread each first-run picture
            // into that pointer, and a host data only ever lent it a copy.
            {
                auto callC = [&](const char* sym, std::initializer_list<uint32_t> args) -> uint32_t {
                    const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                    if (idx == UINT32_MAX) return 0;
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    uint32_t i = 0;
                    for (uint32_t v : args) probe.cpu().r[i++] = v;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : 0;
                };
                const uint32_t d = callC("_CFDataCreateMutable", {0, 0});
                uint32_t same = 0;
                if (void* data = d ? bridge.objectFor(d) : nullptr) {
                    CFDataSetLength((CFMutableDataRef)data, 4);
                    const uint32_t p = callC("_CFDataGetMutableBytePtr", {d});
                    if (p && memory.isMapped(p)) {
                        memcpy(memory.host(p), "PNG!", 4);
                        same = memcmp(CFDataGetBytePtr((CFDataRef)data), "PNG!", 4) == 0 &&
                               CFDataGetLength((CFDataRef)data) == 4;
                    }
                }
                num("a CFMutableData keeps guest writes", same);
            }
            // A CoreGraphics reference the guest was only shown is not its to
            // release. A guest can end a texture load with
            // CGImageRelease([image CGImage]) and never release the UIImage;
            // let through, that took the UIImage's own reference, and the
            // session's end released the picture under it. The holder here
            // stands for the UIImage: one reference, kept by this side. A
            // colour for most of it, since its bridges are the generated ones
            // this host has too.
            {
                auto callC = [&](const char* sym, std::initializer_list<uint32_t> args) -> uint32_t {
                    const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                    if (idx == UINT32_MAX) return 0;
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    uint32_t i = 0;
                    for (uint32_t v : args) probe.cpu().r[i++] = v;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : 0;
                };
                auto count = [](const void* o) { return (long)CFGetRetainCount((CFTypeRef)o); };
                auto declined = [&] { return bridge.unownedReleasesDeclined(); };
                CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
                CGContextRef ctx = CGBitmapContextCreate(nullptr, 4, 4, 8, 16, space,
                                                         kCGImageAlphaPremultipliedLast);
                CGImageRef picture = ctx ? CGBitmapContextCreateImage(ctx) : nullptr;
                if (const uint32_t shown = picture ? bridge.handleFor((void*)picture) : 0) {
                    const long held = count(picture);
                    const uint64_t was = declined();
                    callC("_CGImageRelease", {shown});
                    num("a typed release of an image only shown is declined",
                        count(picture) == held && declined() == was + 1);
                    callC("_CFRelease", {shown});
                    num("...and a CFRelease of it",
                        count(picture) == held && declined() == was + 2);
                }
                const CGFloat parts[] = {0.25, 0.5, 0.75, 1};
                CGColorRef lent = CGColorCreate(space, parts);
                if (const uint32_t shown = lent ? bridge.handleFor((void*)lent) : 0) {
                    const long held = count(lent);
                    uint64_t was = declined();
                    callC("_CGColorRelease", {shown});
                    num("...and of a colour only shown",
                        count(lent) == held && declined() == was + 1);
                    // Retained, it has one to give back, and only the one.
                    was = declined();
                    const uint32_t kept = callC("_CGColorRetain", {shown});
                    const long with = count(lent);
                    callC("_CGColorRelease", {shown});
                    num("a reference the guest retained is given back",
                        kept == shown && with == held + 1 && count(lent) == held &&
                            declined() == was);
                    callC("_CGColorRelease", {shown});
                    num("...once", count(lent) == held && declined() == was + 1);
                }
                // What a Create function answered is the guest's, through the
                // type's own release and through CFRelease alike. The four
                // components are floats in the core registers.
                {
                    const uint32_t half = 0x3F000000u, one = 0x3F800000u;
                    uint64_t was = declined();
                    const uint32_t made = callC("_CGColorCreateGenericRGB", {half, one, half, one});
                    void* colour = made ? bridge.objectFor(made) : nullptr;
                    long held = colour ? count(colour) : 0;
                    callC("_CGColorRelease", {made});
                    num("a colour the guest made is released by its typed release",
                        colour && count(colour) == held - 1 && declined() == was);
                    callC("_CGColorRelease", {made});
                    num("...and a second release of it is declined",
                        colour && count(colour) == held - 1 && declined() == was + 1);
                    was = declined();
                    const uint32_t other = callC("_CGColorCreateGenericRGB", {one, half, one, half});
                    void* second = other ? bridge.objectFor(other) : nullptr;
                    held = second ? count(second) : 0;
                    callC("_CFRelease", {other});
                    num("...and one it made, by CFRelease",
                        second && count(second) == held - 1 && declined() == was);
                }
                // And everything that is not CoreGraphics' is as it was: a
                // CFRelease the ledger did not count still goes through.
                {
                    const uint64_t was = declined();
                    CFMutableStringRef text = CFStringCreateMutable(nullptr, 0);
                    const uint32_t word = bridge.handleFor((void*)text);
                    CFRetain(text);
                    const long held = count(text);
                    callC("_CFRelease", {word});
                    num("a CFRelease of a string only shown still goes through",
                        count(text) == held - 1 && declined() == was);
                }
                num("unowned releases declined in all", static_cast<uint32_t>(declined()));
                num("...and typed ones of other kinds let through",
                    static_cast<uint32_t>(bridge.unownedTypedReleasesPassed()));
                if (ctx) CGContextRelease(ctx);
                CGColorSpaceRelease(space);
            }
            // The count a guest reads is the one a device would have told it:
            // the handle table's two references are not in it, a release the
            // ledger declined is, and what is never deallocated says so in 32
            // bits. A guest can end a screen with `[d release]; while
            // ([d retainCount] > 1) [d release];` on a dictionary it made, and
            // went round that loop for good on a count that never fell below
            // the table's two.
            {
                const uint32_t send =
                    loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                auto sendTo = [&](uint32_t to, const char* sel, uint32_t a2) {
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = to;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = a2;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    if (send == UINT32_MAX || !bridge.dispatch(probe, send).handled) return 0u;
                    return probe.cpu().r[0];
                };
                auto countC = [&](uint32_t word) -> uint32_t {
                    const uint32_t idx =
                        loader.importIndexForTrap(loader.trapForSymbol("_CFGetRetainCount"));
                    if (idx == UINT32_MAX) return 0xDEAD;
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = word;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : 0xDEAD;
                };
                using Plain = void* (*)(void*, SEL);
                auto host = [&](void* o, const char* sel) {
                    return reinterpret_cast<Plain>(objc_msgSend)(o, sel_registerName(sel));
                };
                auto real = [](const void* o) { return (long)CFGetRetainCount((CFTypeRef)o); };
                auto made = [&] {
                    const uint32_t cls =
                        bridge.handleFor((void*)objc_getClass("NSMutableDictionary"));
                    const uint32_t placeholder = sendTo(cls, "alloc", 0);
                    return placeholder ? sendTo(placeholder, "initWithCapacity:", 6) : 0u;
                };
                // As such a guest writes it, on an object nobody else holds. The
                // bound is the probe's: a count that does not fall is a
                // failure here and not a hang.
                auto loop = [&](uint32_t d) {
                    int turns = 0;
                    while (static_cast<int32_t>(sendTo(d, "retainCount", 0)) > 1 &&
                           turns < 1000) {
                        sendTo(d, "release", 0);
                        ++turns;
                    }
                    return turns;
                };
                if (const uint32_t d = made()) {
                    void* o = bridge.objectFor(d);
                    num("a dictionary just made has a count of one", sendTo(d, "retainCount", 0));
                    num("...which CFGetRetainCount says too", countC(d));
                    num("...over the references this side holds", o ? real(o) - 1 : -1);
                    sendTo(d, "retain", 0);
                    num("...a retain makes it two", sendTo(d, "retainCount", 0));
                    sendTo(d, "release", 0);
                    sendTo(d, "release", 0);
                    num("the loop over a made object goes round no times", loop(d));
                    num("...and leaves the count at one", sendTo(d, "retainCount", 0));
                }
                // And on one a framework holds three times more than the device's
                // did: the guest's own reference goes, each turn after it is
                // declined and counted, and the object is not touched.
                if (const uint32_t d = made()) {
                    void* o = bridge.objectFor(d);
                    host(o, "retain");
                    host(o, "retain");
                    host(o, "retain");
                    num("a count has the framework's references in it",
                        sendTo(d, "retainCount", 0));
                    sendTo(d, "release", 0);
                    const long held = real(o);
                    num("...the loop still ends, in two turns", loop(d));
                    num("...at a count of one", sendTo(d, "retainCount", 0));
                    num("...and by CFGetRetainCount", countC(d));
                    num("...with every declined release left undone", real(o) == held ? 1 : 0);
                    sendTo(d, "release", 0);
                    num("...and never below one", sendTo(d, "retainCount", 0));
                    // A reference of its own again, and the count is what is
                    // there: the framework's three and this one.
                    sendTo(d, "retain", 0);
                    num("...a retain after it says what is there",
                        sendTo(d, "retainCount", 0));
                    sendTo(d, "release", 0);
                    host(o, "release");
                    host(o, "release");
                    host(o, "release");
                }
                // What is never deallocated answers UINT32_MAX, as a 32-bit
                // device did, by either spelling.
                void* null = host((void*)objc_getClass("NSNull"), "null");
                const uint32_t forever = bridge.handleFor(null);
                num("an immortal object's count is UINT32_MAX",
                    sendTo(forever, "retainCount", 0));
                num("...by CFGetRetainCount too", countC(forever));
                // The release that gives back the guest's last reference to
                // an object watched for it is noticed, once: that is where a
                // window the guest made and let go of comes off the screen,
                // as it did when a device deallocated it. Only the last, only
                // a release that reaches the object now, and only an object
                // that is watched.
                auto releaseC = [&](uint32_t word) {
                    const uint32_t idx =
                        loader.importIndexForTrap(loader.trapForSymbol("_CFRelease"));
                    if (idx == UINT32_MAX) return;
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = word;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    bridge.dispatch(probe, idx);
                };
                auto letGo = [&] { return static_cast<uint32_t>(bridge.lastReferencesLetGo()); };
                if (const uint32_t d = made()) {
                    bridge.watchForLastReference(bridge.objectFor(d));
                    const uint32_t before = letGo();
                    sendTo(d, "retain", 0);
                    sendTo(d, "release", 0);
                    num("a release that leaves the guest a reference is not its last",
                        letGo() - before);
                    sendTo(d, "release", 0);
                    num("...the release of the last one is", letGo() - before);
                    sendTo(d, "release", 0);
                    sendTo(d, "retain", 0);
                    sendTo(d, "release", 0);
                    num("...and is told once, whatever is sent after", letGo() - before);
                }
                if (const uint32_t d = made()) {
                    bridge.watchForLastReference(bridge.objectFor(d));
                    const uint32_t before = letGo();
                    sendTo(d, "autorelease", 0);
                    num("an autorelease of the last is a pool's still", letGo() - before);
                    sendTo(d, "retain", 0);
                    sendTo(d, "release", 0);
                    num("...and no release after it is taken for the last", letGo() - before);
                }
                if (const uint32_t d = made()) {
                    bridge.watchForLastReference(bridge.objectFor(d));
                    const uint32_t before = letGo();
                    sendTo(d, "retain", 0);
                    sendTo(d, "autorelease", 0);
                    sendTo(d, "release", 0);
                    num("...nor after an autorelease that was not the last", letGo() - before);
                }
                if (const uint32_t d = made()) {
                    const uint32_t before = letGo();
                    sendTo(d, "release", 0);
                    num("the last reference to an object nobody watches is nothing",
                        letGo() - before);
                }
                if (const uint32_t d = made()) {
                    bridge.watchForLastReference(bridge.objectFor(d));
                    const uint32_t before = letGo();
                    releaseC(d);
                    num("a CFRelease of the last is the same release", letGo() - before);
                }
                // And an instance of a class of the guest's own, which the
                // ledger does not count: a window of a guest class is one,
                // and its guest references are counted from its +alloc by
                // every way the guest takes and gives one back.
                auto callC = [&](const char* sym, uint32_t a0, uint32_t a1 = 0) -> uint32_t {
                    const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                    if (idx == UINT32_MAX) return 0;
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = a0;
                    probe.cpu().r[1] = a1;
                    probe.cpu().r[2] = 0;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : 0;
                };
                const char* own = "Ios32LastReferenceProbe";
                memcpy(memory.host(name_at), own, strlen(own) + 1);
                const uint32_t own_cls = callC(
                    "_objc_allocateClassPair",
                    bridge.handleFor((void*)objc_getClass("NSObject")), name_at);
                callC("_objc_registerClassPair", own_cls);
                auto mine = [&] {
                    const uint32_t obj = callC("_class_createInstance", own_cls);
                    // Held once more by the probe, as a window is by this
                    // side: the guest's last release does not free it.
                    if (void* o = obj ? bridge.objectFor(obj) : nullptr) {
                        host(o, "retain");
                        bridge.watchInstanceForLastReference(o);
                    }
                    return obj;
                };
                if (const uint32_t g = mine()) {
                    const uint32_t before = letGo();
                    sendTo(g, "retain", 0);
                    callC("_objc_retain", g);
                    sendTo(g, "release", 0);
                    callC("_objc_release", g);
                    num("a guest instance still held by the guest is not let go of",
                        letGo() - before);
                    sendTo(g, "release", 0);
                    num("...its last release is the one", letGo() - before);
                    sendTo(g, "retain", 0);
                    sendTo(g, "release", 0);
                    num("...told once", letGo() - before);
                }
                if (const uint32_t g = mine()) {
                    const uint32_t before = letGo();
                    sendTo(g, "retain", 0);
                    sendTo(g, "autorelease", 0);
                    sendTo(g, "release", 0);
                    num("...and never after an autorelease", letGo() - before);
                }
                if (const uint32_t g = mine()) {
                    const uint32_t before = letGo();
                    callC("_objc_release", g);
                    num("...by objc_release as by the message", letGo() - before);
                }
            }
            // CCHmacFinal writes the digest the context was started for and not
            // a byte more. It is told nothing but the context and where to
            // write, and the bridge used to write the longest digest there is:
            // a guest's 20-byte SHA-1 local on the stack
            // got 44 zeros after it, over the saved registers, and its
            // signing method returned to address 0.
            {
                auto callC = [&](const char* sym, std::initializer_list<uint32_t> args) -> uint32_t {
                    const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                    if (idx == UINT32_MAX) return 0;
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    uint32_t i = 0;
                    for (uint32_t v : args) probe.cpu().r[i++] = v;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : 0;
                };
                const uint32_t ctx = scratch + 0x7400, key = scratch + 0x7600,
                               msg = scratch + 0x7620, out = scratch + 0x7680;
                memcpy(memory.host(key), "secret", 6);
                memcpy(memory.host(msg), "GET&http", 8);
                memset(memory.host(out), 0xAA, 64);
                callC("_CCHmacInit", {ctx, 0 /* kCCHmacAlgSHA1 */, key, 6});
                callC("_CCHmacUpdate", {ctx, msg, 8});
                callC("_CCHmacFinal", {ctx, out});
                uint8_t want[CC_SHA1_DIGEST_LENGTH];
                CCHmac(kCCHmacAlgSHA1, "secret", 6, "GET&http", 8, want);
                const uint8_t* got = memory.host(out);
                bool past = true;
                for (int i = CC_SHA1_DIGEST_LENGTH; i < 64; ++i) past = past && got[i] == 0xAA;
                num("a streamed SHA-1 HMAC is the digest", memcmp(got, want, sizeof want) == 0 ? 1 : 0);
                num("...and nothing past its 20 bytes is written", past ? 1 : 0);
            }
            // -[NSInvocation getReturnValue:] of a BOOL writes one byte. The
            // guest packs whatever comes next right above it -- TuneIfa's
            // saved r8 -- and four bytes zeroed it.
            {
                const uint32_t send =
                    loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                using SigOf = void* (*)(void*, SEL, const char*);
                using InvOf = void* (*)(void*, SEL, void*);
                using SetRet = void (*)(void*, SEL, void*);
                void* sig = reinterpret_cast<SigOf>(objc_msgSend)(
                    (void*)objc_getClass("NSMethodSignature"),
                    sel_registerName("signatureWithObjCTypes:"), "c@:");
                void* inv = sig ? reinterpret_cast<InvOf>(objc_msgSend)(
                                      (void*)objc_getClass("NSInvocation"),
                                      sel_registerName("invocationWithMethodSignature:"), sig)
                                : nullptr;
                uint32_t answer = 0;
                if (inv && send != UINT32_MAX) {
                    char yes = 1;
                    reinterpret_cast<SetRet>(objc_msgSend)(inv, sel_registerName("setReturnValue:"),
                                                           &yes);
                    const uint32_t buf = scratch + 0x6000;
                    memory.write<uint32_t>(buf, 0xAAAAAAAAu);
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = bridge.handleFor(inv);
                    probe.cpu().r[1] = bridge.guestSelector("getReturnValue:");
                    probe.cpu().r[2] = buf;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    if (bridge.dispatch(probe, send).handled) answer = memory.read<uint32_t>(buf);
                }
                printf("  %-46s %u\n", "a BOOL return is written one byte wide", answer);
            }
            // The UTF8String of the string -initWithData:encoding: makes of a
            // file that is not there: "", a pointer to a zero, never NULL.
            // A guest's in-game promotion code took strlen of it and read the
            // byte before.
            {
                const uint32_t send =
                    loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                // Every step as the guest sends it: +alloc, the initialiser
                // with a nil data, then -UTF8String of what came back.
                auto sendWords = [&](uint32_t self, const char* sel, uint32_t a2,
                                     uint32_t a3) -> uint32_t {
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = self;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = a2;
                    probe.cpu().r[3] = a3;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    return bridge.dispatch(probe, send).handled ? probe.cpu().r[0] : 0xDEADBEEF;
                };
                uint32_t answer = 0;
                if (send != UINT32_MAX) {
                    const uint32_t alloc = sendWords(
                        bridge.handleFor((void*)objc_getClass("NSString")), "alloc", 0, 0);
                    const uint32_t empty = alloc && alloc != 0xDEADBEEF
                                               ? sendWords(alloc, "initWithData:encoding:", 0, 4)
                                               : 0;
                    const uint32_t p = empty && empty != 0xDEADBEEF
                                           ? sendWords(empty, "UTF8String", 0, 0)
                                           : 0;
                    answer = p && p != 0xDEADBEEF ? 1 + memory.read<uint8_t>(p) : 0;
                }
                printf("  %-46s %u\n", "an empty string's UTF8String is a zero", answer);
                // And a long one comes over whole: the 64 KB guard for a
                // pointer of unknown kind answered NULL for a declared char*.
                uint32_t length = 0;
                if (send != UINT32_MAX) {
                    std::string text(100000, 'a');
                    using WithUTF8 = void* (*)(void*, SEL, const char*);
                    void* big = reinterpret_cast<WithUTF8>(objc_msgSend)(
                        (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                        text.c_str());
                    const uint32_t p = big ? sendWords(bridge.handleFor(big), "UTF8String", 0, 0) : 0;
                    if (p && p != 0xDEADBEEF)
                        while (length < 200000 && memory.read<uint8_t>(p + length)) ++length;
                }
                printf("  %-46s %u\n", "a 100000-byte string's UTF8String is whole", length);
                // And the bytes after the zero are zeros, as CF's buffer left
                // them, even once the heap has moved on and the cached copy is
                // handed back: a guest's AES key can be 32 bytes copied from
                // the -UTF8String of a 15-letter passphrase.
                uint32_t zeros = 0;
                if (send != UINT32_MAX) {
                    using WithUTF8 = void* (*)(void*, SEL, const char*);
                    void* pass = reinterpret_cast<WithUTF8>(objc_msgSend)(
                        (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                        "a15letterphrase");
                    const uint32_t h = pass ? bridge.handleFor(pass) : 0;
                    uint32_t p = h ? sendWords(h, "UTF8String", 0, 0) : 0;
                    if (const uint32_t next = bridge.allocGuest(64))
                        memset(memory.host(next), 0xAB, 64);
                    if (p && p != 0xDEADBEEF) p = sendWords(h, "UTF8String", 0, 0);
                    if (p && p != 0xDEADBEEF && memcmp(memory.host(p), "a15letterphrase", 16) == 0)
                        while (zeros < 16 && memory.read<uint8_t>(p + 16 + zeros) == 0) ++zeros;
                }
                printf("  %-46s %u\n", "a UTF8String's zero is followed by zeros", zeros);
            }
            // A @dynamic BOOL a category declares on CALayer gets accessors
            // that keep its value -- CALayer's own never arrive for a property
            // added after CALayer has been used (AsyncDisplayKit's
            // trick) -- and so does an object property whose getter is its own
            // name, which -valueForKey: storage would have recursed through.
            {
                dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY);
                void* layer_class = (void*)objc_getClass("CALayer");
                uint32_t answer = 0;
                if (layer_class) {
                    bridge.addLayerDynamicAccessors(
                        layer_class, "ios32ProbeFlag", {"T", "D", "N", "G", "S"},
                        {"c", "", "", "ios32_isProbeFlag", "ios32_setProbeFlag:"});
                    bridge.addLayerDynamicAccessors(layer_class, "ios32ProbeThing",
                                                    {"T", "&", "D", "N"},
                                                    {"@\"NSString\"", "", "", ""});
                    using New = void* (*)(void*, SEL);
                    using SetC = void (*)(void*, SEL, char);
                    using GetC = char (*)(void*, SEL);
                    using SetO = void (*)(void*, SEL, void*);
                    using GetO = void* (*)(void*, SEL);
                    using StrOf = void* (*)(void*, SEL, const char*);
                    void* layer = reinterpret_cast<New>(objc_msgSend)(layer_class,
                                                                      sel_registerName("new"));
                    reinterpret_cast<SetC>(objc_msgSend)(layer, sel_registerName("ios32_setProbeFlag:"), 1);
                    const char got = reinterpret_cast<GetC>(objc_msgSend)(
                        layer, sel_registerName("ios32_isProbeFlag"));
                    void* str = reinterpret_cast<StrOf>(objc_msgSend)(
                        (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                        "thing");
                    reinterpret_cast<SetO>(objc_msgSend)(layer, sel_registerName("setIos32ProbeThing:"), str);
                    void* back = reinterpret_cast<GetO>(objc_msgSend)(
                        layer, sel_registerName("ios32ProbeThing"));
                    answer = got == 1 && back == str ? 1 : 0;
                }
                num("a layer's @dynamic BOOL keeps its value", answer);
            }
            // A packed PCM description with the wrong frame size, put right
            // and then accepted: 8 kHz mono 16-bit with four
            // bytes a frame is 'fmt?' to today's AudioQueueNewOutput.
            {
                AudioStreamBasicDescription f{};
                f.mSampleRate = 8000;
                f.mFormatID = kAudioFormatLinearPCM;
                f.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
                f.mBytesPerPacket = 4;
                f.mFramesPerPacket = 1;
                f.mBytesPerFrame = 4;
                f.mChannelsPerFrame = 1;
                f.mBitsPerChannel = 16;
                const bool changed = ios32::normalisePackedPCM(f);
                AudioQueueRef q = nullptr;
                const OSStatus st = AudioQueueNewOutput(
                    &f, [](void*, AudioQueueRef, AudioQueueBufferRef) {}, nullptr, nullptr,
                    nullptr, 0, &q);
                if (q) AudioQueueDispose(q, true);
                num("a mono 16-bit packed PCM made 2 bytes a frame",
                    changed && f.mBytesPerFrame == 2 && f.mBytesPerPacket == 2 && st == noErr);
            }
            // Linear PCM that says its packet is the 1024 frames a buffer
            // of it holds: one frame a packet is what a queue is made from,
            // with the frame as the guest gave it. And a description that is
            // already so is left alone.
            {
                AudioStreamBasicDescription f{};
                f.mSampleRate = 44100;
                f.mFormatID = kAudioFormatLinearPCM;
                f.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
                f.mBytesPerPacket = 4096;
                f.mFramesPerPacket = 1024;
                f.mBytesPerFrame = 4;
                f.mChannelsPerFrame = 2;
                f.mBitsPerChannel = 16;
                const bool changed = ios32::normalisePackedPCM(f);
                AudioQueueRef q = nullptr;
                const OSStatus st = AudioQueueNewOutput(
                    &f, [](void*, AudioQueueRef, AudioQueueBufferRef) {}, nullptr, nullptr,
                    nullptr, 0, &q);
                if (q) AudioQueueDispose(q, true);
                const bool again = ios32::normalisePackedPCM(f);
                num("a 1024-frame PCM packet made one frame",
                    changed && !again && f.mBytesPerFrame == 4 && f.mBytesPerPacket == 4 &&
                        f.mFramesPerPacket == 1 && st == noErr);
                // The same with no packed flag and no frame size given.
                AudioStreamBasicDescription g{};
                g.mSampleRate = 22050;
                g.mFormatID = kAudioFormatLinearPCM;
                g.mFormatFlags = kAudioFormatFlagIsSignedInteger;
                g.mBytesPerPacket = 2048;
                g.mFramesPerPacket = 1024;
                g.mChannelsPerFrame = 1;
                g.mBitsPerChannel = 16;
                ios32::normalisePackedPCM(g);
                // And a compressed format is nobody's to rewrite.
                AudioStreamBasicDescription m{};
                m.mFormatID = kAudioFormatMPEG4AAC;
                m.mFramesPerPacket = 1024;
                m.mChannelsPerFrame = 2;
                m.mBitsPerChannel = 16;
                num("...no frame size worked out, AAC left alone",
                    g.mBytesPerFrame == 2 && g.mBytesPerPacket == 2 && g.mFramesPerPacket == 1 &&
                        !ios32::normalisePackedPCM(m) && m.mFramesPerPacket == 1024);
            }
            // -[NSNumber decimalValue], whose NSDecimal is bitfields and which
            // NSMethodSignature could not size: the invocation was given no
            // room for its 20 bytes and the host wrote them through null.
            // 2.5 is mantissa 25, exponent -1.
            {
                using MakeNum = void* (*)(void*, SEL, double);
                void* n = reinterpret_cast<MakeNum>(objc_msgSend)(
                    (void*)objc_getClass("NSNumber"), sel_registerName("numberWithDouble:"), 2.5);
                const uint32_t h = bridge.handleFor(n);
                const uint32_t stret =
                    loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend_stret"));
                const uint32_t out = scratch + 0x740;
                for (uint32_t k = 0; k < 24; ++k) memory.write<uint8_t>(out + k, 0xAA);
                bool sent = false;
                if (stret != UINT32_MAX) {
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().r[0] = out;
                    probe.cpu().r[1] = h;
                    probe.cpu().r[2] = bridge.guestSelector("decimalValue");
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    sent = bridge.dispatch(probe, stret).handled;
                }
                num("decimalValue is answered (1)", sent ? 1 : 0);
                num("...its exponent byte (255)", memory.read<uint8_t>(out));
                num("...its first digit word (25)", memory.read<uint16_t>(out + 4));
                num("...and nothing past the 20 bytes (170)", memory.read<uint8_t>(out + 20));
            }

            // The centre of the whole family. UIApplicationDelegate declares
            // nothing required and everything optional, so the same selector
            // asked for both ways is the test that the four lists are four
            // lists and not one.
            describe(app_delegate, "application:didFinishLaunchingWithOptions:",
                     false, true);
            text("an optional method's encoding", memory.read<uint32_t>(desc + 4));
            text("...and the selector handed back with it",
                 memory.read<uint32_t>(desc));
            describe(app_delegate, "application:didFinishLaunchingWithOptions:",
                     true, true);
            num("...the same one asked for as required",
                memory.read<uint32_t>(desc));
            describe(app_delegate, "applicationDidNotEverExist:", false, true);
            num("a selector the protocol does not declare",
                memory.read<uint32_t>(desc));
            // -isEqual: belongs to NSObject, which UIApplicationDelegate
            // incorporates rather than declares. Finding it is the recursion
            // into the protocol list working.
            describe(app_delegate, "isEqual:", true, true);
            text("a method reached through <NSObject>", memory.read<uint32_t>(desc + 4));

            memory.write<uint32_t>(out, 0xFFFFFFFFu);
            uint32_t list = call("_protocol_copyMethodDescriptionList",
                                 {app_delegate, 0, 1, out});
            num("optional instance methods it declares", memory.read<uint32_t>(out));
            num("...the array is in the arena free() covers", inMallocArena(list) ? 1 : 0);
            text("...and the first of them",
                 list ? memory.read<uint32_t>(list) : 0u);
            // Given back through the guest's own free, which is the half that
            // was wrong to begin with: an array built on the object heap
            // reaches GuestHeap::free below its own base and is dropped
            // without being reclaimed, so the guest frees it and keeps it for
            // ever. malloc_size is what says which happened -- the arena
            // answers with the block's size while it holds it and with nothing
            // once it has taken it back. The address itself does not come
            // straight back, and should not: freed blocks are quarantined
            // before reuse, deliberately.
            num("...and the arena knows how big it is",
                call("_malloc_size", {list}));
            call("_free", {list});
            num("...and has taken it back afterwards",
                call("_malloc_size", {list}));
            memory.write<uint32_t>(out, 0xFFFFFFFFu);
            call("_protocol_copyMethodDescriptionList", {app_delegate, 1, 1, out});
            num("required instance methods it declares", memory.read<uint32_t>(out));
            memory.write<uint32_t>(out, 0xFFFFFFFFu);
            call("_protocol_copyMethodDescriptionList", {ns_object, 1, 1, out});
            num("required instance methods NSObject declares",
                memory.read<uint32_t>(out));

            memory.write<uint32_t>(out, 0xFFFFFFFFu);
            uint32_t subs = call("_protocol_copyProtocolList", {app_delegate, out});
            num("protocols it incorporates", memory.read<uint32_t>(out));
            const uint32_t sub = subs ? memory.read<uint32_t>(subs) : 0;
            text("...and it is", call("_protocol_getName", {sub}));
            num("...named by the record the guest already had",
                sub && sub == ns_object ? 1 : 0);

            num("it conforms to NSObject",
                call("_protocol_conformsToProtocol", {app_delegate, ns_object}));
            num("NSObject does not conform to it",
                call("_protocol_conformsToProtocol", {ns_object, app_delegate}));
            num("nor does an unrelated protocol",
                call("_protocol_conformsToProtocol", {coding, app_delegate}));
            num("a protocol equals itself",
                call("_protocol_isEqual", {app_delegate, app_delegate}));
            num("and not another",
                call("_protocol_isEqual", {app_delegate, ns_object}));

            // The other shape. objc_getProtocol answers with a token, which is
            // a tagged index and not an address, and the same calls have to
            // take it -- including against one of the guest's own records,
            // which is the only pairing where the two runtimes have to agree
            // about anything.
            memcpy(memory.host(name_at), "NSObject", 9);
            const uint32_t token = call("_objc_getProtocol", {name_at});
            num("objc_getProtocol answers with a token",
                token & 0x80000000u ? 1 : 0);
            text("...whose name reads back", call("_protocol_getName", {token}));
            describe(token, "isEqual:", true, true);
            text("...and it declares -isEqual:", memory.read<uint32_t>(desc));
            num("the guest's record conforms to the host's",
                call("_protocol_conformsToProtocol", {app_delegate, token}));
            num("...and the host's is equal to the guest's",
                call("_protocol_isEqual", {token, ns_object}));

            // Words that are not protocols at all, which is what a guest
            // reaching one of these with a stale value hands over.
            describe(0, "isEqual:", true, true);
            num("a null protocol describes nothing", memory.read<uint32_t>(desc));
            describe(0xC0301000u, "isEqual:", true, true);
            num("a mapped page that is not a protocol_t",
                memory.read<uint32_t>(desc));
            num("nor does a word from nowhere conform",
                call("_protocol_conformsToProtocol", {0x7F000000u, ns_object}));

            // Not a protocol call, but one of this dispatch's own: a CFString's
            // bytes by pointer, where the era's CoreFoundation kept a plain-ASCII
            // string. Two guests' UUIDs went from here to
            // +stringWithCString:encoding:, and NULL raised there.
            memcpy(memory.host(name_at), "alpha", 6);
            const uint32_t str = call("_CFStringCreateWithCString", {0, name_at, 0x08000100u});
            text("CFStringGetCStringPtr in UTF-8",
                 call("_CFStringGetCStringPtr", {str, 0x08000100u}));
            num("...and in UTF-16 there are no such bytes",
                call("_CFStringGetCStringPtr", {str, 0x0100u}));
            // host_statistics(HOST_VM_INFO), which an app of the era multiplied
            // by the page size without checking it had worked: one
            // allocated the free memory less 2 KB and bzero'd NULL when it
            // was refused.
            {
                const uint32_t info = name_at + 64, count = name_at + 128;
                memory.write<uint32_t>(count, 15);
                num("host_statistics(HOST_VM_INFO) answers",
                    call("_host_statistics", {0, 2, info, count}));
                num("...with free pages", memory.read<uint32_t>(info));
                num("...and an unknown flavor is still refused",
                    call("_host_statistics", {0, 99, info, count}));
            }
            // A frame chain walked into a page closed under it, which the span
            // table still calls mapped: a guest thread back from a sleep while
            // the next launch empties the window. The walk names the two frames
            // it could read and stops, rather than ending the process.
            {
                const uint32_t page = static_cast<uint32_t>(getpagesize());
                const uint32_t closed = (scratch + 0x200 + page - 1) & ~(page - 1);
                if (closed + page <= scratch + span) {
                    const uint32_t a = scratch + 0x100, b = scratch + 0x180;
                    memory.write<uint32_t>(a, b);
                    memory.write<uint32_t>(a + 4, 0x1234);
                    memory.write<uint32_t>(b, closed + 0x10);
                    memory.write<uint32_t>(b + 4, 0x2346);
                    mprotect(memory.host(closed), page, PROT_NONE);
                    const std::string chain = bridge.guestCallChain(a);
                    mprotect(memory.host(closed), page, PROT_READ | PROT_WRITE);
                    printf("  a call chain into a closed page  \"%s\"\n", chain.c_str());
                }
            }
            // A perform the guest asked for later holds its target until it
            // fires; the teardown cancels what is pending, which gives that
            // reference back, and passes over an address no longer an object.
            // Sent as the guest sends it, through objc_msgSend: the delay is a
            // double, which takes the send down the NSInvocation path, and a
            // note made on the other path alone was never reached.
            {
                auto send = [](id o, const char* sel) {
                    return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel));
                };
                id target = send(send((id)objc_getClass("NSObject"), "alloc"), "init");
                const uint32_t receiver = bridge.handleFor((void*)target);
                const uint32_t perform_name = scratch + 0x6000, performed = scratch + 0x6100;
                memcpy(memory.host(perform_name), "performSelector:withObject:afterDelay:", 39);
                memcpy(memory.host(performed), "description", 12);
                const double delay = 100.0;
                uint64_t bits;
                memcpy(&bits, &delay, 8);
                const CFIndex before = CFGetRetainCount((CFTypeRef)target);
                call("_objc_msgSend", {receiver, perform_name, performed, 0,
                                       static_cast<uint32_t>(bits),
                                       static_cast<uint32_t>(bits >> 32)});
                const CFIndex held = CFGetRetainCount((CFTypeRef)target) - before + 1;
                bridge.noteDelayedPerform(reinterpret_cast<const void*>(uintptr_t{0x7F000000u}));
                const size_t asked = bridge.cancelDelayedPerforms();
                num("a pending perform is let go at the end (1)",
                    held == 2 && CFGetRetainCount((CFTypeRef)target) == before ? 1u : 0u);
                num("...asking only of what is still an object (1)", static_cast<uint32_t>(asked));
                num("...and nothing is asked twice (0)",
                    static_cast<uint32_t>(bridge.cancelDelayedPerforms()));
                send(target, "release");
            }
            // What a category displaces when the class only inherited the
            // method: NSMutableArray answers -firstObject with NSArray's.
            {
                SEL first = sel_registerName("firstObject");
                void* inherited =
                    bridge.inheritedForCategory((const void*)objc_getClass("NSMutableArray"), first);
                num("a category over an inherited method (1)",
                    inherited && inherited == (void*)class_getMethodImplementation(
                                                  objc_getClass("NSArray"), first)
                        ? 1u : 0u);
                num("...and over nothing at all (0)",
                    bridge.inheritedForCategory((const void*)objc_getClass("NSMutableArray"),
                                                sel_registerName("ios32NothingAnswersThis"))
                        ? 1u : 0u);
            }
            // The runtime's own records of a class cost nothing to hand over.
            //
            // A Method, an Ivar and an objc_property_t go to the guest as
            // tokens, and a token used to be asked, when it was made, whether
            // its pointer was an object: the first word read as an isa and
            // looked up among the registered classes. A record's first word is
            // a name, an offset's address or a selector, which nothing has
            // seen before, and each such word is answered from the runtime's
            // whole class list. A guest that walked its class chain with
            // class_copyPropertyList paid for that list once per property. The
            // class here is made now, so that no earlier arm and no earlier
            // run of the same process has been told about its records.
            {
                Class made = objc_allocateClassPair((Class)objc_getClass("NSObject"),
                                                    "Ios32MetadataCostProbe", 0);
                unsigned added = 0;
                for (unsigned i = 0; made && i < 24; ++i) {
                    char name[32];
                    snprintf(name, sizeof name, "ios32CostProbe%u", i);
                    const objc_property_attribute_t attrs[] = {{"T", "i"}, {"N", ""}};
                    added += class_addProperty(made, name, attrs, 2) ? 1 : 0;
                    class_addMethod(made, sel_registerName(name),
                                    class_getMethodImplementation(made, sel_registerName("hash")),
                                    "i@:");
                    class_addIvar(made, name, sizeof(int), 2, "i");
                }
                if (made) objc_registerClassPair(made);
                const uint32_t made_h = made ? bridge.handleFor((void*)made) : 0u;
                // Whatever registering and naming the class costs is paid
                // before the count starts.
                call("_class_getName", {made_h});
                auto listed = [&](const char* sym, uint32_t cls_h, uint32_t* first) {
                    memory.write<uint32_t>(out, 0);
                    const uint32_t list = call(sym, {cls_h, out});
                    if (first) *first = list && list != 0xDEADBEEFu ? memory.read<uint32_t>(list) : 0u;
                    return memory.read<uint32_t>(out);
                };
                uint64_t before = ObjCBridge::classListRebuilds();
                uint32_t a_property = 0, a_method = 0, an_ivar = 0;
                const uint32_t n_props = listed("_class_copyPropertyList", made_h, &a_property);
                num("properties listed of a class made now (24)", added == 24 ? n_props : 0u);
                num("...and the class lists read for them (0 or 1)",
                    static_cast<uint32_t>(ObjCBridge::classListRebuilds() - before));
                before = ObjCBridge::classListRebuilds();
                num("its methods listed (24)", listed("_class_copyMethodList", made_h, &a_method));
                num("its ivars listed (24)", listed("_class_copyIvarList", made_h, &an_ivar));
                memcpy(memory.host(name_at), "ios32CostProbe7", 16);
                const uint32_t by_name = call("_class_getProperty", {made_h, name_at});
                const uint32_t ivar_by_name =
                    call("_class_getInstanceVariable", {made_h, name_at});
                const uint32_t method_by_name = call(
                    "_class_getInstanceMethod", {made_h, bridge.guestSelector("ios32CostProbe7")});
                num("...and the class lists read for those and three asked by name (0 or 1)",
                    static_cast<uint32_t>(ObjCBridge::classListRebuilds() - before));
                num("each is a token (1)",
                    (a_property >> 31) && (a_method >> 31) && (an_ivar >> 31) && (by_name >> 31) &&
                            (ivar_by_name >> 31) && (method_by_name >> 31)
                        ? 1u : 0u);
                // NSObject itself, which is where the walk up a class chain
                // ends: as many records as the framework gave it.
                before = ObjCBridge::classListRebuilds();
                const uint32_t nso = bridge.handleFor((void*)objc_getClass("NSObject"));
                const uint32_t nso_props = listed("_class_copyPropertyList", nso, nullptr);
                const uint32_t nso_methods = listed("_class_copyMethodList", nso, nullptr);
                num("NSObject has properties and methods to list (1)",
                    nso_props >= 2 && nso_methods >= 20 ? 1u : 0u);
                num("...and the class lists read for them (0 or 1)",
                    static_cast<uint32_t>(ObjCBridge::classListRebuilds() - before));
                // A record's token is still no object where an object goes,
                // and names what it named: the answers are the runtime's. (A
                // Method is not asked here: this host's runtime hands a signed
                // one out with its top bit set, which reads as a tagged
                // pointer before and after.)
                text("the name behind a property's token", call("_property_getName", {by_name}));
                num("a property's token is no object (1)",
                    bridge.opaqueThatIsNoObject(bridge.objectFor(by_name)) ? 1u : 0u);
                num("...nor an ivar's (1)",
                    bridge.opaqueThatIsNoObject(bridge.objectFor(an_ivar)) ? 1u : 0u);
                const uint32_t receiver = bridge.handleFor((void*)objc_getClass("NSObject"));
                num("...and -isEqual: given one answers no (0)",
                    call("_objc_msgSend",
                         {receiver, bridge.guestSelector("isEqual:"), by_name}));
                // A protocol goes out the other way and is still an object.
                num("a protocol's token is an object (1)",
                    bridge.opaqueThatIsNoObject(objc_getProtocol("NSCopying")) ? 0u : 1u);
            }
            // +[NSBundle bundleForClass:] asked about no class, or about one
            // that lives in the host's own binary. Foundation answers the
            // main bundle for both, which is the host's; the guest's main
            // bundle is its own. Last, because naming a bundle here gives the
            // bridge a different app to speak for.
            {
                typedef void* (*Msg0)(void*, SEL);
                typedef void* (*Msg1)(void*, SEL, void*);
                void* tmp = reinterpret_cast<Msg0>(objc_msgSend)(
                    reinterpret_cast<Msg0>(objc_msgSend)((void*)objc_getClass("NSFileManager"),
                                                         sel_registerName("defaultManager")),
                    sel_registerName("temporaryDirectory"));
                void* dir = reinterpret_cast<Msg0>(objc_msgSend)(tmp, sel_registerName("path"));
                const char* dir_c = reinterpret_cast<const char* (*)(void*, SEL)>(objc_msgSend)(
                    dir, sel_registerName("UTF8String"));
                bridge.setGuestBundlePath(dir_c ? dir_c : "/tmp");
                void* guest = bridge.guestBundle();
                void* bundle_class = (void*)objc_getClass("NSBundle");
                void* host_main = reinterpret_cast<Msg0>(objc_msgSend)(
                    bundle_class, sel_registerName("mainBundle"));
                auto real = [&](const char* name) {
                    return reinterpret_cast<Msg1>(objc_msgSend)(
                        bundle_class, sel_registerName("bundleForClass:"),
                        (void*)objc_getClass(name));
                };
                const uint32_t cls = bridge.handleFor(bundle_class);
                const uint32_t sel = bridge.guestSelector("bundleForClass:");
                auto asked = [&](const char* name) {
                    const uint32_t arg =
                        name ? bridge.handleFor((void*)objc_getClass(name)) : 0u;
                    return bridge.objectFor(call("_objc_msgSend", {cls, sel, arg}));
                };
                num("bundleForClass:nil is the guest's bundle (1)",
                    guest && guest != host_main && asked(nullptr) == guest ? 1u : 0u);
                num("...and so is a class of the host binary's (1)",
                    real("Ios32ProcessInfo") == host_main && asked("Ios32ProcessInfo") == guest
                        ? 1u : 0u);
                num("...and a system class's is its framework's (1)",
                    real("NSString") != host_main && asked("NSString") == real("NSString")
                        ? 1u : 0u);
            }
            return 0;
        }

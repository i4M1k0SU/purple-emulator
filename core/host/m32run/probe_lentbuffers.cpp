// Part of core/host/m32run.cpp: main's probe --lentbuffers.
        if (do_lentbuffers) {
            hdr("a buffer a framework has a guest's string or data fill");
            // A framework hands any NSString a buffer of its own, and an
            // NSUInteger to write, and a guest's subclass is asked as any
            // other: -getCharacters:range:, -getBytes:maxLength:usedLength:
            // encoding:options:range:remainingRange:, -getCString:maxLength:
            // encoding:, -getLineStart:end:contentsEnd:forRange:, and of a
            // data -getBytes:range:, -getBytes:length: and -getBytes:.
            //
            // The two classes here are made as a guest makes one at run time,
            // and their methods are a guest's own code: a string of twenty
            // letters from 'a' on, and a data of the same bytes. Each method
            // is sent from this side with a buffer in this side's memory, one
            // byte longer than it says, and Foundation is then left to ask
            // them itself. Last, what two thousand calls take of the guest's
            // memory, which is to be nothing.
            //
            // The code, as clang makes it for armv7 of:
            //
            //   u Length(id s, SEL c) { return 20; }
            //   unichar CharacterAt(id s, SEL c, u i) { return 'a' + i; }
            //   void Characters(id s, SEL c, unichar* to, range r) {
            //       for (u i = 0; i < r.length; ++i) to[i] = 'a' + r.location + i;
            //   }
            //   BOOL Bytes(id s, SEL c, char* to, u max, u* used, u encoding,
            //              u options, range r, range* left) {
            //       u n = r.length;
            //       if (to) {
            //           if (n > max) n = max;
            //           for (u i = 0; i < n; ++i) to[i] = 'a' + r.location + i;
            //       }
            //       if (used) *used = n;
            //       if (left) { left->location = r.location + n; left->length = r.length - n; }
            //       return YES;
            //   }
            //   BOOL CString(id s, SEL c, char* to, u max) {
            //       u n = max - 1 < 20 ? max - 1 : 20;
            //       for (u i = 0; i < n; ++i) to[i] = 'a' + i;
            //       to[n] = 0;
            //       return YES;
            //   }
            //   void Lines(id s, SEL c, u* start, u* end, u* contents) {
            //       if (start) *start = 3;
            //       if (end) *end = 7;
            //       if (contents) *contents = 5;
            //   }
            //   void Data(id s, SEL c, char* to, range r) {
            //       for (u i = 0; i < r.length; ++i) to[i] = 'a' + r.location + i;
            //   }
            //   void DataTo(id s, SEL c, char* to, u n) {
            //       for (u i = 0; i < n; ++i) to[i] = 'a' + i;
            //   }
            static const uint32_t kCode[] = {
                // Length
                0xe3a00014u, 0xe12fff1eu,
                // CharacterAt
                0xe2820061u, 0xe6ff0070u, 0xe12fff1eu,
                // Characters
                0xe59d0000u, 0xe3500000u, 0x012fff1eu, 0xe2831061u, 0xe0c210b2u, 0xe2811001u,
                0xe2500001u, 0x1afffffbu, 0xe12fff1eu,
                // Bytes
                0xe92d4010u, 0xe59d0018u, 0xe3520000u, 0xe59dc014u, 0xe59de008u, 0xe1a01000u,
                0x0a00000cu, 0xe1500003u, 0x31a03000u, 0xe3530000u, 0x0a000007u, 0xe28c1061u,
                0xe1a04003u, 0xe4c21001u, 0xe2811001u, 0xe2544001u, 0x1afffffbu, 0xe1a01003u,
                0xea000000u, 0xe3a01000u, 0xe59d201cu, 0xe35e0000u, 0x158e1000u, 0xe3520000u,
                0x10400001u, 0x15820004u, 0x1081000cu, 0x15820000u, 0xe3a00001u, 0xe8bd8010u,
                // CString
                0xe2431001u, 0xe3510014u, 0xe1a00001u, 0x23a00014u, 0xe3510000u, 0x0a000005u,
                0xe3a01000u, 0xe2813061u, 0xe7c23001u, 0xe2811001u, 0xe1500001u, 0x1afffffau,
                0xe3a01000u, 0xe7c21000u, 0xe3a00001u, 0xe12fff1eu,
                // Lines
                0xe3520000u, 0x13a00003u, 0x15820000u, 0xe3530000u, 0xe59d0000u, 0x13a01007u,
                0x15831000u, 0xe3500000u, 0x13a01005u, 0x15801000u, 0xe12fff1eu,
                // Data
                0xe59d0000u, 0xe3500000u, 0x012fff1eu, 0xe2831061u, 0xe4c21001u, 0xe2811001u,
                0xe2500001u, 0x1afffffbu, 0xe12fff1eu,
                // DataTo
                0xe3530000u, 0x012fff1eu, 0xe3a00000u, 0xe2801061u, 0xe7c21000u, 0xe2800001u,
                0xe1530000u, 0x1afffffau, 0xe12fff1eu,
            };
            const uint32_t scratch = 0xC0F00000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t code = scratch + 0x1000;
            memcpy(memory.host(code), kCode, sizeof kCode);
            noteCodeCopiedOutOfAnImage(code, sizeof kCode);
            Interpreter probe(img, memory, loader);
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0;
                return probe.cpu().r[0];
            };
            // Each run once where nothing of the bridge's is asked of it: code
            // written here is lowered as it is first arrived at from here.
            for (const uint32_t at : {0x0, 0x8, 0x14, 0x38, 0xb0, 0xf0, 0x11c, 0x140}) {
                for (uint32_t& r : probe.cpu().r) r = 0;
                const uint32_t sp = probe.cpu().sp() = scratch + 0x6f00;
                const uint32_t out = scratch + 0x600;
                // Two of a range from 0, wherever a method has its range, and
                // a guest address, zeroed or not, wherever it has a pointer.
                const uint32_t third = at == 0xf0 ? out + 16 : at == 0x14 || at == 0x11c ? 0 : 2;
                const uint32_t words[6] = {at == 0x38 || at == 0xf0 ? out + 32 : 2, 4, 0, 0, 2,
                                           out + 48};
                for (uint32_t i = 0; i < 6; ++i) memory.write<uint32_t>(sp + 4 * i, words[i]);
                if (probe.callPointer(code + at, {0, 0, out, third}, 1000) != StopReason::Returned) {
                    printf("  the method at 0x%x did not run\n", at);
                    return 1;
                }
            }
            auto text = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            struct Method {
                const char* selector;
                uint32_t at;
                const char* types;
            };
            auto make = [&](const char* name, const char* super,
                            const std::vector<Method>& methods) -> void* {
                const uint32_t cls =
                    call("_objc_allocateClassPair",
                         {bridge.handleFor((void*)objc_getClass(super)), text(scratch + 0x100, name), 0});
                for (const Method& m : methods)
                    call("_class_addMethod", {cls, bridge.guestSelector(m.selector), code + m.at,
                                              text(scratch + 0x180, m.types)});
                call("_objc_registerClassPair", {cls});
                const uint32_t made =
                    call("_objc_msgSend", {call("_objc_msgSend", {cls, bridge.guestSelector("alloc")}),
                                           bridge.guestSelector("init")});
                return made ? bridge.objectFor(made) : nullptr;
            };
            void* const string = make(
                "Ios32LentString", "NSString",
                {{"length", 0x0, "I8@0:4"},
                 {"characterAtIndex:", 0x8, "S12@0:4I8"},
                 {"getCharacters:range:", 0x14, "v20@0:4^S8{_NSRange=II}12"},
                 {"getBytes:maxLength:usedLength:encoding:options:range:remainingRange:", 0x38,
                  "c40@0:4^v8I12^I16I20I24{_NSRange=II}28^{_NSRange=II}36"},
                 {"getCString:maxLength:encoding:", 0xb0, "c20@0:4*8I12I16"},
                 {"getLineStart:end:contentsEnd:forRange:", 0xf0,
                  "v28@0:4^I8^I12^I16{_NSRange=II}20"}});
            void* const data = make("Ios32LentData", "NSData",
                                    {{"length", 0x0, "I8@0:4"},
                                     {"getBytes:range:", 0x11c, "v20@0:4^v8{_NSRange=II}12"},
                                     {"getBytes:length:", 0x140, "v16@0:4^v8I12"}});
            if (!string || !data) {
                printf("  the classes could not be made\n");
                return 1;
            }
            auto say = [](const char* what, const std::string& value) {
                printf("  %-34s  %s\n", what, value.c_str());
            };
            // A buffer of '.' with what was asked for written over it.
            char bytes[33];
            auto fresh = [&] {
                memset(bytes, '.', sizeof bytes - 1);
                bytes[sizeof bytes - 1] = 0;
            };
            auto first = [&](size_t n) {
                std::string got(bytes, n);
                for (char& c : got) if (!c) c = '0';
                return got;
            };
            auto sel = [](const char* name) { return sel_registerName(name); };
            {
                uint16_t wide[8];
                for (uint16_t& c : wide) c = '.';
                reinterpret_cast<void (*)(void*, SEL, uint16_t*, CFRange)>(objc_msgSend)(
                    string, sel("getCharacters:range:"), wide, CFRangeMake(2, 5));
                say("getCharacters:range:", std::string(wide, wide + 6));
            }
            using Bytes = signed char (*)(void*, SEL, void*, unsigned long, unsigned long*,
                                          unsigned long, unsigned long, CFRange, CFRange*);
            const SEL get_bytes =
                sel("getBytes:maxLength:usedLength:encoding:options:range:remainingRange:");
            {
                unsigned long used = ~0ul;
                CFRange left{-1, -1};
                fresh();
                const int yes = reinterpret_cast<Bytes>(objc_msgSend)(
                    string, get_bytes, bytes, 6, &used, 4, 0, CFRangeMake(1, 9), &left);
                say("getBytes:maxLength:...", first(7) + " " + std::to_string(yes) + ", used " +
                                                  std::to_string(used) + ", left " +
                                                  std::to_string(left.location) + "+" +
                                                  std::to_string(left.length));
                used = ~0ul;
                reinterpret_cast<Bytes>(objc_msgSend)(string, get_bytes, nullptr, 0, &used, 4, 0,
                                                      CFRangeMake(0, 20), nullptr);
                say("...asked only how long", std::to_string(used));
            }
            {
                fresh();
                reinterpret_cast<signed char (*)(void*, SEL, char*, unsigned long, unsigned long)>(
                    objc_msgSend)(string, sel("getCString:maxLength:encoding:"), bytes, 6, 4);
                say("getCString:maxLength:encoding:", first(7));
            }
            {
                unsigned long start = ~0ul, end = ~0ul;
                reinterpret_cast<void (*)(void*, SEL, unsigned long*, unsigned long*,
                                          unsigned long*, CFRange)>(objc_msgSend)(
                    string, sel("getLineStart:end:contentsEnd:forRange:"), &start, &end, nullptr,
                    CFRangeMake(4, 1));
                say("getLineStart:end:...", std::to_string(start) + " " + std::to_string(end));
            }
            {
                fresh();
                reinterpret_cast<void (*)(void*, SEL, void*, CFRange)>(objc_msgSend)(
                    data, sel("getBytes:range:"), bytes, CFRangeMake(3, 4));
                const std::string ranged = first(5);
                fresh();
                reinterpret_cast<void (*)(void*, SEL, void*, unsigned long)>(objc_msgSend)(
                    data, sel("getBytes:length:"), bytes, 5);
                say("a data's, by range and by length", ranged + " " + first(6));
            }
            // And what Foundation makes of the string by itself.
            {
                fresh();
                const Boolean ok = CFStringGetCString((CFStringRef)string, bytes, 32,
                                                      kCFStringEncodingUTF8);
                say("CFStringGetCString", ok ? bytes : "no");
                CFDataRef as_data = CFStringCreateExternalRepresentation(
                    nullptr, (CFStringRef)string, kCFStringEncodingUTF8, 0);
                say("its UTF-8 bytes",
                    as_data ? std::string((const char*)CFDataGetBytePtr(as_data),
                                          (size_t)CFDataGetLength(as_data))
                            : "none");
                if (as_data) CFRelease(as_data);
            }
            {
                auto many = [&] {
                    for (int i = 0; i < 2000; ++i) {
                        unsigned long used = 0;
                        uint16_t wide[20];
                        reinterpret_cast<Bytes>(objc_msgSend)(string, get_bytes, bytes, 20, &used,
                                                              4, 0, CFRangeMake(0, 20), nullptr);
                        reinterpret_cast<void (*)(void*, SEL, uint16_t*, CFRange)>(objc_msgSend)(
                            string, sel("getCharacters:range:"), wide, CFRangeMake(0, 20));
                    }
                };
                // What is freed is handed out again at once, not held back.
                setQuarantineBudget(0);
                many();
                const uint32_t heap = bridge.libc().heap().used(), object = bridge.allocGuest(16);
                many();
                say("two thousand more calls take",
                    std::to_string(bridge.libc().heap().used() - heap) + " of the heap, " +
                        std::to_string(bridge.allocGuest(16) - object - 16) + " of the objects'");
            }
            return 0;
        }

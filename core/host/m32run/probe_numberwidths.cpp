// Part of core/host/m32run.cpp: main's probe --numberwidths.
        if (do_numberwidths) {
            hdr("a value whose type another argument names, at the guest's width");
            // CFNumberCreate, CFNumberGetValue and the rest take a value by
            // address and its type by a code, and the type's width is the
            // guest's: a long, a CFIndex, an NSInteger and a CGFloat are four
            // bytes there and eight here. Each is called as a guest calls it,
            // through its import, with the value or the slot in the middle of
            // a fence of 0xA5 -- so a read of eight bytes where the guest put
            // four reads the fence, and a write of eight writes over it --
            // and what came back is held to what 32-bit CoreFoundation
            // answers: the type it makes a number of each type as, its byte
            // size, the bytes of every read at the width of the type read
            // and whether it said the read was exact. Then the NSNumber
            // constructors of an NSInteger and a long, -getValue: and an
            // NSValue of a long, sent as a guest sends them; a PDF object's
            // value of each kind; and a paragraph style's.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0E80000u, span = 0x10000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t stack_top = scratch + span - 256;
            const uint32_t back = scratch + 0xE000;
            uint32_t text_at = scratch + 0x400;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (idx == UINT32_MAX) return 0;
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                uint32_t at = 0;
                for (uint32_t v : regs) {
                    if (at < 4) probe.cpu().r[at] = v;
                    else memory.write<uint32_t>(stack_top + 4 * (at - 4), v);
                    ++at;
                }
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                return bridge.dispatch(probe, idx).handled && probe.cpu().pc() == back ? probe.cpu().r[0]
                                                                                        : 0xDEADu;
            };
            auto send = [&](uint32_t receiver, const char* sel, uint32_t r2, uint32_t r3) {
                return call("_objc_msgSend", {receiver, bridge.guestSelector(sel), r2, r3});
            };
            auto num = [&](const char* what, bool v) { printf("  %-62s %d\n", what, v ? 1 : 0); };
            // A slot of 16 bytes with 0xA5 all round it; the fence is the 16
            // bytes before and after.
            const uint32_t fence = scratch + 0x8000, slot = fence + 16;
            auto arm = [&] { memset(memory.host(fence), 0xA5, 48); };
            auto fenced = [&](uint32_t width) {
                const uint8_t* p = memory.host(fence);
                for (uint32_t i = 0; i < 48; ++i)
                    if ((i < 16 || i >= 16 + width) && p[i] != 0xA5) return false;
                return true;
            };
            auto hex = [&](uint32_t width) {
                std::string s;
                char b[4];
                for (uint32_t i = 0; i < width; ++i) {
                    snprintf(b, sizeof b, "%02x", memory.read<uint8_t>(slot + i));
                    s += b;
                }
                return s;
            };

            // The types, each as 32-bit CoreFoundation has it: its width to
            // the guest, whether it is a real, and the type a number made of it
            // is (__CFNumberTypeTable's canonical type of the 32-bit build).
            struct Type {
                const char* name;
                uint32_t width;
                bool real;
                uint32_t made;
            };
            static const Type types[17] = {
                {"", 0, false, 0},           {"SInt8", 1, false, 1},     {"SInt16", 2, false, 2},
                {"SInt32", 4, false, 3},     {"SInt64", 8, false, 4},    {"Float32", 4, true, 5},
                {"Float64", 8, true, 6},     {"Char", 1, false, 1},      {"Short", 2, false, 2},
                {"Int", 4, false, 3},        {"Long", 4, false, 3},      {"LongLong", 8, false, 4},
                {"Float", 4, true, 5},       {"Double", 8, true, 6},     {"CFIndex", 4, false, 3},
                {"NSInteger", 4, false, 3},  {"CGFloat", 4, true, 5},
            };
            static const char* const letters = "?csiqfd";
            // A value at a type's width, as the guest stores it.
            auto bytesOf = [&](const Type& t, double v, uint8_t* out) {
                memset(out, 0, 8);
                if (t.real && t.width == 4) {
                    const float f = static_cast<float>(v);
                    memcpy(out, &f, 4);
                } else if (t.real) {
                    memcpy(out, &v, 8);
                } else {
                    const int64_t i = static_cast<int64_t>(v);
                    memcpy(out, &i, t.width);
                }
            };

            // The rows an iPhone 5 on iOS 9 answered: each type of -7, or of
            // 1.5 for a real, and an SInt64 of 5000000000 and a double of 0.1.
            struct Row {
                uint32_t type;
                double value;
            };
            std::vector<Row> rows;
            for (uint32_t ti = 1; ti <= 16; ++ti) rows.push_back({ti, types[ti].real ? 1.5 : -7});
            rows.push_back({kCFNumberSInt64Type, 5000000000.0});
            rows.push_back({kCFNumberDoubleType, 0.1});
            // What a read says as the device says it: an integer read as a
            // narrower integer is exact where it fits; a real read as an
            // integer where it has no fraction and fits; a real read as a
            // float where the float is the same number; anything read as a
            // double or an integer read as a real, always.
            auto fits = [](double v, uint32_t width) {
                const double top = width >= 8 ? 9.2e18 : std::ldexp(1.0, 8 * static_cast<int>(width) - 1);
                return v >= -top && v < top;
            };
            auto wantExact = [&](const Type& t, const Type& r, double v) -> uint32_t {
                if (!r.real) return (!t.real || v == std::trunc(v)) && fits(std::trunc(v), r.width) ? 1 : 0;
                if (r.width == 4 && t.real) return static_cast<double>(static_cast<float>(v)) == v ? 1 : 0;
                return 1;
            };
            uint32_t made_right = 0, made_count = 0, read_right = 0, read_count = 0, fences = 0,
                     exact_right = 0;
            for (const Row& row : rows) {
                const uint32_t ti = row.type;
                const Type& t = types[ti];
                const double value = row.value;
                arm();
                uint8_t in[8];
                bytesOf(t, value, in);
                memory.writeBytes(slot, in, t.width);
                const uint32_t n = call("_CFNumberCreate", {0, ti, slot});
                ++made_count;
                CFNumberRef host = n && n != 0xDEADu ? static_cast<CFNumberRef>(bridge.objectFor(n)) : nullptr;
                const uint32_t got_type = n ? call("_CFNumberGetType", {n}) : 0;
                const uint32_t got_size = n ? call("_CFNumberGetByteSize", {n}) : 0;
                const char* letter =
                    host ? ((const char* (*)(const void*, SEL))objc_msgSend)(host, sel_registerName("objCType"))
                         : "";
                const uint32_t canonical_width = types[t.made].width;
                const bool made = host && got_type == t.made && got_size == canonical_width && letter &&
                                  letter[0] == letters[t.made] && letter[1] == 0;
                if (made) ++made_right;
                else
                    printf("  CFNumberCreate %-9s: type %u (want %u), size %u (want %u), objCType %s\n", t.name,
                           got_type, t.made, got_size, canonical_width, letter ? letter : "?");
                for (uint32_t ri = 1; ri <= 16 && host; ++ri) {
                    const Type& r = types[ri];
                    arm();
                    const uint32_t exact = call("_CFNumberGetValue", {n, ri, slot});
                    uint8_t want[8];
                    // A real read as an integer is cut toward zero.
                    bytesOf(r, r.real ? value : static_cast<double>(static_cast<int64_t>(value)), want);
                    const bool right = memcmp(memory.host(slot), want, r.width) == 0;
                    const bool whole = fenced(r.width);
                    const uint32_t want_exact = wantExact(t, r, value);
                    ++read_count;
                    if (right) ++read_right;
                    if (whole) ++fences;
                    if (exact == want_exact) ++exact_right;
                    if (!right || !whole || exact != want_exact)
                        printf("  %s %g read as %-9s: %s, exact %u (want %u)%s\n", t.name, value, r.name,
                               hex(r.width).c_str(), exact, want_exact, whole ? "" : ", the fence written");
                }
            }
            printf("  %u numbers made, %u reads\n", made_count, read_count);
            num("each type makes the 32-bit type, byte size and objCType (1)", made_right == made_count);
            num("...every read writes the value at the guest's width of its type (1)",
                read_count == 18 * 16 && read_right == read_count);
            num("...and nothing beside it (1)", fences == read_count);
            num("...and says whether it was exact as the device does (1)", exact_right == read_count);
            {
                // A type that is none of CoreFoundation's makes nothing and
                // writes nothing.
                arm();
                const uint32_t none = call("_CFNumberCreate", {0, 17, slot});
                int32_t seven = 7;
                const CFNumberRef host_seven = CFNumberCreate(nullptr, kCFNumberSInt32Type, &seven);
                const uint32_t h = bridge.handleFor((void*)host_seven);
                arm();
                const uint32_t read = call("_CFNumberGetValue", {h, 0, slot});
                num("a type that is none of CoreFoundation's makes and writes nothing (1)",
                    none == 0 && read == 0 && fenced(0));
            }
            {
                // Numbers this side made, as a framework makes them: of an
                // SInt64 an int holds -- a property list's integer -- which
                // the guest is handed as an int, as a device's are; of one an
                // int does not hold, and of a Float64, which stay as they
                // were made. A long read of the large one is its low word,
                // said not to be exact, as the device says it.
                int64_t big = 5000000000ll, seven = 7;
                const double tenth = 0.1;
                const uint32_t q = bridge.handleFor((void*)CFNumberCreate(nullptr, kCFNumberSInt64Type, &big));
                const uint32_t i = bridge.handleFor((void*)CFNumberCreate(nullptr, kCFNumberSInt64Type, &seven));
                const uint32_t d = bridge.handleFor((void*)CFNumberCreate(nullptr, kCFNumberFloat64Type, &tenth));
                arm();
                const uint32_t as_long = call("_CFNumberGetValue", {q, kCFNumberLongType, slot});
                const bool long_right = memory.read<uint32_t>(slot) == static_cast<uint32_t>(big) && fenced(4);
                arm();
                const uint32_t as_cgfloat = call("_CFNumberGetValue", {d, kCFNumberCGFloatType, slot});
                float tenth_f;
                memcpy(&tenth_f, memory.host(slot), 4);
                num("a number this side made of an SInt64 an int holds is an SInt32 of 4 (1)",
                    call("_CFNumberGetType", {i}) == 3 && call("_CFNumberGetByteSize", {i}) == 4);
                num("...of one an int does not hold stays SInt64 and 8 (1)",
                    call("_CFNumberGetType", {q}) == 4 && call("_CFNumberGetByteSize", {q}) == 8);
                num("...and of a Float64 stays Float64 and 8 (1)",
                    call("_CFNumberGetType", {d}) == 6 && call("_CFNumberGetByteSize", {d}) == 8);
                num("...and read as a long is the low word, said not to be exact (1)", long_right && as_long == 0);
                num("...and read as a CGFloat is a float, said not to be (1)",
                    tenth_f == 0.1f && fenced(4) && as_cgfloat == 0);
            }
            {
                // A formatter spells a value it is handed by type.
                const CFLocaleRef posix = CFLocaleCreate(nullptr, CFSTR("en_US_POSIX"));
                const uint32_t fmt = call("_CFNumberFormatterCreate",
                                          {0, bridge.handleFor((void*)posix), kCFNumberFormatterDecimalStyle});
                std::string said;
                for (uint32_t ti : {kCFNumberLongType, kCFNumberNSIntegerType, kCFNumberCFIndexType,
                                    kCFNumberCGFloatType, kCFNumberSInt64Type}) {
                    const Type& t = types[ti];
                    arm();
                    uint8_t in[8];
                    bytesOf(t, t.real ? 1.5 : -7, in);
                    memory.writeBytes(slot, in, t.width);
                    const uint32_t s = call("_CFNumberFormatterCreateStringWithValue", {0, fmt, ti, slot});
                    const void* str = s && s != 0xDEADu ? bridge.objectFor(s) : nullptr;
                    char buf[32] = "?";
                    if (str) CFStringGetCString(static_cast<CFStringRef>(str), buf, sizeof buf, kCFStringEncodingUTF8);
                    said += std::string(said.empty() ? "" : " ") + buf;
                }
                printf("  %-62s %s\n", "CFNumberFormatterCreateStringWithValue: long NSInteger CFIndex CGFloat SInt64",
                       said.c_str());
            }

            hdr("NSNumber's constructors and -getValue:, sent as the guest sends them");
            const uint32_t number_class = bridge.handleFor((void*)objc_getClass("NSNumber"));
            const uint32_t value_class = bridge.handleFor((void*)objc_getClass("NSValue"));
            struct Made {
                const char* label;
                const char* objc_type;
                uint32_t type;
                uint32_t size;
                std::string bytes;
                bool fence_whole;
            };
            auto describe = [&](uint32_t h) {
                Made m{};
                const void* host = h && h != 0xDEADu ? bridge.objectFor(h) : nullptr;
                if (!host) return m;
                m.objc_type =
                    ((const char* (*)(const void*, SEL))objc_msgSend)(host, sel_registerName("objCType"));
                m.type = call("_CFNumberGetType", {h});
                m.size = call("_CFNumberGetByteSize", {h});
                arm();
                send(h, "getValue:", slot, 0);
                m.bytes = hex(8);
                m.fence_whole = true;
                // What -getValue: wrote is the slot's first bytes; the rest of
                // the eight shown are the fence's if it wrote no more.
                return m;
            };
            auto show = [&](const char* label, const Made& m) {
                printf("  %-40s objCType %-2s type %u size %u getValue: %s\n", label,
                       m.objc_type ? m.objc_type : "-", m.type, m.size, m.bytes.c_str());
            };
            const uint32_t minus7 = static_cast<uint32_t>(-7);
            const Made by_integer = describe(send(number_class, "numberWithInteger:", minus7, 0));
            const Made by_long = describe(send(number_class, "numberWithLong:", minus7, 0));
            const Made init_integer =
                describe(send(send(number_class, "alloc", 0, 0), "initWithInteger:", minus7, 0));
            const Made init_long = describe(send(send(number_class, "alloc", 0, 0), "initWithLong:", minus7, 0));
            const Made by_int = describe(send(number_class, "numberWithInt:", minus7, 0));
            show("+numberWithInteger: -7", by_integer);
            show("+numberWithLong: -7", by_long);
            show("-initWithInteger: -7", init_integer);
            show("-initWithLong: -7", init_long);
            show("+numberWithInt: -7", by_int);
            auto an_int = [](const Made& m, const char* bytes) {
                return m.objc_type && !strcmp(m.objc_type, "i") && m.type == 3 && m.size == 4 && m.bytes == bytes;
            };
            const char* const minus7_int = "f9ffffffa5a5a5a5";
            const char* const seven_int = "07000000a5a5a5a5";
            num("+numberWithInteger: and +numberWithLong: make an int (1)",
                an_int(by_integer, minus7_int) && an_int(by_long, minus7_int));
            num("...and so do -initWithInteger: and -initWithLong: (1)",
                an_int(init_integer, minus7_int) && an_int(init_long, minus7_int));
            num("...as +numberWithInt: does (1)", an_int(by_int, minus7_int));
            // The unsigned ones of a value an int holds are ints on the
            // device, an unsigned char's and an unsigned long long's too.
            const char* const unsigned_selectors[] = {"numberWithUnsignedChar:", "numberWithUnsignedShort:",
                                                      "numberWithUnsignedInt:", "numberWithUnsignedInteger:",
                                                      "numberWithUnsignedLong:"};
            bool unsigned_ints = true;
            for (const char* sel : unsigned_selectors) {
                const Made m = describe(send(number_class, sel, 7, 0));
                show(sel, m);
                unsigned_ints = unsigned_ints && an_int(m, seven_int);
            }
            const Made ull = describe(send(number_class, "numberWithUnsignedLongLong:", 7, 0));
            const Made init_uchar = describe(send(send(number_class, "alloc", 0, 0), "initWithUnsignedChar:", 7, 0));
            show("+numberWithUnsignedLongLong: 7", ull);
            num("the unsigned constructors of 7 make an int (1)",
                unsigned_ints && an_int(ull, seven_int) && an_int(init_uchar, seven_int));
            // A long long is a long long, made by the guest of a value an int
            // would hold.
            // -7 as a long long: its low word in r2 and its high in r3.
            const Made ll = describe(send(number_class, "numberWithLongLong:", minus7, 0xffffffffu));
            const Made init_ll =
                describe(send(send(number_class, "alloc", 0, 0), "initWithLongLong:", minus7, 0xffffffffu));
            show("+numberWithLongLong: -7", ll);
            auto a_long_long = [](const Made& m) {
                return m.objc_type && !strcmp(m.objc_type, "q") && m.type == 4 && m.size == 8 &&
                       m.bytes == "f9ffffffffffffff";
            };
            num("+numberWithLongLong: and -initWithLongLong: of -7 make a long long (1)",
                a_long_long(ll) && a_long_long(init_ll));
            {
                // A number this side made of a long long an int holds is an
                // int to the guest, and one an int does not hold is not.
                const long long wide = -7, big = 5000000000ll;
                const Made q = describe(bridge.handleFor((void*)CFNumberCreate(nullptr, kCFNumberSInt64Type, &wide)));
                const Made b = describe(bridge.handleFor((void*)CFNumberCreate(nullptr, kCFNumberSInt64Type, &big)));
                show("a number this side made, SInt64 -7", q);
                show("a number this side made, SInt64 5000000000", b);
                num("...is an int whose -getValue: writes four bytes (1)", an_int(q, minus7_int));
                num("...and one of 5000000000 a long long of eight (1)",
                    b.objc_type && !strcmp(b.objc_type, "q") && b.type == 4 && b.bytes == "00f2052a01000000");
            }
            {
                // Key-value coding of a framework object's properties: a
                // CGFloat's number is a float to the guest, an NSInteger's an
                // int, a real double's a double. A class made here stands for
                // the framework's: -alpha answers a CGFloat, -tag an
                // NSInteger, -timeSinceLastUpdate GLKit's NSTimeInterval.
                using Imp = void (*)(void);
                Class kvc = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32ProbeKvcNumbers", 0);
                class_addMethod(kvc, sel_registerName("alpha"),
                                reinterpret_cast<IMP>(reinterpret_cast<Imp>(+[](void*, SEL) -> double { return 0.5; })),
                                "d16@0:8");
                class_addMethod(kvc, sel_registerName("tag"),
                                reinterpret_cast<IMP>(reinterpret_cast<Imp>(+[](void*, SEL) -> long { return 7; })),
                                "q16@0:8");
                class_addMethod(kvc, sel_registerName("timeSinceLastUpdate"),
                                reinterpret_cast<IMP>(reinterpret_cast<Imp>(+[](void*, SEL) -> double { return 0.25; })),
                                "d16@0:8");
                objc_registerClassPair(kvc);
                using Make = void* (*)(void*, SEL);
                void* object = reinterpret_cast<Make>(objc_msgSend)(
                    reinterpret_cast<Make>(objc_msgSend)((void*)kvc, sel_registerName("alloc")), sel_registerName("init"));
                const uint32_t h = bridge.handleFor(object);
                auto byKey = [&](const char* key) {
                    CFStringRef k = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8);
                    return describe(send(h, "valueForKey:", bridge.handleFor((void*)k), 0));
                };
                const Made alpha = byKey("alpha"), tag = byKey("tag"), interval = byKey("timeSinceLastUpdate");
                show("valueForKey: alpha (a CGFloat, 0.5)", alpha);
                show("valueForKey: tag (an NSInteger, 7)", tag);
                show("valueForKey: timeSinceLastUpdate (a double)", interval);
                num("key-value coding of a CGFloat is a float (1)",
                    alpha.objc_type && !strcmp(alpha.objc_type, "f") && alpha.type == 5 && alpha.size == 4 &&
                        alpha.bytes == "0000003fa5a5a5a5");
                num("...of an NSInteger an int, and of a real double a double (1)",
                    an_int(tag, seven_int) && interval.objc_type && !strcmp(interval.objc_type, "d") &&
                        interval.type == 6 && interval.bytes == "000000000000d03f");
            }
            {
                // An NSValue of a long: `l` is a 32-bit quantity in an
                // encoding on both sides, so the value is made of the guest's
                // four bytes -- this side's -getValue: of it writes four --
                // and the guest's -getValue: writes four.
                arm();
                memory.write<uint32_t>(slot, minus7);
                const uint32_t v = send(value_class, "valueWithBytes:objCType:", slot, text("l"));
                const void* host = v && v != 0xDEADu ? bridge.objectFor(v) : nullptr;
                uint8_t back[8];
                memset(back, 0xA5, sizeof back);
                if (host) ((void (*)(const void*, SEL, void*))objc_msgSend)(host, sel_registerName("getValue:"), back);
                static const uint8_t four[8] = {0xf9, 0xff, 0xff, 0xff, 0xa5, 0xa5, 0xa5, 0xa5};
                const bool made_of_four = host && memcmp(back, four, 8) == 0;
                arm();
                if (v && v != 0xDEADu) send(v, "getValue:", slot, 0);
                printf("  %-40s made %02x%02x%02x%02x%02x%02x%02x%02x, getValue: %s\n", "NSValue of a long -7",
                       back[0], back[1], back[2], back[3], back[4], back[5], back[6], back[7], hex(8).c_str());
                num("an NSValue of a long is made of the guest's four bytes (1)", made_of_four);
                num("...and its -getValue: writes four (1)", hex(8) == "f9ffffffa5a5a5a5");
            }

            hdr("a PDF object's value of each kind, and a paragraph style's");
            {
                // A catalog with one of each kind in it.
                std::string pdf = "%PDF-1.4\n";
                const char* const catalog_text =
                    "<< /Type /Catalog /Pages 2 0 R /DPInteger 7 /DPReal 1.5 /DPBoolean true /DPName /DevProbe "
                    "/DPString (probe) /DPArray [1 2 3] /DPDictionary << /K 1 >> >>";
                const char* objects[] = {
                    catalog_text,
                    "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"};
                std::vector<size_t> offsets;
                for (size_t i = 0; i < 3; ++i) {
                    offsets.push_back(pdf.size());
                    pdf += std::to_string(i + 1) + " 0 obj\n" + objects[i] + "\nendobj\n";
                }
                const size_t xref = pdf.size();
                pdf += "xref\n0 4\n0000000000 65535 f \n";
                for (size_t o : offsets) {
                    char line[32];
                    snprintf(line, sizeof line, "%010zu 00000 n \n", o);
                    pdf += line;
                }
                pdf += "trailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n" + std::to_string(xref) + "\n%%EOF\n";
                const CFDataRef data =
                    CFDataCreate(nullptr, reinterpret_cast<const UInt8*>(pdf.data()), static_cast<CFIndex>(pdf.size()));
                const uint32_t provider = call("_CGDataProviderCreateWithCFData", {bridge.handleFor((void*)data)});
                const uint32_t doc = call("_CGPDFDocumentCreateWithProvider", {provider});
                const uint32_t catalog = doc && doc != 0xDEADu ? call("_CGPDFDocumentGetCatalog", {doc}) : 0;
                auto value = [&](const char* key, uint32_t type) {
                    arm();
                    const uint32_t cell = scratch + 0x9000;
                    memory.write<uint32_t>(cell, 0);
                    call("_CGPDFDictionaryGetObject", {catalog, text(key), cell});
                    const uint32_t object = memory.read<uint32_t>(cell);
                    arm();
                    return object ? call("_CGPDFObjectGetValue", {object, type, slot}) : 0xDEADu;
                };
                float real = 0;
                const uint32_t integer_ok = value("DPInteger", kCGPDFObjectTypeInteger);
                const bool integer = integer_ok == 1 && hex(8) == "07000000a5a5a5a5";
                const uint32_t as_real_ok = value("DPInteger", kCGPDFObjectTypeReal);
                memcpy(&real, memory.host(slot), 4);
                const bool as_real = as_real_ok == 1 && real == 7.0f && fenced(4);
                const uint32_t real_ok = value("DPReal", kCGPDFObjectTypeReal);
                memcpy(&real, memory.host(slot), 4);
                const bool real_right = real_ok == 1 && real == 1.5f && fenced(4);
                const bool boolean = value("DPBoolean", kCGPDFObjectTypeBoolean) == 1 && hex(2) == "01a5";
                const bool name_ok = value("DPName", kCGPDFObjectTypeName) == 1 && fenced(4);
                const uint32_t name_at = memory.read<uint32_t>(slot);
                const bool name = name_ok && name_at && memory.isMapped(name_at) &&
                                  !strcmp(reinterpret_cast<const char*>(memory.host(name_at)), "DevProbe");
                const bool array_ok = value("DPArray", kCGPDFObjectTypeArray) == 1 && fenced(4);
                const uint32_t array = memory.read<uint32_t>(slot);
                const bool array_right = array_ok && call("_CGPDFArrayGetCount", {array}) == 3;
                const bool dict_ok = value("DPDictionary", kCGPDFObjectTypeDictionary) == 1 && fenced(4);
                const uint32_t dict = memory.read<uint32_t>(slot);
                const bool dict_right = dict_ok && call("_CGPDFDictionaryGetCount", {dict}) == 1;
                const bool wrong_kind = value("DPReal", kCGPDFObjectTypeInteger) == 0 && fenced(0);
                printf("  catalog %s; integer %d, as a real %d, real %d, boolean %d, name %d, array %d, "
                       "dictionary %d, a real as an integer refused %d\n",
                       catalog && catalog != 0xDEADu ? "read" : "NOT READ", integer, as_real, real_right, boolean,
                       name, array_right, dict_right, wrong_kind);
                num("CGPDFObjectGetValue writes an integer and a real in a word each (1)",
                    integer && as_real && real_right);
                num("...a boolean in a byte, and a name as a guest C string (1)", boolean && name);
                num("...an array and a dictionary as tokens (1)", array_right && dict_right);
                num("...and nothing for a kind the object is not (1)", wrong_kind);
            }
            {
                // A style made here; each value asked with the guest's size.
                const CGFloat head = 12.5, multiple = 1.25;
                const uint8_t alignment = kCTTextAlignmentCenter;
                const CTLineBoundsOptions bounds = kCTLineBoundsUseOpticalBounds;
                CTTextTabRef tab = CTTextTabCreate(kCTTextAlignmentLeft, 40, nullptr);
                const CFArrayRef tabs = CFArrayCreate(nullptr, (const void**)&tab, 1, &kCFTypeArrayCallBacks);
                const CTParagraphStyleSetting settings[] = {
                    {kCTParagraphStyleSpecifierHeadIndent, sizeof head, &head},
                    {kCTParagraphStyleSpecifierLineHeightMultiple, sizeof multiple, &multiple},
                    {kCTParagraphStyleSpecifierAlignment, sizeof alignment, &alignment},
                    {kCTParagraphStyleSpecifierLineBoundsOptions, sizeof bounds, &bounds},
                    {kCTParagraphStyleSpecifierTabStops, sizeof tabs, &tabs},
                };
                const uint32_t style = bridge.handleFor((void*)CTParagraphStyleCreate(settings, 5));
                auto ask = [&](uint32_t spec, uint32_t size) {
                    arm();
                    return call("_CTParagraphStyleGetValueForSpecifier", {style, spec, size, slot});
                };
                float f = 0;
                const bool indent = ask(kCTParagraphStyleSpecifierHeadIndent, 4) == 1 && fenced(4) &&
                                    (memcpy(&f, memory.host(slot), 4), f == 12.5f);
                const bool multiple_right = ask(kCTParagraphStyleSpecifierLineHeightMultiple, 4) == 1 &&
                                            fenced(4) && (memcpy(&f, memory.host(slot), 4), f == 1.25f);
                const bool too_small = ask(kCTParagraphStyleSpecifierHeadIndent, 2) == 0 && fenced(0);
                const bool align = ask(kCTParagraphStyleSpecifierAlignment, 1) == 1 && fenced(1) &&
                                   memory.read<uint8_t>(slot) == kCTTextAlignmentCenter;
                const bool options = ask(kCTParagraphStyleSpecifierLineBoundsOptions, 4) == 1 && fenced(4) &&
                                     memory.read<uint32_t>(slot) == kCTLineBoundsUseOpticalBounds;
                const bool tabs_ok = ask(kCTParagraphStyleSpecifierTabStops, 4) == 1 && fenced(4);
                const void* tabs_back = tabs_ok ? bridge.objectFor(memory.read<uint32_t>(slot)) : nullptr;
                const bool unknown = ask(99, 4) == 0 && fenced(0);
                printf("  head indent %d, line height multiple %d, too small refused %d, alignment %d, "
                       "line bounds options %d, tab stops %d, specifier 99 refused %d\n",
                       indent, multiple_right, too_small, align, options, tabs_back == tabs, unknown);
                num("CTParagraphStyleGetValueForSpecifier writes a CGFloat in a word (1)",
                    indent && multiple_right && too_small);
                num("...an alignment in a byte and the options in a word (1)", align && options);
                num("...the tab stops as a token, and nothing for no specifier (1)", tabs_back == tabs && unknown);
            }
            {
                // A style the guest makes, of every specifier: an array of
                // CTParagraphStyleSettings as the guest lays one out --
                // {specifier, size, value*}, twelve bytes -- each value at
                // the guest's width in a cell of its own. What this side's
                // style holds is asked of it here, and each value is asked
                // back through the guest's import, into a fence.
                struct Spec {
                    uint32_t spec;
                    char kind;
                    double value;
                };
                const Spec specs[] = {
                    {kCTParagraphStyleSpecifierAlignment, 'b', 2},
                    {kCTParagraphStyleSpecifierFirstLineHeadIndent, 'f', 1.5},
                    {kCTParagraphStyleSpecifierHeadIndent, 'f', 12.5},
                    {kCTParagraphStyleSpecifierTailIndent, 'f', -3},
                    {kCTParagraphStyleSpecifierTabStops, 'h', 0},
                    {kCTParagraphStyleSpecifierDefaultTabInterval, 'f', 36},
                    {kCTParagraphStyleSpecifierLineBreakMode, 'b', 4},
                    {kCTParagraphStyleSpecifierLineHeightMultiple, 'f', 1.25},
                    {kCTParagraphStyleSpecifierMaximumLineHeight, 'f', 40},
                    {kCTParagraphStyleSpecifierMinimumLineHeight, 'f', 10},
                    {kCTParagraphStyleSpecifierParagraphSpacing, 'f', 3},
                    {kCTParagraphStyleSpecifierParagraphSpacingBefore, 'f', 4},
                    {kCTParagraphStyleSpecifierBaseWritingDirection, 'b', 1},
                    {kCTParagraphStyleSpecifierMaximumLineSpacing, 'f', 5},
                    {kCTParagraphStyleSpecifierMinimumLineSpacing, 'f', 1},
                    {kCTParagraphStyleSpecifierLineSpacingAdjustment, 'f', 0.5},
                    {kCTParagraphStyleSpecifierLineBoundsOptions, 'l', kCTLineBoundsUseOpticalBounds},
                };
                const uint32_t n = sizeof specs / sizeof specs[0];
                CTTextTabRef tab = CTTextTabCreate(kCTTextAlignmentRight, 72, nullptr);
                const CFArrayRef tabs = CFArrayCreate(nullptr, (const void**)&tab, 1, &kCFTypeArrayCallBacks);
                const uint32_t records = scratch + 0xA000, cells = scratch + 0xA400;
                for (uint32_t k = 0; k < n; ++k) {
                    const uint32_t cell = cells + 4 * k;
                    const Spec& sp = specs[k];
                    uint32_t size = 4;
                    if (sp.kind == 'b') {
                        memory.write<uint8_t>(cell, static_cast<uint8_t>(sp.value));
                        size = 1;
                    } else if (sp.kind == 'f') {
                        const float f = static_cast<float>(sp.value);
                        memcpy(memory.host(cell), &f, 4);
                    } else if (sp.kind == 'l') {
                        memory.write<uint32_t>(cell, static_cast<uint32_t>(sp.value));
                    } else {
                        memory.write<uint32_t>(cell, bridge.handleFor((void*)tabs));
                    }
                    memory.write<uint32_t>(records + 12 * k, sp.spec);
                    memory.write<uint32_t>(records + 12 * k + 4, size);
                    memory.write<uint32_t>(records + 12 * k + 8, cell);
                }
                const uint32_t made = call("_CTParagraphStyleCreate", {records, n});
                const void* host = made && made != 0xDEADu ? bridge.objectFor(made) : nullptr;
                uint32_t held = 0, answered = 0;
                for (uint32_t k = 0; k < n && host; ++k) {
                    const Spec& sp = specs[k];
                    // What this side's style holds, at this side's width.
                    uint8_t native[8] = {};
                    const size_t native_size = sp.kind == 'b' ? 1 : 8;
                    bool holds = CTParagraphStyleGetValueForSpecifier(
                        static_cast<CTParagraphStyleRef>(host), static_cast<CTParagraphStyleSpecifier>(sp.spec),
                        native_size, native);
                    if (sp.kind == 'b') holds = holds && native[0] == static_cast<uint8_t>(sp.value);
                    if (sp.kind == 'f') {
                        CGFloat v;
                        memcpy(&v, native, 8);
                        holds = holds && v == sp.value;
                    }
                    if (sp.kind == 'l') {
                        CTLineBoundsOptions v;
                        memcpy(&v, native, 8);
                        holds = holds && v == static_cast<CTLineBoundsOptions>(sp.value);
                    }
                    if (sp.kind == 'h') {
                        CFArrayRef v;
                        memcpy(&v, native, 8);
                        holds = holds && v && CFArrayGetCount(v) == 1 &&
                                CTTextTabGetLocation((CTTextTabRef)CFArrayGetValueAtIndex(v, 0)) == 72;
                    }
                    if (holds) ++held;
                    // And the guest's answer, at the guest's width.
                    arm();
                    const uint32_t width = sp.kind == 'b' ? 1 : 4;
                    const bool ok = call("_CTParagraphStyleGetValueForSpecifier", {made, sp.spec, width, slot}) == 1 &&
                                    fenced(width);
                    bool right = ok;
                    if (sp.kind == 'b') right = right && memory.read<uint8_t>(slot) == static_cast<uint8_t>(sp.value);
                    if (sp.kind == 'f') {
                        float f;
                        memcpy(&f, memory.host(slot), 4);
                        right = right && f == static_cast<float>(sp.value);
                    }
                    if (sp.kind == 'l') right = right && memory.read<uint32_t>(slot) == static_cast<uint32_t>(sp.value);
                    if (sp.kind == 'h') {
                        const void* back = bridge.objectFor(memory.read<uint32_t>(slot));
                        right = right && back && CFGetTypeID(back) == CFArrayGetTypeID() &&
                                CFArrayGetCount(static_cast<CFArrayRef>(back)) == 1;
                    }
                    if (right) ++answered;
                    if (!holds || !right)
                        printf("  specifier %u (%c): this side's style %s it, the guest is answered %s\n", sp.spec,
                               sp.kind, holds ? "holds" : "does NOT hold", right ? "rightly" : "WRONGLY");
                }
                printf("  a style the guest made of %u specifiers: %u held, %u answered\n", n, held, answered);
                num("CTParagraphStyleCreate takes every specifier's value at the guest's width (1)", held == n);
                num("...and each is answered back at the guest's width (1)", answered == n);
            }

            hdr("an audio file's properties laid out at the guest's widths");
            {
                // The rule a file's and a file stream's properties are asked
                // by (the bridges themselves are the device's half): which
                // properties are items laid out otherwise, and the copy of
                // them from one width to the other.
                uint32_t gw = 0, hw = 0;
                const bool frame = ios32::audioPropertyItemWidths(kAudioFilePropertyPacketToFrame, &gw, &hw) &&
                                   gw == 20 && hw == 24 &&
                                   ios32::audioPropertyItemWidths(kAudioFilePropertyFrameToPacket, &gw, &hw) &&
                                   gw == 20 && hw == 24;
                const bool list = ios32::audioPropertyItemWidths(kAudioFilePropertyFormatList, &gw, &hw) && gw == 44 &&
                                  hw == 48;
                const bool alike = !ios32::audioPropertyItemWidths(kAudioFilePropertyByteToPacket, &gw, &hw) &&
                                   !ios32::audioPropertyItemWidths(kAudioFilePropertyPacketToByte, &gw, &hw) &&
                                   !ios32::audioPropertyItemWidths(kAudioFilePropertyDataFormat, &gw, &hw);
                // Two items of this side's into the guest's forty-four bytes
                // each, and back: every member where it was, the guest's
                // second item four bytes nearer than this side's.
                AudioFormatListItem items[2] = {};
                items[0].mASBD.mSampleRate = 44100;
                items[0].mASBD.mFormatID = kAudioFormatMPEG4AAC;
                items[0].mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
                items[1].mASBD.mSampleRate = 22050;
                items[1].mASBD.mFormatID = kAudioFormatMPEG4AAC_HE;
                items[1].mChannelLayoutTag = kAudioChannelLayoutTag_Mono;
                uint8_t narrow[100];
                memset(narrow, 0xA5, sizeof narrow);
                const uint32_t out = ios32::audioPropertyItemsCopy(reinterpret_cast<const uint8_t*>(items),
                                                                   sizeof items, 48, narrow, 88, 44);
                double rate1 = 0;
                uint32_t tag1 = 0;
                memcpy(&rate1, narrow + 44, 8);
                memcpy(&tag1, narrow + 44 + 40, 4);
                AudioFormatListItem back[2] = {};
                const uint32_t in = ios32::audioPropertyItemsCopy(narrow, 88, 44, reinterpret_cast<uint8_t*>(back),
                                                                  sizeof back, 48);
                const bool round_trip = out == 2 && in == 2 && rate1 == 22050 &&
                                        tag1 == kAudioChannelLayoutTag_Mono && narrow[88] == 0xA5 &&
                                        back[1].mASBD.mFormatID == kAudioFormatMPEG4AAC_HE &&
                                        back[1].mChannelLayoutTag == kAudioChannelLayoutTag_Mono &&
                                        back[0].mASBD.mSampleRate == 44100;
                // As many whole items as the smaller room holds: a guest's
                // forty-four bytes are one item, not one and a bit.
                const uint32_t one = ios32::audioPropertyItemsCopy(reinterpret_cast<const uint8_t*>(items),
                                                                   sizeof items, 48, narrow, 50, 44);
                printf("  translations 20/24 %d, format list 44/48 %d, the rest alike %d, two items there "
                       "and back %d, one item in fifty bytes %d\n",
                       frame, list, alike, round_trip, one == 1);
                num("a frame's translation is twenty bytes and an item of a format list forty-four (1)",
                    frame && list && alike);
                num("...and items are copied member for member, as many as both hold (1)", round_trip && one == 1);
            }
            return 0;
        }

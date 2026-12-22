// Part of core/host/m32run.cpp: main's probe --libcformat.
        if (do_libcformat) {
            // printf, scanf, strtod, strtol and the locale, called through the
            // bridge as a guest calls them, with what tools/devprobe's
            // cases/libc_format.m, libc_numbers.m and libc_locale.m asked of
            // an iPhone 5 on iOS 9.0.2. Each line is a case by the name the
            // device's line has, a tab, and what the bridge answered; the
            // check holds it to what the device answered.
            hdr("libc's formats, numbers and locale, as iOS 9 answered them");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0100000u, span = 0x10000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t stack_top = scratch + span - 0x400;
            // Every thread of an armv7 iPhone starts with FPSCR 0x03000000:
            // flush to zero and the default NaN. "launch" is that, "FZ0DN0"
            // neither, as the device's cases name them.
            constexpr uint32_t kLaunch = 0x03000000u, kPlain = 0;
            probe.cpu().fpscr = kLaunch;
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = stack_top;
                uint32_t i = 0;
                for (uint32_t v : regs) {
                    if (i < 4) probe.cpu().r[i] = v;
                    else memory.write<uint32_t>(stack_top + (i - 4) * 4, v);
                    ++i;
                }
                probe.cpu().lr() = 0;
                std::string serr;
                if (!bridge.libc().call(sym, probe, bridge, &serr)) {
                    printf("  %s declined: %s\n", sym, serr.c_str());
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            // Strings and fences, from the bottom of the region up; set back
            // to the start before each group.
            const uint32_t heap_from = scratch + 0x100;
            uint32_t heap_at = heap_from;
            auto text = [&](const char* s, size_t n) {
                const uint32_t at = heap_at;
                memcpy(memory.host(at), s, n);
                memory.write<uint8_t>(at + static_cast<uint32_t>(n), 0);
                heap_at = (at + static_cast<uint32_t>(n) + 1 + 15) & ~15u;
                return at;
            };
            auto str = [&](const char* s) { return text(s, strlen(s)); };
            auto wide = [&](std::initializer_list<uint32_t> points) {
                const uint32_t at = heap_at;
                uint32_t k = 0;
                for (uint32_t p : points) memory.write<uint32_t>(at + 4 * k++, p);
                memory.write<uint32_t>(at + 4 * k, 0);
                heap_at = (at + 4 * k + 4 + 15) & ~15u;
                return at;
            };
            auto block = [&](uint32_t n) {
                const uint32_t at = heap_at;
                memset(memory.host(at), 0xA5, n);
                heap_at = (at + n + 15) & ~15u;
                return at;
            };
            // As the device's lines write bytes: printable ASCII as itself,
            // every other byte as \u00NN.
            auto quoted = [&](uint32_t at, size_t n) {
                std::string s = "\"";
                for (size_t k = 0; k < n; ++k) {
                    const unsigned char ch = memory.read<uint8_t>(at + static_cast<uint32_t>(k));
                    char b[8];
                    if (ch == '"' || ch == '\\') snprintf(b, sizeof b, "\\%c", ch);
                    else if (ch >= 0x20 && ch < 0x7F) snprintf(b, sizeof b, "%c", ch);
                    else snprintf(b, sizeof b, "\\u%04x", ch);
                    s += b;
                }
                return s + "\"";
            };
            auto hex = [&](uint32_t at, size_t n) {
                std::string s;
                for (size_t k = 0; k < n; ++k) {
                    char b[4];
                    snprintf(b, sizeof b, "%02x", memory.read<uint8_t>(at + static_cast<uint32_t>(k)));
                    s += b;
                }
                return s;
            };
            // An input as the device's case names write one: a byte past
            // printable ASCII as \xNN.
            auto named = [](const char* in) {
                std::string s;
                for (const unsigned char* b = reinterpret_cast<const unsigned char*>(in); *b; ++b) {
                    char x[8];
                    if (*b >= 0x20 && *b < 0x7F) snprintf(x, sizeof x, "%c", *b);
                    else snprintf(x, sizeof x, "\\x%02x", *b);
                    s += x;
                }
                return s;
            };
            auto line = [&](const std::string& name, const std::string& value) {
                printf("  %s\t%s\n", name.c_str(), value.c_str());
            };
            const uint32_t errno_at = call("___error", {});
            auto clearErrno = [&] { memory.write<int32_t>(errno_at, 0); };
            auto errnoNow = [&] { return memory.read<int32_t>(errno_at); };
            auto lo = [](uint64_t bits) { return static_cast<uint32_t>(bits); };
            auto hi = [](uint64_t bits) { return static_cast<uint32_t>(bits >> 32); };

            // ---- printf: snprintf into 128 bytes of 0xA5. What it
            // returned, what it wrote up to that, and whether a terminator
            // follows: the device's {"returned", "out", "terminated"}.
            // Not set back between cases: a string among the words is made
            // before the case is called.
            auto printfCase = [&](const std::string& name, const char* format,
                                  std::vector<uint32_t> words) {
                const uint32_t buf = block(128);
                std::vector<uint32_t> regs = {buf, 128, str(format)};
                regs.insert(regs.end(), words.begin(), words.end());
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = stack_top;
                for (size_t k = 0; k < regs.size(); ++k) {
                    if (k < 4) probe.cpu().r[k] = regs[k];
                    else memory.write<uint32_t>(stack_top + static_cast<uint32_t>(k - 4) * 4, regs[k]);
                }
                std::string serr;
                if (!bridge.libc().call("_snprintf", probe, bridge, &serr)) {
                    line("printf:" + name, "declined");
                    return;
                }
                const int32_t r = static_cast<int32_t>(probe.cpu().r[0]);
                const size_t shown = r < 0 ? 0 : std::min<size_t>(static_cast<size_t>(r), 127);
                line("printf:" + name, std::to_string(r) + " " + quoted(buf, shown) + " " +
                                           (memory.read<uint8_t>(buf + static_cast<uint32_t>(shown)) == 0
                                                ? "terminated"
                                                : "open"));
            };
            const uint32_t m1 = 0xFFFFFFFFu;
            heap_at = heap_from;
            printfCase("%hhd|300", "%hhd", {300});
            printfCase("%hhd|-1", "%hhd", {m1});
            printfCase("%hhd|128", "%hhd", {128});
            printfCase("%hhu|300", "%hhu", {300});
            printfCase("%hhu|-1", "%hhu", {m1});
            printfCase("%hhx|0x1ff", "%hhx", {0x1ff});
            printfCase("%hd|70000", "%hd", {70000});
            printfCase("%hd|32768", "%hd", {32768});
            printfCase("%hu|-1", "%hu", {m1});
            printfCase("%hx|0x12345", "%hx", {0x12345});
            printfCase("%d %lld %d|1, 0x200000003LL, 4", "%d %lld %d", {1, 3, 2, 4});
            printfCase("[%*d]|-6, 42", "[%*d]", {static_cast<uint32_t>(-6), 42});
            printfCase("[%.*d]|-4, 42", "[%.*d]", {static_cast<uint32_t>(-4), 42});
            printfCase("[%5%]|0", "[%5%]", {0});
            printfCase("[%%]|0", "[%%]", {0});
            printfCase("[%p]|(void *)0", "[%p]", {0});
            printfCase("[%20p]|(void *)0x1234", "[%20p]", {0x1234});
            printfCase("[%y]|1", "[%y]", {1});
            printfCase("[%k]|1", "[%k]", {1});
            printfCase("[%|1", "[%", {1});
            printfCase("[%hhs]|\"ab\"", "[%hhs]", {str("ab")});
            printfCase("[%c]|0", "[%c]", {0});
            printfCase("%2$s %1$d|42, \"x\"", "%2$s %1$d", {42, str("x")});
            printfCase("%1$d %1$d %2$d|7, 8", "%1$d %1$d %2$d", {7, 8});
            printfCase("%3$d %1$d %2$d|1, 2, 3", "%3$d %1$d %2$d", {1, 2, 3});
            printfCase("%2$*1$d||6, 42", "%2$*1$d|", {6, 42});
            printfCase("%1$.*2$f||bitsDouble(0x3ff8000000000000ULL), 3", "%1$.*2$f|",
                       {lo(0x3ff8000000000000ull), hi(0x3ff8000000000000ull), 3});
            printfCase("%2$lld %1$d|1, 0x200000003LL", "%2$lld %1$d", {1, 3, 2});
            printfCase("%2$f %1$d|1, bitsDouble(0x3ff8000000000000ULL)", "%2$f %1$d",
                       {1, lo(0x3ff8000000000000ull), hi(0x3ff8000000000000ull)});
            printfCase("[%s]|(char *)NULL", "[%s]", {0});
            printfCase("[%.3s]|(char *)NULL", "[%.3s]", {0});
            printfCase("[%ls]|(wchar_t *)NULL", "[%ls]", {0});
            // The wide conversions, in the C locale: each character its byte,
            // and one with no byte fails the call.
            for (const char* f : {"[%ls]", "[%S]", "[%.2ls]"}) {
                printfCase(std::string(f) + "|{0xe9,0x65e5,0x1f600};LC_CTYPE=C", f,
                           {wide({0xe9, 0x65e5, 0x1f600})});
            }
            printfCase("[%ls]|L\"abc\";LC_CTYPE=C", "[%ls]", {wide({'a', 'b', 'c'})});
            printfCase("[%5ls]|L\"abc\";LC_CTYPE=C", "[%5ls]", {wide({'a', 'b', 'c'})});
            printfCase("[%lc]|'x';LC_CTYPE=C", "[%lc]", {'x'});
            printfCase("[%lc]|0xe9;LC_CTYPE=C", "[%lc]", {0xe9});
            printfCase("[%C]|0x65e5;LC_CTYPE=C", "[%C]", {0x65e5});
            printfCase("[%lc]|0;LC_CTYPE=C", "[%lc]", {0});
            // A double under each FPSCR: a subnormal is a zero under FZ.
            struct Float {
                const char* what;
                uint64_t bits;
            };
            for (const Float& v : {Float{"denormMax", 0x000fffffffffffffull}, Float{"denormMin", 1},
                                   Float{"DBL_MIN", 0x0010000000000000ull}}) {
                for (const uint32_t fpscr : {kLaunch, kPlain}) {
                    probe.cpu().fpscr = fpscr;
                    for (const char* f : {"%e", "%g", "%a", "%.3a", "%#g", "%.17g", "%-+12.4g|"}) {
                        printfCase(std::string("double:") + v.what + "." + f + (fpscr ? ".launch" : ".FZ0DN0"),
                                   f, {lo(v.bits), hi(v.bits)});
                    }
                }
            }
            probe.cpu().fpscr = kLaunch;

            // %n: the count through the pointer, at its length's width, in a
            // fence of 0xA5; the four bytes either side shown with it.
            for (const auto& [format, width] : std::initializer_list<std::pair<const char*, uint32_t>>{
                     {"abc%hhn", 1}, {"abc%hn", 2}, {"abc%n", 4}, {"abc%ln", 4}, {"abc%lln", 8},
                     {"abc%jn", 8}, {"abc%zn", 4}, {"abc%qn", 8}}) {
                heap_at = heap_from;
                const uint32_t fence = block(32);
                const uint32_t buf = block(32);
                const uint32_t r = call("_snprintf", {buf, 32, str(format), fence + 4});
                line(std::string("printf:") + format + "|&fence",
                     std::to_string(static_cast<int32_t>(r)) + " " + hex(fence, 4) + " " +
                         hex(fence + 4, width) + " " + hex(fence + 4 + width, 4));
            }
            // A failed call leaves the buffer its terminator, and asprintf
            // no string.
            {
                heap_at = heap_from;
                const uint32_t out = block(8);
                const uint32_t r = call("_asprintf", {out, str("[%C]"), 0x65e5});
                line("printf.asprintf:[%C]|0x65e5", std::to_string(static_cast<int32_t>(r)) + " " +
                                                        std::to_string(memory.read<uint32_t>(out)));
            }

            // ---- scanf: one value into a fence, then %n into a slot of its
            // own: returned, consumed, and the fence.
            auto scanCase = [&](const char* format, const char* input, uint32_t width,
                                const char* also = "") {
                heap_at = heap_from;
                const uint32_t fence = block(32);
                const uint32_t consumed = block(4);
                memory.write<uint32_t>(consumed, m1);
                const std::string with_count = std::string(format) + "%n";
                const uint32_t r = call("_sscanf", {str(input), str(with_count.c_str()), fence + 4, consumed});
                line(std::string("scanf:") + format + "|" + input + also,
                     std::to_string(static_cast<int32_t>(r)) + " " +
                         std::to_string(static_cast<int32_t>(memory.read<uint32_t>(consumed))) + " " +
                         hex(fence, 4) + " " + hex(fence + 4, width) + " " + hex(fence + 4 + width, 4));
            };
            scanCase("%f", "1.00000005960464478", 4);
            scanCase("%f", "1e-40", 4);
            scanCase("%f", "0.1", 4);
            scanCase("%lf", "0.1", 8);
            scanCase("%lf", "1e-310", 8);
            probe.cpu().fpscr = kPlain;
            scanCase("%lf", "1e-310", 8, ".FZ0DN0");
            probe.cpu().fpscr = kLaunch;
            scanCase("%ls", "abc", 16);
            scanCase("%lc", "x", 4);
            scanCase("%hhd", "300", 1);
            {
                heap_at = heap_from;
                const uint32_t fence = block(32);
                const uint32_t a = block(4), b = block(4);
                const uint32_t r = call("_sscanf", {str("12 34 tail"), str("%d %d%hhn"), a, b, fence + 4});
                line("scanf:%d %d%hhn|12 34 tail", std::to_string(static_cast<int32_t>(r)) + " " +
                                                       hex(fence, 4) + " " + hex(fence + 4, 1) + " " +
                                                       hex(fence + 5, 4));
                const uint32_t fence8 = block(32);
                const uint32_t r8 = call("_sscanf", {str("12 34"), str("%d %*d%lln"), a, fence8 + 4});
                line("scanf:%d %*d%lln|12 34", std::to_string(static_cast<int32_t>(r8)) + " " +
                                                   hex(fence8, 4) + " " + hex(fence8 + 4, 8) + " " +
                                                   hex(fence8 + 12, 4));
            }

            // ---- strtod and strtof: [bits, end, errno] under each FPSCR,
            // errno cleared before the call.
            auto strtodCase = [&](const char* sym, const char* input, bool single) {
                std::string both;
                for (const uint32_t fpscr : {kLaunch, kPlain}) {
                    heap_at = heap_from;
                    probe.cpu().fpscr = fpscr;
                    const uint32_t s = str(input), end = block(4);
                    clearErrno();
                    const uint32_t r0 = call(sym, {s, end});
                    char b[64];
                    if (single) snprintf(b, sizeof b, "0x%08x", r0);
                    else snprintf(b, sizeof b, "0x%08x%08x", probe.cpu().r[1], r0);
                    both += std::string(fpscr ? "launch " : " FZ0DN0 ") + b + " " +
                            std::to_string(static_cast<int32_t>(memory.read<uint32_t>(end) - s)) + " " +
                            std::to_string(errnoNow());
                }
                probe.cpu().fpscr = kLaunch;
                line(std::string(sym + 1) + ":" + named(input), both);
            };
            for (const char* in : {"1e-310", "4.9e-324", "2.4703282292062327e-324", "2.4703282292062328e-324",
                                   "1e-400", "1e309", "1.7976931348623159e308", "2.2250738585072011e-308",
                                   "2.2250738585072014e-308", "0x1p-1074", "0x1p-1075", "0.1", "nan(0x7)",
                                   "-0", "1,5", ""}) {
                strtodCase("_strtod", in, false);
            }
            for (const char* in : {"1e-40", "1.4e-45", "1e-46", "7e-46", "7.1e-46", "1e39", "3.4028236e38",
                                   "1.00000005960464478", "1.1754942e-38", "0x1.ffffffp127", "0x1p-150",
                                   "nan(0x7)", "0.1"}) {
                strtodCase("_strtof", in, true);
            }
            for (const char* in : {"0.1", "1e-310", "1e309", "nan(0x7)", "  12abc"}) {
                strtodCase("_strtold", in, false);
            }
            for (const char* in : {"0.1", "1e-310", "1e309", "nan(0x7)", "  12abc"}) {
                heap_at = heap_from;
                clearErrno();
                const uint32_t r0 = call("_atof", {str(in)});
                char b[64];
                snprintf(b, sizeof b, "0x%08x%08x", probe.cpu().r[1], r0);
                line(std::string("atof:") + in, std::string(b) + " " + std::to_string(errnoNow()));
            }

            // ---- strtol and its kin: [value, end, errno], at the guest's
            // width -- a long is four bytes there.
            auto strtolCase = [&](const char* input, uint32_t base) {
                std::string all;
                for (const char* sym : {"_strtol", "_strtoul", "_strtoll", "_strtoull"}) {
                    heap_at = heap_from;
                    const uint32_t s = str(input), end = block(4);
                    clearErrno();
                    const uint32_t r0 = call(sym, {s, end, base});
                    const uint64_t v64 = (static_cast<uint64_t>(probe.cpu().r[1]) << 32) | r0;
                    std::string v;
                    if (!strcmp(sym, "_strtol")) v = std::to_string(static_cast<int32_t>(r0));
                    else if (!strcmp(sym, "_strtoul")) v = std::to_string(r0);
                    else if (!strcmp(sym, "_strtoll")) v = std::to_string(static_cast<int64_t>(v64));
                    else v = std::to_string(v64);
                    all += std::string(all.empty() ? "" : " ") + (sym + 1) + " " + v + " " +
                           std::to_string(static_cast<int32_t>(memory.read<uint32_t>(end) - s)) + " " +
                           std::to_string(errnoNow());
                }
                line(std::string("strtol:") + named(input) + "," + std::to_string(base), all);
            };
            for (const char* in : {"2147483647", "2147483648", "-2147483648", "-2147483649", "4294967295",
                                   "4294967296", "-4294967296", "9223372036854775807", "9223372036854775808",
                                   "-9223372036854775809", "18446744073709551615", "18446744073709551616",
                                   "9999999999999999999999", "", "  +", "\xef\xbc\x91", "-1", "1_000"}) {
                strtolCase(in, 10);
            }
            strtolCase("12", 1);
            strtolCase("12", 37);
            strtolCase("  -0x1f", 16);
            strtolCase("0x10", 0);
            strtolCase("08", 0);
            for (const char* in : {"2147483648", "-2147483649", "99999999999", " 12abc", "-", "0x10", "+-1"}) {
                heap_at = heap_from;
                const uint32_t s = str(in);
                const int32_t i = static_cast<int32_t>(call("_atoi", {s}));
                const int32_t l = static_cast<int32_t>(call("_atol", {s}));
                line(std::string("atoi:") + in, "atoi " + std::to_string(i) + " atol " + std::to_string(l));
            }

            // ---- NSString's -integerValue and NSScanner's -scanInteger:,
            // sent as a guest sends them: NSInteger is an int there. The
            // scanner's slot has a fence of 0xA5 either side.
            {
                const uint32_t trap = loader.trapForSymbol("_objc_msgSend");
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                const uint32_t back = scratch + 0x40;
                auto send = [&](uint32_t receiver, const char* sel, uint32_t r2) -> uint32_t {
                    if (idx == UINT32_MAX) return 0xDEADu;
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().sp() = stack_top;
                    probe.cpu().r[0] = receiver;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = r2;
                    probe.cpu().lr() = back;
                    probe.cpu().pc() = 0;
                    return bridge.dispatch(probe, idx).handled && probe.cpu().pc() == back ? probe.cpu().r[0]
                                                                                            : 0xDEADu;
                };
                const uint32_t scanner_class = bridge.handleFor((void*)objc_getClass("NSScanner"));
                for (const char* in : {"2147483648", "-2147483649", "9223372036854775808", " 12abc"}) {
                    CFStringRef text = CFStringCreateWithCString(nullptr, in, kCFStringEncodingUTF8);
                    const uint32_t h = bridge.handleFor((void*)text);
                    const int32_t integer = static_cast<int32_t>(send(h, "integerValue", 0));
                    const uint32_t low = send(h, "longLongValue", 0);
                    const int64_t wide = static_cast<int64_t>((static_cast<uint64_t>(probe.cpu().r[1]) << 32) | low);
                    const uint32_t scanner = send(scanner_class, "scannerWithString:", h);
                    heap_at = heap_from;
                    const uint32_t fence = block(16);
                    const uint32_t ok = send(scanner, "scanInteger:", fence + 4) & 0xFF;
                    const uint32_t at = send(scanner, "scanLocation", 0);
                    line(std::string("numbers:") + in,
                         "integerValue " + std::to_string(integer) + " longLongValue " + std::to_string(wide) +
                             " scanInteger " + std::to_string(ok) + " " +
                             std::to_string(memory.read<int32_t>(fence + 4)) + " " + std::to_string(at) + " " +
                             hex(fence, 4) + " " + hex(fence + 8, 4));
                    CFRelease(text);
                }
            }

            // ---- setlocale and nl_langinfo
            auto said = [&](uint32_t at) {
                return at ? "\"" + std::string(reinterpret_cast<const char*>(memory.host(at))) + "\""
                          : std::string("null");
            };
            enum { kAll = 0, kNumeric = 4 };
            heap_at = heap_from;
            line("locale.setlocale:LC_ALL,NULL", said(call("_setlocale", {kAll, 0})));
            line("locale.setlocale:LC_ALL,\"\"", said(call("_setlocale", {kAll, str("")})));
            const uint32_t c_name = str("C");
            call("_setlocale", {kAll, c_name});
            for (const char* name : {"C", "POSIX", "en_US.UTF-8", "ja_JP.UTF-8", "ja_JP.SJIS", "ja_JP.eucJP",
                                     "fr_FR", "fr_FR.UTF-8", "de_DE.ISO8859-1", "UTF-8", "en_US", "ja",
                                     "bogus", "C.UTF-8", "en_US.utf8"}) {
                const uint32_t n = str(name);
                const std::string all = said(call("_setlocale", {kAll, n}));
                call("_setlocale", {kAll, c_name});
                const std::string numeric = said(call("_setlocale", {kNumeric, n}));
                const std::string whole = said(call("_setlocale", {kAll, 0}));
                call("_setlocale", {kAll, c_name});
                line(std::string("locale.setlocale:") + name, all + " " + numeric + " " + whole);
            }
            line("locale.setlocale:C/C/C/POSIX/C/C",
                 said(call("_setlocale", {kAll, str("C/C/C/POSIX/C/C")})) + " " +
                     said(call("_setlocale", {kNumeric, 0})));
            line("locale.setlocale:C/POSIX", said(call("_setlocale", {kAll, str("C/POSIX")})));
            call("_setlocale", {kAll, c_name});
            clearErrno();
            line("locale.setlocale:7,C", said(call("_setlocale", {7, c_name})) + " " + std::to_string(errnoNow()));
            const struct {
                const char* name;
                uint32_t item;
            } items[] = {{"CODESET", 0},  {"D_T_FMT", 1},   {"D_FMT", 2},       {"T_FMT", 3},       {"T_FMT_AMPM", 4},
                         {"AM_STR", 5},   {"PM_STR", 6},    {"DAY_1", 7},       {"ABDAY_1", 14},    {"MON_1", 21},
                         {"ABMON_1", 33}, {"MON_12", 32},   {"RADIXCHAR", 50},  {"THOUSEP", 51},    {"YESEXPR", 52},
                         {"NOEXPR", 53},  {"CRNCYSTR", 56}, {"ERA", 45},        {"ALT_DIGITS", 49}, {"unknown:9999", 9999}};
            for (const auto& it : items) {
                line(std::string("locale.nl_langinfo:C.") + it.name, said(call("_nl_langinfo", {it.item})));
            }
            return 0;
        }

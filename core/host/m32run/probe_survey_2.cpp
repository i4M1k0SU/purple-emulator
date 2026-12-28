// Part of core/host/m32run.cpp: main's probe --survey, its second half.
            {
                // The one-app stretch. A tree keyed by strings with strcmp as
                // the comparison, walked; the sorts over inline eight-byte
                // strings, which strcmp compares where they lie.
                const uint32_t root = scratch + 0x4000;
                memory.write<uint32_t>(root, 0);
                const uint32_t cmp = loader.trapForSymbol("_strcmp");
                for (const char* k : {"m", "c", "x", "a"})
                    call("_tsearch", {put(scratch + 0x4100 + 0x10 * static_cast<uint32_t>(*k - 'a'), k), root, cmp});
                const uint32_t found = call("_tfind", {put(scratch + 0x4400, "x"), root, cmp});
                say("tfind(x) is the node keyed x", found ? str(memory.read<uint32_t>(found)) : "(none)");
                num("tfind(q) is null", call("_tfind", {put(scratch + 0x4400, "q"), root, cmp}));
                num("tdelete(c) answers", call("_tdelete", {put(scratch + 0x4400, "c"), root, cmp}) != 0);
                num("...and c is gone", call("_tfind", {put(scratch + 0x4400, "c"), root, cmp}));
                const uint32_t arr = scratch + 0x4500;
                const char* words[5] = {"pear", "fig", "apple", "fig", "kiwi"};
                for (uint32_t i = 0; i < 5; ++i) {
                    memset(memory.host(arr + 8 * i), 0, 8);
                    memcpy(memory.host(arr + 8 * i), words[i], strlen(words[i]));
                }
                // The second "fig" is marked after its terminator, so a stable
                // sort is seen to keep it second.
                memory.write<uint8_t>(arr + 8 * 3 + 7, 'B');
                {
                    // The ObjC bridge's half is reached the way a guest reaches
                    // it: through the trap, from an interpreter of its own.
                    Interpreter t(img, memory, loader);
                    t.cpu().sp() = scratch + 0xE800;
                    StopReason sr = t.call(loader.trapForSymbol("_mergesort"), {arr, 5, 8, cmp}, 64);
                    if (sr == StopReason::ImportTrap) bridge.dispatch(t, t.stopImport());
                }
                std::string sorted;
                for (uint32_t i = 0; i < 5; ++i) sorted += str(arr + 8 * i) + (memory.read<uint8_t>(arr + 8 * i + 7) == 'B' ? "*" : "") + " ";
                say("mergesort, stable", sorted);
                printf("  %-34s  %u %u %s\n", "fls(0x90), __ashrdi3(-64, 3)", call("_fls", {0x90}),
                       call("___ashrdi3", {static_cast<uint32_t>(-64), 0xFFFFFFFFu, 3}),
                       std::to_string(static_cast<int64_t>(probe.cpu().r[0] | (uint64_t(probe.cpu().r[1]) << 32))).c_str());
                const uint32_t q = scratch + 0x4600;
                call("_lldiv", {q, 17, 0, 5, 0});
                printf("  %-34s  %lld %lld\n", "lldiv(17, 5)", (long long)memory.read<int64_t>(q), (long long)memory.read<int64_t>(q + 8));
                call("_strtoumax", {put(scratch + 0x1000, "18446744073709551615"), 0, 10});
                num("strtoumax of 2^64-1 fills both halves", probe.cpu().r[0] == 0xFFFFFFFFu && probe.cpu().r[1] == 0xFFFFFFFFu);
                const uint32_t w = scratch + 0x4700;
                const char* hay = "hello world";
                for (uint32_t i = 0; i <= strlen(hay); ++i) memory.write<uint32_t>(w + 4 * i, (uint8_t)hay[i]);
                const uint32_t wn = scratch + 0x4780;
                for (uint32_t i = 0; i <= 3; ++i) memory.write<uint32_t>(wn + 4 * i, (uint8_t)"wor"[i]);
                num("wcsstr finds wor at 6", (call("_wcsstr", {w, wn}) - w) / 4);
                const uint32_t num_w = scratch + 0x47c0;
                for (uint32_t i = 0; i <= 4; ++i) memory.write<uint32_t>(num_w + 4 * i, (uint8_t)"-42x"[i]);
                num("wcstol(-42x)", call("_wcstol", {num_w, 0, 10}));
                // A deadline already past, which is answered at once: KERN_SUCCESS.
                num("mach_wait_until(1)", call("_mach_wait_until", {1, 0}));
                {
                    // wcstoull and wcstoll past 32 bits, in both halves, and
                    // where each stopped.
                    const uint32_t big_w = scratch + 0x47e0, big_end = scratch + 0x47dc;
                    const char* big = "18446744073709551615 x";
                    for (uint32_t i = 0; i <= strlen(big); ++i) memory.write<uint32_t>(big_w + 4 * i, (uint8_t)big[i]);
                    call("_wcstoull", {big_w, big_end, 10});
                    printf("  %-34s  %08x%08x %u\n", "wcstoull(2^64-1), chars read", probe.cpu().r[1], probe.cpu().r[0],
                           (memory.read<uint32_t>(big_end) - big_w) / 4);
                    for (uint32_t i = 0; i <= 12; ++i) memory.write<uint32_t>(big_w + 4 * i, (uint8_t)"-5000000000"[i < 11 ? i : 11]);
                    call("_wcstoll", {big_w, 0, 10});
                    printf("  %-34s  %lld\n", "wcstoll(-5000000000)",
                           (long long)(probe.cpu().r[0] | (uint64_t(probe.cpu().r[1]) << 32)));
                }
                {
                    // bzip2 both ways through the bridge.
                    const uint32_t cs = scratch + 0x4800, plain = scratch + 0x4900, packed = scratch + 0x4a00, back = scratch + 0x4c00;
                    for (uint32_t i = 0; i < 100; ++i) memory.write<uint8_t>(plain + i, static_cast<uint8_t>('a' + i % 7));
                    memset(memory.host(cs), 0, 48);
                    call("_BZ2_bzCompressInit", {cs, 9, 0, 30});
                    memory.write<uint32_t>(cs, plain); memory.write<uint32_t>(cs + 4, 100);
                    memory.write<uint32_t>(cs + 16, packed); memory.write<uint32_t>(cs + 20, 0x200);
                    const uint32_t crc = call("_BZ2_bzCompress", {cs, 2 /* BZ_FINISH */});
                    const uint32_t packed_n = memory.read<uint32_t>(cs + 24);
                    call("_BZ2_bzCompressEnd", {cs});
                    memset(memory.host(cs), 0, 48);
                    call("_BZ2_bzDecompressInit", {cs, 0, 0});
                    memory.write<uint32_t>(cs, packed); memory.write<uint32_t>(cs + 4, packed_n);
                    memory.write<uint32_t>(cs + 16, back); memory.write<uint32_t>(cs + 20, 0x200);
                    const uint32_t drc = call("_BZ2_bzDecompress", {cs});
                    printf("  %-34s  %d %d %u %d\n", "bzip2 round trip: rc, rc, out, same", crc, drc,
                           memory.read<uint32_t>(cs + 24), memcmp(memory.host(plain), memory.host(back), 100) == 0);
                    call("_BZ2_bzDecompressEnd", {cs});
                }
                {
                    // ICU: NFC composes e and a combining acute into one.
                    const uint32_t st = scratch + 0x4d00, src = scratch + 0x4d10, dst = scratch + 0x4d40;
                    memory.write<int32_t>(st, 0);
                    const uint32_t nfc = call("_unorm2_getNFCInstance", {st});
                    memory.write<uint16_t>(src, 'e'); memory.write<uint16_t>(src + 2, 0x0301); memory.write<uint16_t>(src + 4, 0);
                    const uint32_t n = call("_unorm2_normalize", {nfc, src, 2, dst, 8, st});
                    printf("  %-34s  %u %04x\n", "unorm2_normalize(e + acute)", n, memory.read<uint16_t>(dst));
                    memory.write<int32_t>(st, 0);
                    const uint32_t bidi = call("_ubidi_open", {});
                    const uint32_t txt = scratch + 0x4d80;
                    const uint16_t mixed[] = {'a', 'b', ' ', 0x05D0, 0x05D1, 0};
                    memcpy(memory.host(txt), mixed, sizeof mixed);
                    call("_ubidi_setPara", {bidi, txt, 5, 0, 0, st});
                    num("ubidi_countRuns over ab + two Hebrew", call("_ubidi_countRuns", {bidi, st}));
                    call("_ubidi_close", {bidi});
                }
                {
                    // libxml2's push parser building a document, and with a SAX
                    // table whose startElement is putenv -- handed the guest's
                    // user data first, which is the string it sets.
                    const char* doc = "<r><a/></r>";
                    const uint32_t ctxt = call("_xmlCreatePushParserCtxt", {0, 0, 0, 0, 0});
                    num("xmlParseChunk, whole and terminated",
                        call("_xmlParseChunk", {ctxt, put(scratch + 0x5000, doc), static_cast<uint32_t>(strlen(doc)), 1}));
                    const uint32_t made = ctxt ? memory.read<uint32_t>(ctxt + 8) : 0;
                    const uint32_t root = made ? call("_xmlDocGetRootElement", {made}) : 0;
                    printf("  %-34s  %d %s\n", "push parser: wellFormed, root", ctxt ? memory.read<int32_t>(ctxt + 12) : -1,
                           root ? str(memory.read<uint32_t>(root + 8)).c_str() : "-");
                    call("_xmlFreeParserCtxt", {ctxt});
                    const uint32_t sax = scratch + 0x5100;
                    memset(memory.host(sax), 0, 128);
                    memory.write<uint32_t>(sax + 4 * 14, loader.trapForSymbol("_putenv"));
                    const uint32_t user = put(scratch + 0x5200, "IOS32_SAX=started");
                    const uint32_t c2 = call("_xmlCreatePushParserCtxt", {sax, user, 0, 0, 0});
                    call("_xmlParseChunk", {c2, put(scratch + 0x5000, doc), static_cast<uint32_t>(strlen(doc)), 1});
                    call("_xmlFreeParserCtxt", {c2});
                    say("SAX startElement ran with the user data", str(call("_getenv", {put(scratch + 0x1000, "IOS32_SAX")})));
                    // The writer, onto a file, read back.
                    char wpath[] = "/tmp/ios32_xmlw_XXXXXX";
                    const int wfd = mkstemp(wpath);
                    if (wfd >= 0) close(wfd);
                    const uint32_t w = call("_xmlNewTextWriterFilename", {put(scratch + 0x5300, wpath), 0});
                    call("_xmlTextWriterStartDocument", {w, 0, put(scratch + 0x5400, "UTF-8"), 0});
                    call("_xmlTextWriterStartElement", {w, put(scratch + 0x5410, "a")});
                    call("_xmlTextWriterWriteAttribute", {w, put(scratch + 0x5420, "k"), put(scratch + 0x5430, "v")});
                    call("_xmlTextWriterWriteString", {w, put(scratch + 0x5440, "hi")});
                    call("_xmlTextWriterEndDocument", {w});
                    call("_xmlFreeTextWriter", {w});
                    std::string written;
                    if (FILE* fp = fopen(wpath, "r")) {
                        char buf[256] = {};
                        size_t n = fread(buf, 1, sizeof buf - 1, fp);
                        fclose(fp);
                        written.assign(buf, n);
                    }
                    unlink(wpath);
                    say("xmlTextWriter wrote", written.find("<a k=\"v\">hi</a>") != std::string::npos ? "<a k=\"v\">hi</a>" : written);
                    // The reader over a document handed by pointer.
                    const uint32_t rd = call("_xmlReaderForDoc", {put(scratch + 0x5500, "<a b='1'/>"), 0, 0, 0});
                    call("_xmlTextReaderRead", {rd});
                    call("_xmlTextReaderMoveToFirstAttribute", {rd});
                    say("reader: first attribute's local name", str(call("_xmlTextReaderConstLocalName", {rd})));
                    call("_xmlTextReaderMoveToElement", {rd});
                    say("reader: GetAttribute(b)", str(call("_xmlTextReaderGetAttribute", {rd, put(scratch + 0x5600, "b")})));
                    call("_xmlFreeTextReader", {rd});
                }
                {
                    // JavaScriptCore: a script evaluated, a function made from
                    // script source and called with an argument.
                    const uint32_t jctx = call("_JSGlobalContextCreate", {0});
                    const uint32_t script = call("_JSStringCreateWithUTF8CString", {put(scratch + 0x5700, "6 * 7")});
                    const uint32_t v = call("_JSEvaluateScript", {jctx, script, 0, 0, 1, 0});
                    call("_JSValueToNumber", {jctx, v, 0});
                    const uint64_t bits = probe.cpu().r[0] | (uint64_t(probe.cpu().r[1]) << 32);
                    double d;
                    memcpy(&d, &bits, 8);
                    printf("  %-34s  %g %u\n", "JSEvaluateScript(6 * 7), its type", d, call("_JSValueGetType", {jctx, v}));
                    const uint32_t pname = call("_JSStringCreateWithUTF8CString", {put(scratch + 0x5720, "a")});
                    const uint32_t body = call("_JSStringCreateWithUTF8CString", {put(scratch + 0x5740, "return a + 1;")});
                    memory.write<uint32_t>(scratch + 0x5760, pname);
                    const uint32_t fn = call("_JSObjectMakeFunction", {jctx, 0, 1, scratch + 0x5760, body, 0, 1, 0});
                    call("_JSValueMakeNumber", {jctx, 0, 0x40450000u});  // 42.0
                    memory.write<uint32_t>(scratch + 0x5770, probe.cpu().r[0]);
                    const uint32_t r = call("_JSObjectCallAsFunction", {jctx, fn, 0, 1, scratch + 0x5770, 0});
                    call("_JSValueToNumber", {jctx, r, 0});
                    const uint64_t rb = probe.cpu().r[0] | (uint64_t(probe.cpu().r[1]) << 32);
                    double rd;
                    memcpy(&rd, &rb, 8);
                    printf("  %-34s  %g\n", "JSObjectCallAsFunction(a + 1, 42)", rd);
                    call("_JSStringRelease", {script});
                    call("_JSStringRelease", {pname});
                    call("_JSStringRelease", {body});
                    call("_JSGlobalContextRelease", {jctx});
                }
                {
                    // simd's inverses: a 2x2 diagonal, and a 3x3 whose columns
                    // are padded to four floats.
                    const uint32_t o2 = scratch + 0x5800, o3 = scratch + 0x5840;
                    call("___invert_f2", {o2, 0x40000000u /* 2 */, 0, 0, 0x40800000u /* 4 */});
                    printf("  %-34s  %g %g %g %g\n", "__invert_f2(diag 2, 4)", memory.read<float>(o2), memory.read<float>(o2 + 4),
                           memory.read<float>(o2 + 8), memory.read<float>(o2 + 12));
                    call("___invert_f3", {o3, 0x40000000u, 0, 0, 0, 0, 0x40000000u, 0, 0, 0, 0, 0x41000000u /* 8 */, 0});
                    printf("  %-34s  %g %g %g\n", "__invert_f3(diag 2, 2, 8)", memory.read<float>(o3), memory.read<float>(o3 + 20),
                           memory.read<float>(o3 + 40));
                }
                {
                    // fts over a directory of a file and a directory.
                    char dir[] = "/tmp/ios32_fts_XXXXXX";
                    if (mkdtemp(dir)) {
                        mkdir((std::string(dir) + "/d").c_str(), 0755);
                        if (FILE* fp = fopen((std::string(dir) + "/d/f").c_str(), "w")) fclose(fp);
                        const uint32_t argv = scratch + 0x4e00;
                        memory.write<uint32_t>(argv, put(scratch + 0x4e10, dir));
                        memory.write<uint32_t>(argv + 4, 0);
                        const uint32_t fts = call("_fts_open", {argv, 0x10 /* FTS_PHYSICAL */, 0});
                        std::string seen;
                        for (int k = 0; k < 10; ++k) {
                            const uint32_t e = call("_fts_read", {fts});
                            if (!e || e == 0xDEADBEEFu) break;
                            if (memory.read<int16_t>(e + 54) > 0)  // the root's own name is the temporary one
                                seen += str(e + 68) + ":" + std::to_string(memory.read<uint16_t>(e + 56)) + " ";
                        }
                        call("_fts_close", {fts});
                        say("fts: name:info below the root", seen);
                        unlink((std::string(dir) + "/d/f").c_str());
                        rmdir((std::string(dir) + "/d").c_str());
                        rmdir(dir);
                    }
                }
            }
            {
                // glob over a directory this harness makes, and scandir over
                // the same one sorted by alphasort.
                char dir[] = "/tmp/ios32_glob_XXXXXX";
                if (mkdtemp(dir)) {
                    for (const char* n : {"b.txt", "a.txt", "c.dat"}) {
                        std::string p = std::string(dir) + "/" + n;
                        if (FILE* fp = fopen(p.c_str(), "w")) fclose(fp);
                    }
                    const uint32_t g = scratch + 0x1600;
                    memset(memory.host(g), 0, 44);
                    const std::string pat = std::string(dir) + "/*.txt";
                    num("glob *.txt", call("_glob", {put(scratch + 0x1000, pat.c_str()), 0, 0, g}));
                    num("glob's count", memory.read<uint32_t>(g));
                    const uint32_t pv = memory.read<uint32_t>(g + 16);
                    say("glob's first", pv ? std::string(strrchr(str(memory.read<uint32_t>(pv)).c_str(), '/') + 1) : "(none)");
                    call("_globfree", {g});
                    const uint32_t list_at = scratch + 0x1700;
                    const uint32_t n = call("_scandir", {put(scratch + 0x1000, dir), list_at, 0,
                                                          loader.trapForSymbol("_alphasort")});
                    std::string names;
                    const uint32_t list = memory.read<uint32_t>(list_at);
                    for (uint32_t i = 0; list && i < n; ++i)
                        names += (i ? "," : "") + str(memory.read<uint32_t>(list + 4 * i) + 21);
                    say("scandir with alphasort", names);
                    for (const char* nm : {"b.txt", "a.txt", "c.dat"}) unlink((std::string(dir) + "/" + nm).c_str());
                    rmdir(dir);
                }
            }
            say("basename of /a/b/c.txt/", str(call("_basename", {put(scratch + 0x1000, "/a/b/c.txt/")})));
            say("dirname of /a/b/c.txt", str(call("_dirname", {put(scratch + 0x1000, "/a/b/c.txt")})));
            say("basename of nothing", str(call("_basename", {0})));
            put(scratch + 0x1000, "hello");
            num("strnlen of hello, at most 3", call("_strnlen", {scratch + 0x1000, 3}));
            num("strnlen of hello, at most 10", call("_strnlen", {scratch + 0x1000, 10}));
            num("umask's first answer", call("_umask", {077}));
            num("umask's second answer", call("_umask", {022}));
            say("realpath of /tmp/../tmp",
                 str(call("_realpath$DARWIN_EXTSN", {put(scratch + 0x1000, "/tmp/../tmp"), 0})));
            // The host's mach ticks and timebase -- a device's 24 MHz on Apple
            // silicon -- rather than nanoseconds over 1/1, so the guest's
            // conversion agrees with CVGetCurrentHostTime and mHostTime.
            {
                const uint32_t tb = scratch + 0x1080;
                call("_mach_timebase_info", {tb});
                mach_timebase_info_data_t host{};
                mach_timebase_info(&host);
                const uint64_t before = mach_absolute_time();
                call("_mach_absolute_time", {});
                const uint64_t guest = probe.cpu().r[0] | (uint64_t(probe.cpu().r[1]) << 32);
                const uint64_t after = mach_absolute_time();
                num("mach_timebase_info is the host's, and mach_absolute_time its clock",
                    memory.read<uint32_t>(tb) == host.numer && memory.read<uint32_t>(tb + 4) == host.denom &&
                        guest >= before && guest <= after);
            }
            // The phone's mount table, and statfs naming the mount a path is
            // on. Office's PathStripToRootW matched every path against an
            // empty table, and every cache was an "invalid location".
            {
                constexpr uint32_t kStatfs = 2168;
                const uint32_t fs = call("_malloc", {3 * kStatfs});
                num("getfsstat counts the mounts", call("_getfsstat", {0, 0, 2}));
                const uint32_t got = call("_getfsstat", {fs, 3 * kStatfs, 2});
                std::string mounts;
                for (uint32_t i = 0; i < got && i < 3; ++i)
                    mounts += (i ? "," : "") + str(fs + i * kStatfs + 88) + ":" + str(fs + i * kStatfs + 72);
                say("getfsstat's mounts", mounts);
                num("...and into room for one, one", call("_getfsstat", {fs, kStatfs + 10, 2}));
                call("_statfs", {put(scratch + 0x1000, "/tmp"), fs});
                say("statfs of /tmp is mounted on", str(fs + 88) + " " + std::to_string(memory.read<uint32_t>(fs) > 0));
                call("_statfs", {put(scratch + 0x1000, "/usr/lib"), fs});
                say("statfs of /usr/lib is mounted on", str(fs + 88));
                call("_free", {fs});
            }
            num("syscall ptrace deny-attach", call("_syscall", {26, 31, 0, 0}));
            num("syscall getpid is getpid", call("_syscall", {20}) == static_cast<uint32_t>(getpid()));
            num("syscall of nothing answered", call("_syscall", {999}));
            const uint32_t lc = call("_localeconv", {});
            say("localeconv decimal point", str(memory.read<uint32_t>(lc)));
            num("localeconv frac_digits", memory.read<uint8_t>(lc + 41));
            num("CNCopySupportedInterfaces", call("_CNCopySupportedInterfaces", {}));
            const uint32_t mh = scratch + 0x1100;
            const uint32_t header[7] = {0xFEEDFACEu, 12, 9, 2, 3, 400, 0x85};
            memcpy(memory.host(mh), header, sizeof header);
            call("_swap_mach_header", {mh, 1});
            words("swap_mach_header", mh, 3);
            memset(memory.host(mh), 0, 68);
            memcpy(memory.host(mh), "__text", 7);
            memory.write<uint32_t>(mh + 32, 0x1000);
            call("_swap_section", {mh, 1, 1});
            say("swap_section", str(mh) + " " + std::to_string(memory.read<uint32_t>(mh + 32)));
            const uint32_t mib = scratch + 0x1200, mibn = scratch + 0x1240;
            memory.write<uint32_t>(mibn, 4);
            num("sysctlnametomib hw.machine",
                call("_sysctlnametomib", {put(scratch + 0x1000, "hw.machine"), mib, mibn}));
            words("...its numbers", mib, static_cast<int>(memory.read<uint32_t>(mibn)));
            const uint32_t pw = call("_getpwuid", {0});
            say("getpwuid(0)", str(pw ? memory.read<uint32_t>(pw) : 0) + " " +
                                    std::to_string(pw ? memory.read<uint32_t>(pw + 8) : 99));
            num("...the same storage again", call("_getpwuid", {0}) == pw);
            const uint32_t gr = call("_getgrgid", {0});
            say("getgrgid(0)", str(gr ? memory.read<uint32_t>(gr) : 0));
            num("pthread_sigmask", call("_pthread_sigmask", {1, 0, 0}));
            put(scratch + 0x1000, "abc");
            call("_CC_MD4", {scratch + 0x1000, 3, scratch + 0x1300});
            {
                std::string h;
                char b[4];
                for (int i = 0; i < 16; ++i) {
                    snprintf(b, sizeof b, "%02x", memory.read<uint8_t>(scratch + 0x1300 + i));
                    h += b;
                }
                say("CC_MD4 of abc", h);
            }
            // setjmp and longjmp in armv7's own layout, which a coroutine
            // library writes into: G5's engine makes a context with setjmp,
            // puts a new stack in word 7 and an entry point in word 8, and
            // the longjmp to it is the coroutine's first instruction.
            {
                const uint32_t jb = scratch + 0x1800;
                auto& c = probe.cpu();
                for (uint32_t& r : c.r) r = 0xDEADBEEF;
                c.r[0] = jb;
                c.r[4] = 0x44; c.r[8] = 0x88; c.r[10] = 0xAA; c.r[11] = 0xBB;
                c.sp() = scratch + 0xF000;
                c.lr() = 0x1235;
                std::string serr;
                bridge.libc().call("_setjmp", probe, bridge, &serr);
                num("setjmp lays the registers out as armv7 does",
                    memory.read<uint32_t>(jb) == 0x44 && memory.read<uint32_t>(jb + 16) == 0x88 &&
                        memory.read<uint32_t>(jb + 20) == 0xAA && memory.read<uint32_t>(jb + 24) == 0xBB &&
                        memory.read<uint32_t>(jb + 28) == scratch + 0xF000 &&
                        memory.read<uint32_t>(jb + 32) == 0x1235);
                memory.write<uint32_t>(jb + 28, scratch + 0xE000);
                memory.write<uint32_t>(jb + 32, 0x5679);
                for (uint32_t& r : c.r) r = 0xDEADBEEF;
                c.r[0] = jb;
                c.r[1] = 7;
                bridge.libc().call("_longjmp", probe, bridge, &serr);
                num("...and longjmp goes where the words were rewritten to",
                    c.sp() == scratch + 0xE000 && c.lr() == 0x5679 && c.r[0] == 7 &&
                        c.r[4] == 0x44 && c.r[10] == 0xAA);
                memset(memory.host(jb), 0, 112);
                c.r[0] = jb;
                c.r[1] = 1;
                num("...and refuses a buffer nothing filled",
                    !bridge.libc().call("_longjmp", probe, bridge, &serr));
            }
            num("thread_policy_set", call("_thread_policy_set", {1, 1, 0, 0}));
            memory.write<uint32_t>(scratch + 0x1340, 4);
            memory.write<uint32_t>(scratch + 0x1350, 0xAAAAAAAAu);
            num("thread_policy_get", call("_thread_policy_get",
                                          {1, 2, scratch + 0x1350, scratch + 0x1340, scratch + 0x1348}));
            num("...answers the defaults", memory.read<uint32_t>(scratch + 0x1348) == 1 &&
                                               memory.read<uint32_t>(scratch + 0x1350) == 0);
            // The small C library the 1,346-app survey found unanswered.
            {
                const uint32_t w = scratch + 0x1400;
                put(w, "a/b/c");
                num("rindex finds the last slash", call("_rindex", {w, '/'}) - w);
                put(w + 0x20, "a/b/d");
                num("bcmp of the first four", call("_bcmp", {w, w + 0x20, 4}));
                num("...and of all five differs", call("_bcmp", {w, w + 0x20, 5}) != 0);
                num("__popcountsi2", call("___popcountsi2", {0xF0F00001u}));
                const char32_t ws[] = U"aabxc";
                const char32_t set[] = U"ab";
                memcpy(memory.host(w + 0x40), ws, sizeof ws);
                memcpy(memory.host(w + 0x60), set, sizeof set);
                num("wcsspn", call("_wcsspn", {w + 0x40, w + 0x60}));
                num("wcscspn", call("_wcscspn", {w + 0x40 + 12, w + 0x60}));
                // wcstok, the three-argument form: each token a pointer into
                // the string, the separator after it zeroed there, the place
                // kept in the caller's pointer, and null once there are none.
                {
                    const char32_t line[] = U",,ab,c;;d";
                    const char32_t seps[] = U",;";
                    const uint32_t text = w + 0xC0, sep = w + 0x100, last = w + 0x120;
                    memcpy(memory.host(text), line, sizeof line);
                    memcpy(memory.host(sep), seps, sizeof seps);
                    memory.write<uint32_t>(last, 0xDEADBEEF);
                    std::string walk;
                    uint32_t tok = call("_wcstok", {text, sep, last});
                    for (int i = 0; tok && i < 8; ++i) {
                        walk += "+" + std::to_string((tok - text) / 4) + ":";
                        for (uint32_t p = tok; memory.read<uint32_t>(p); p += 4)
                            walk += static_cast<char>(memory.read<uint32_t>(p));
                        tok = call("_wcstok", {0, sep, last});
                    }
                    say("wcstok walks the tokens", walk);
                    num("...and leaves no place behind", memory.read<uint32_t>(last));
                    num("...and has nothing more to give", call("_wcstok", {0, sep, last}));
                }
                memory.write<uint16_t>(w + 0x80, 1);
                memory.write<uint16_t>(w + 0x82, 2);
                memory.write<uint16_t>(w + 0x84, 3);
                call("_seed48", {w + 0x80});
                const uint32_t was = call("_seed48", {w + 0x80});
                num("seed48 answers the seed before", was && memory.read<uint16_t>(was) == 1 &&
                                                          memory.read<uint16_t>(was + 2) == 2 &&
                                                          memory.read<uint16_t>(was + 4) == 3);
                num("setgid of someone else", call("_setgid", {0}));
                put(w + 0x100, "abcdef");
                num("memccpy stops after its character", call("_memccpy", {w + 0x120, w + 0x100, 'c', 6}) - (w + 0x120));
                num("pthread_rwlockattr_init", call("_pthread_rwlockattr_init", {w + 0x140}));
                call("_strmode", {0040755, w + 0x160});
                say("strmode of a directory", str(w + 0x160));
                call("_initstate", {1, w + 0x180, 128});
                num("setstate answers initstate's array", call("_setstate", {w + 0x200}) == w + 0x180);
                // A lock taken with open, and flock, held by somebody else for a
                // moment: the guest's call waits and then has it.
                {
                    // In a directory of this run's own: two suites at once
                    // (two worktrees) shared one lock file, took each other's
                    // locks and removed it under each other, and F_GETPATH of
                    // a descriptor that never opened came back empty.
                    const char* tmp = getenv("TMPDIR");
                    std::string ldir = std::string(tmp && *tmp ? tmp : "/tmp") + "/ios32-lock-probe-XXXXXX";
                    if (!mkdtemp(ldir.data())) ldir = tmp && *tmp ? tmp : "/tmp";
                    const std::string lpath = ldir + "/ios32-lock-probe";
                    const int held = ::open(lpath.c_str(), O_RDWR | O_CREAT | O_EXLOCK, 0644);
                    std::thread release([held] { usleep(100000); ::close(held); });
                    put(w + 0x6C0, lpath.c_str());
                    const uint32_t fd = call("_open", {w + 0x6C0, O_RDWR | O_CREAT | O_EXLOCK, 0644});
                    release.join();
                    num("open O_EXLOCK has it once let go", static_cast<int32_t>(fd) >= 0);
                    const int other = ::open(lpath.c_str(), O_RDWR);
                    const int theirs = ::flock(other, LOCK_EX | LOCK_NB);
                    num("...and holds it against another", theirs != 0);
                    call("_close", {fd});
                    ::flock(other, LOCK_EX);
                    std::thread give([other] { usleep(100000); ::flock(other, LOCK_UN); });
                    const uint32_t mine = call("_open", {w + 0x6C0, O_RDWR});
                    const uint32_t rc = call("_flock", {mine, LOCK_EX});
                    give.join();
                    num("flock LOCK_EX has it once let go", rc);
                    call("_close", {mine});
                    ::close(other);
                    // The fcntl commands that take a pointer, each struct
                    // copied across: Office's Win32 layer asks F_GETLK of
                    // every file it opens and F_GETPATH of its caches, and
                    // the refusal ended its launch.
                    {
                        const uint32_t f = call("_open", {w + 0x6C0, O_RDWR});
                        const uint32_t lk = w + 0x700;  // struct flock, 24 bytes
                        memset(memory.host(lk), 0, 24);
                        memory.write<int16_t>(lk + 20, F_WRLCK);  // l_type
                        memory.write<int16_t>(lk + 22, SEEK_SET);  // l_whence
                        const uint32_t got = call("_fcntl", {f, F_GETLK, lk});
                        num("fcntl F_GETLK answers the lock as free",
                            got == 0 && memory.read<int16_t>(lk + 20) == F_UNLCK);
                        memory.write<int16_t>(lk + 20, F_WRLCK);
                        num("...F_SETLK takes it", call("_fcntl", {f, F_SETLK, lk}));
                        const uint32_t where = w + 0x800;
                        call("_fcntl", {f, F_GETPATH, where});
                        const std::string named = str(where);
                        const size_t slash = named.rfind('/');
                        say("...F_GETPATH names the file",
                            slash == std::string::npos ? "(nothing)" : named.substr(slash + 1));
                        const uint32_t dup = call("_fcntl", {f, F_DUPFD, 0});
                        num("...and F_DUPFD's copy is the guest's to close",
                            static_cast<int32_t>(dup) > 2 && call("_close", {dup}) == 0);
                        call("_close", {f});
                    }
                    ::remove(lpath.c_str());
                    ::rmdir(ldir.c_str());
                }
                // bzip2's file interface over a real file, written and read
                // back, and its buffer interface in a round trip.
                {
                    const char* tmp = getenv("TMPDIR");
                    const std::string bpath = std::string(tmp && *tmp ? tmp : "/tmp") + "/ios32-bz-probe.bz2";
                    const uint32_t pth = w + 0x300, err = w + 0x3F0, nin = w + 0x3F4, nout = w + 0x3F8;
                    put(pth, bpath.c_str());
                    put(w + 0x3E0, "w");
                    put(w + 0x3E4, "r");
                    put(w + 0x400, "hello, bzip2");
                    uint32_t f = call("_fopen", {pth, w + 0x3E0});
                    const uint32_t bw = call("_BZ2_bzWriteOpen", {err, f, 9, 0, 0});
                    call("_BZ2_bzWrite", {err, bw, w + 0x400, 12});
                    call("_BZ2_bzWriteClose", {err, bw, 0, nin, nout});
                    call("_fclose", {f});
                    num("BZ2_bzWriteClose counted in", memory.read<uint32_t>(nin));
                    f = call("_fopen", {pth, w + 0x3E4});
                    const uint32_t br = call("_BZ2_bzReadOpen", {err, f, 0, 0, 0, 0});
                    memset(memory.host(w + 0x440), 0, 32);
                    const uint32_t got = call("_BZ2_bzRead", {err, br, w + 0x440, 32});
                    num("BZ2_bzRead, end of stream", memory.read<uint32_t>(err) == 4 /* BZ_STREAM_END */);
                    call("_BZ2_bzReadClose", {err, br});
                    call("_fclose", {f});
                    ::remove(bpath.c_str());
                    say("BZ2_bzRead read back", got == 12 ? str(w + 0x440) : "?");
                    memory.write<uint32_t>(w + 0x480, 256);
                    call("_BZ2_bzBuffToBuffCompress", {w + 0x500, w + 0x480, w + 0x400, 12, 9, 0, 0});
                    memory.write<uint32_t>(w + 0x484, 32);
                    memset(memory.host(w + 0x600), 0, 32);
                    call("_BZ2_bzBuffToBuffDecompress", {w + 0x600, w + 0x484, w + 0x500,
                                                         memory.read<uint32_t>(w + 0x480), 0, 0});
                    say("BZ2_bzBuffToBuff round trip", str(w + 0x600));
                }
                // erand48 over the caller's three shorts is the host's over the same.
                memory.write<uint16_t>(w + 0x88, 7);
                memory.write<uint16_t>(w + 0x8A, 8);
                memory.write<uint16_t>(w + 0x8C, 9);
                call("_erand48", {w + 0x88});
                unsigned short xs[3] = {7, 8, 9};
                const double want = ::erand48(xs);
                uint64_t got_bits = probe.cpu().r[0] | (uint64_t)probe.cpu().r[1] << 32;
                double got_d;
                memcpy(&got_d, &got_bits, 8);
                num("erand48 is the host's over the same seed",
                    got_d == want && memory.read<uint16_t>(w + 0x88) == xs[0]);
                // Two map rects, eight doubles by value: one overlapping, one not.
                auto dw = [](double d) {
                    uint64_t b;
                    memcpy(&b, &d, 8);
                    return std::pair<uint32_t, uint32_t>((uint32_t)b, (uint32_t)(b >> 32));
                };
                auto rects = [&](double ax, double ay, double aw, double ah,
                                 double bx, double by, double bw, double bh) {
                    std::vector<uint32_t> v;
                    for (double d : {ax, ay, aw, ah, bx, by, bw, bh}) {
                        const auto [lo, hi] = dw(d);
                        v.push_back(lo);
                        v.push_back(hi);
                    }
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().sp() = scratch + 0xF000;
                    for (size_t i = 0; i < v.size(); ++i) {
                        if (i < 4) probe.cpu().r[i] = v[i];
                        else memory.write<uint32_t>(probe.cpu().sp() + (uint32_t)(i - 4) * 4, v[i]);
                    }
                    std::string serr;
                    bridge.libc().call("_MKMapRectIntersectsRect", probe, bridge, &serr);
                    return probe.cpu().r[0];
                };
                num("MKMapRectIntersectsRect, overlapping", rects(0, 0, 10, 10, 5, 5, 10, 10));
                num("...and apart", rects(0, 0, 10, 10, 20, 20, 5, 5));
                // <complex.h>: a double complex is r0:r1 and r2:r3 both ways.
                auto cx = [&](const char* fn, std::initializer_list<double> parts) {
                    std::vector<uint32_t> v;
                    for (double d : parts) {
                        const auto [lo, hi] = dw(d);
                        v.push_back(lo);
                        v.push_back(hi);
                    }
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().sp() = scratch + 0xF000;
                    for (size_t i = 0; i < v.size(); ++i) {
                        if (i < 4) probe.cpu().r[i] = v[i];
                        else memory.write<uint32_t>(probe.cpu().sp() + (uint32_t)(i - 4) * 4, v[i]);
                    }
                    std::string serr;
                    bridge.libc().call(fn, probe, bridge, &serr);
                    auto part = [&](int k) {
                        const uint64_t b = probe.cpu().r[k] | (uint64_t)probe.cpu().r[k + 1] << 32;
                        double d;
                        memcpy(&d, &b, 8);
                        return d;
                    };
                    return std::pair<double, double>(part(0), part(2));
                };
                const auto root = cx("_csqrt", {-4.0, 0.0});
                const auto mag = cx("_cabs", {3.0, 4.0});
                const auto sq = cx("_cpow", {0.0, 1.0, 2.0, 0.0});
                num("csqrt(-4) is 2i, cabs(3+4i) is 5, i squared is -1",
                    std::fabs(root.first) < 1e-12 && std::fabs(root.second - 2.0) < 1e-12 &&
                        mag.first == 5.0 && std::fabs(sq.first + 1.0) < 1e-12 &&
                        std::fabs(sq.second) < 1e-12);
                // InvertAndTranspose of a matrix with one off-diagonal term:
                // the inverse's term moves across the diagonal.
                const uint32_t out = scratch + 0x1900;
                const float m[9] = {2, 0, 0, 1, 4, 0, 0, 0, 8};
                std::vector<uint32_t> regs = {out};
                for (float f : m) {
                    uint32_t b;
                    memcpy(&b, &f, 4);
                    regs.push_back(b);
                }
                regs.push_back(0);
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = scratch + 0xF000;
                for (size_t i = 0; i < regs.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = regs[i];
                    else memory.write<uint32_t>(probe.cpu().sp() + (uint32_t)(i - 4) * 4, regs[i]);
                }
                std::string serr;
                bridge.libc().call("_GLKMatrix3InvertAndTranspose", probe, bridge, &serr);
                float r[9];
                memcpy(r, memory.host(out), 36);
                num("GLKMatrix3InvertAndTranspose moves the term across",
                    r[0] == 0.5f && r[4] == 0.25f && r[1] == -0.125f && r[3] == 0.0f);
                const uint32_t trunc = bridge.libc().iostreamTable("__ZNSt8ios_base5truncE", loader, bridge);
                const uint32_t basef = bridge.libc().iostreamTable("__ZNSt8ios_base9basefieldE", loader, bridge);
                num("ios_base::trunc and basefield have their values",
                    trunc && basef && memory.read<uint32_t>(trunc) == 0x20 && memory.read<uint32_t>(basef) == 0x4A);
            }
            num("pid_for_task", call("_pid_for_task", {1, scratch + 0x1310}));
            num("...is the process", memory.read<uint32_t>(scratch + 0x1310) == static_cast<uint32_t>(getpid()));
            put(scratch + 0x1320, "readable");
            num("vm_read of mapped memory",
                call("_vm_read", {1, scratch + 0x1320, 9, scratch + 0x1340, scratch + 0x1344}));
            say("...the copy", str(memory.read<uint32_t>(scratch + 0x1340)) + " " +
                                    std::to_string(memory.read<uint32_t>(scratch + 0x1344)));
            num("vm_read of the null page",
                call("_vm_read", {1, 0x1000, 9, scratch + 0x1340, scratch + 0x1344}));
            num("mig_get_reply_port is a port", call("_mig_get_reply_port", {}) != 0);
            // vm_region_recurse over the guest's own regions: the one holding
            // this scratch page, read and write.
            {
                const uint32_t ra = scratch + 0x1350, rs = scratch + 0x1354, rd = scratch + 0x1358;
                const uint32_t ri = scratch + 0x1360, rc = scratch + 0x13C0;
                memory.write<uint32_t>(ra, scratch + 0x100);
                memory.write<uint32_t>(rd, 0);
                memory.write<uint32_t>(rc, 19);
                num("vm_region_recurse", call("_vm_region_recurse_64", {1, ra, rs, rd, ri, rc}));
                num("...finds the scratch region", memory.read<uint32_t>(ra) == scratch);
                num("...its protection", memory.read<uint32_t>(ri));
                memory.write<uint32_t>(ra, 0xFFFFF000u);
                num("...past every region", call("_vm_region_recurse_64", {1, ra, rs, rd, ri, rc}));
                // The page under the caller's stack is a guard, a region of
                // its own with no access, and the stack above it is memory:
                // what a runtime walks down from pthread_get_stackaddr_np to
                // find. (task, &address, &size, flavor, info, &count, &object)
                uint32_t low = 0, top = 0;
                bridge.guestStackBounds(probe.cpu().sp(), &low, &top);
                num("the main context's stack is the run", low == kCallStackBase && top == kGuestStackTop);
                const uint32_t ro = scratch + 0x13C8;
                auto region = [&](const char* what, uint32_t at) {
                    memory.write<uint32_t>(ra, at);
                    memory.write<uint32_t>(rs, 0);
                    memory.write<uint32_t>(rc, 8);
                    memory.write<uint32_t>(ri, 0xAAAAAAAAu);
                    memory.write<uint32_t>(ri + 4, 0xAAAAAAAAu);
                    const uint32_t kr = call("_vm_region", {1, ra, rs, 10, ri, rc, ro});
                    const uint32_t start = memory.read<uint32_t>(ra), size = memory.read<uint32_t>(rs);
                    printf("  %-34s  %u, %s, prot %u max %u, %s\n", what, kr,
                           start == low - 4096 && size == 4096 ? "the page under the stack"
                           : start >= low && start <= at && at - start < size
                               ? "a region of the stack" : "SOMETHING ELSE",
                           memory.read<uint32_t>(ri), memory.read<uint32_t>(ri + 4),
                           memory.isMapped(at) && memory.isWritable(at) ? "memory" : "not memory");
                };
                region("vm_region a page under the stack", low - 4096);
                region("vm_region a byte under the stack", low - 1);
                region("vm_region at the stack's low end", low);
                region("vm_region a page under its top", top - 4096);
            }
            // sqlite3_mprintf: printf with SQLite's own quoting conversions.
            {
                put(scratch + 0x1400, "%s='%q' %d %Q %Q %5.2f%%");
                put(scratch + 0x1440, "name");
                put(scratch + 0x1450, "it's");
                put(scratch + 0x1460, "x");
                double pi = 3.14159;
                uint64_t pb;
                memcpy(&pb, &pi, 8);
                const uint32_t made = call("_sqlite3_mprintf",
                                           {scratch + 0x1400, scratch + 0x1440, scratch + 0x1450, 42, 0,
                                            scratch + 0x1460, static_cast<uint32_t>(pb),
                                            static_cast<uint32_t>(pb >> 32)});
                say("sqlite3_mprintf", made ? reinterpret_cast<const char*>(memory.host(made)) : "(null)");
                call("_sqlite3_free", {made});
                put(scratch + 0x1400, "%w");
                put(scratch + 0x1440, "a\"b");
                call("_sqlite3_snprintf", {16, scratch + 0x1480, scratch + 0x1400, scratch + 0x1440});
                say("sqlite3_snprintf %w", reinterpret_cast<const char*>(memory.host(scratch + 0x1480)));
            }

            // Files: a link, a directory read into the caller's entry, a
            // temporary stream, and getattrlist re-laid at this width.
            char dir_t[] = "/tmp/ios32-survey-XXXXXX";
            const std::string dir = mkdtemp(dir_t) ? dir_t : "/tmp";
            const std::string file = dir + "/x.txt", link = dir + "/y";
            if (FILE* fh = fopen(file.c_str(), "wb")) {
                fwrite("hello, world", 1, 12, fh);
                fclose(fh);
            }
            struct timeval tv[2] = {{1234567890, 0}, {1234567890, 0}};
            utimes(file.c_str(), tv);
            put(scratch + 0x1400, "x.txt");
            put(scratch + 0x1500, link.c_str());
            num("symlink", call("_symlink", {scratch + 0x1400, scratch + 0x1500}));
            {
                char target[64] = {};
                readlink(link.c_str(), target, sizeof target - 1);
                say("...what it points at", target);
            }
            const uint32_t dh = call("_opendir", {put(scratch + 0x1600, dir.c_str())});
            // A DIR is memory the guest reads: dirfd is a macro in the SDK,
            // `((dirp)->__dd_fd)`, so the handle's first word is loaded
            // without a call and used as dirfd's answer would be.
            {
                const bool mapped = memory.isMapped(dh) &&
                                    memory.regionEnd(dh) >= static_cast<uint64_t>(dh) + 0x50;
                const uint32_t word = mapped ? memory.read<uint32_t>(dh) : ~0u;
                const uint32_t fd = call("_dirfd", {dh});
                printf("  %-34s  %s\n", "a DIR's first word is its dirfd",
                       mapped && word == fd && static_cast<int32_t>(fd) > 2 ? "yes" : "NO");
                // Where this process is, put back: the probes after this one
                // name files from where the run started.
                char was[PATH_MAX] = {};
                const bool have_was = getcwd(was, sizeof was) != nullptr;
                num("...which fchdir takes", call("_fchdir", {word}));
                if (have_was && chdir(was) != 0) printf("  could not go back to %s\n", was);
                const uint32_t other = call("_opendir", {scratch + 0x1600});
                const uint32_t other_fd = memory.isMapped(other) ? memory.read<uint32_t>(other) : ~0u;
                printf("  %-34s  %s\n", "a second DIR has its own",
                       other != dh && other_fd != word && static_cast<int32_t>(other_fd) > 2
                           ? "yes" : "NO");
                call("_closedir", {other});
                const uint32_t cell = call("___error", {});
                memory.write<int32_t>(cell, 0);
                const int32_t gone = static_cast<int32_t>(call("_fchdir", {other_fd}));
                printf("  %-34s  %u %d %d\n", "closed: first word, fchdir, errno",
                       memory.isMapped(other) ? memory.read<uint32_t>(other) : ~0u, gone,
                       memory.read<int32_t>(cell));
                const uint32_t again = call("_opendir", {scratch + 0x1600});
                num("...and its slot is taken again", again == other);
                call("_closedir", {again});
            }
            const uint32_t entry = scratch + 0x2000, result = scratch + 0x1700;
            std::vector<std::string> names;
            for (int i = 0; i < 8; ++i) {
                if (call("_readdir_r", {dh, entry, result}) != 0) break;
                if (!memory.read<uint32_t>(result)) break;
                names.push_back(str(entry + 21));
            }
            std::sort(names.begin(), names.end());
            std::string joined;
            for (const std::string& n : names) joined += " " + n;
            say("readdir_r", joined.empty() ? "(nothing)" : joined.substr(1));
            num("...ends with a null result", memory.read<uint32_t>(result));
            call("_closedir", {dh});
            const uint32_t tf = call("_tmpfile", {});
            num("tmpfile is a stream", tf >= LibcBridge::kFileHandleBase);
            call("_fclose", {tf});
            // The ends of the image's text and data, as libmacho answers them,
            // against the section records the header itself carries.
            {
                const uint32_t hdr = call("__dyld_get_image_header", {0});
                auto past = [&](const char* seg, const char* sect) -> uint32_t {
                    const uint32_t rec = call("_getsectbynamefromheader",
                                              {hdr, put(scratch + 0x1680, seg), put(scratch + 0x16a0, sect)});
                    return rec ? memory.read<uint32_t>(rec + 32) + memory.read<uint32_t>(rec + 36) : 0;
                };
                const uint32_t etext = call("_get_etext", {}), edata = call("_get_edata", {});
                const uint32_t end = call("_get_end", {});
                num("get_etext is past __TEXT,__text", etext && etext == past("__TEXT", "__text") ? 1 : 0);
                num("get_edata is past __DATA,__data", edata && edata == past("__DATA", "__data") ? 1 : 0);
                num("get_end is no lower than get_edata", end && end >= edata ? 1 : 0);
            }
            // A path through the guest's home of links, its `..` taken out as
            // text: the bundle's parent is the home, as on a device. And what
            // must be left alone: a path that climbs out, and one elsewhere.
            {
                auto fold = [](const char* p) {
                    std::string out;
                    return foldThroughHome("/t/h", p, &out) ? out : std::string("(as it is)");
                };
                printf("  %-34s  %s\n", "home fold: bundle/../Documents",
                       fold("/t/h/0/../Documents/record.db").c_str());
                printf("  %-34s  %s\n", "home fold: ./ and two ..",
                       fold("/t/h/0/./Data/../../Library/x").c_str());
                printf("  %-34s  %s\n", "home fold: out of the home",
                       fold("/t/h/0/../../x").c_str());
                printf("  %-34s  %s\n", "home fold: not the home",
                       fold("/t/hx/0/../Documents").c_str());
            }
            // A stream's descriptor, read the way fileno's macro reads it: the
            // short at 14 of the FILE, which here is the slot the handle is
            // the address of. A game sizes its files with fstat on that.
            {
                put(scratch + 0x1680, "rb");
                const uint32_t f1 = call("_fopen", {put(scratch + 0x1600, file.c_str()), scratch + 0x1680});
                const uint32_t f2 = call("_fopen", {scratch + 0x1600, scratch + 0x1680});
                auto in_slot = [&](uint32_t f) {
                    return static_cast<int16_t>(memory.read<uint16_t>(f + LibcBridge::kFileDescriptorAt));
                };
                num("two streams are a FILE apart", f2 - f1 == LibcBridge::kFileHandleStride ? 1 : 0);
                const int16_t fd = in_slot(f1);
                num("the FILE holds its descriptor",
                    fd > 2 && fd != in_slot(f2) && static_cast<uint32_t>(fd) == call("_fileno", {f1}) ? 1 : 0);
                const uint32_t st = scratch + 0x1a00;
                memset(memory.host(st), 0, 144);
                num("fstat of the FILE's descriptor", call("_fstat", {static_cast<uint32_t>(fd), st}));
                num("...is the file's size", memory.read<uint32_t>(st + 0x3c));
                num("stdout's FILE holds 1", in_slot(LibcBridge::kStdoutHandle));
                call("_fclose", {f1});
                num("a closed FILE holds none", in_slot(f1));
                const uint32_t f3 = call("_fopen", {scratch + 0x1600, scratch + 0x1680});
                num("...and is the next one opened", f3 == f1 ? 1 : 0);
                call("_fclose", {f2});
                call("_fclose", {f3});
            }
            // name, type and modification time; the file's total size.
            const uint32_t al = scratch + 0x1800, ab = scratch + 0x1900;
            memset(memory.host(al), 0, 24);
            memory.write<uint16_t>(al, ATTR_BIT_MAP_COUNT);
            memory.write<uint32_t>(al + 4, ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME);
            memory.write<uint32_t>(al + 16, ATTR_FILE_TOTALSIZE);
            num("getattrlist", call("_getattrlist", {put(scratch + 0x1600, file.c_str()), al, ab, 256, 0}));
            words("...length, name ref, type, mtime", ab, 6);
            num("...size", static_cast<uint32_t>(memory.read<uint64_t>(ab + 24)));
            say("...name", str(ab + 4 + memory.read<uint32_t>(ab + 4)));
            unlink(link.c_str());
            unlink(file.c_str());
            rmdir(dir.c_str());

            // ---- libc++'s strings, at both widths, through the generic
            //      reading of their methods.
            {
                const std::string C = "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE";
                const std::string CK = "__ZNKSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE";
                const std::string W = "__ZNSt3__112basic_stringIwNS_11char_traitsIwEENS_9allocatorIwEEE";
                const std::string WK = "__ZNKSt3__112basic_stringIwNS_11char_traitsIwEENS_9allocatorIwEEE";
                auto m = [&](const std::string& head, const char* tail,
                             std::initializer_list<uint32_t> regs) {
                    return call((head + tail).c_str(), regs);
                };
                const uint32_t s = scratch + 0x4000, t = scratch + 0x4400;
                // libc++'s own reading of the object, for what the probe prints.
                auto cstr = [&](uint32_t p) -> std::string {
                    const bool lng = memory.read<uint8_t>(p) & 1;
                    const uint32_t n = lng ? memory.read<uint32_t>(p + 4) : memory.read<uint8_t>(p) >> 1;
                    const uint32_t d = lng ? memory.read<uint32_t>(p + 8) : p + 1;
                    return std::string(reinterpret_cast<const char*>(memory.host(d)), n);
                };
                put(scratch + 0x4800, "hello");
                m(C, "6__initEPKcm", {s, scratch + 0x4800, 5});
                m(C, "6appendEmc", {s, 3, '!'});
                say("libc++ append(n, c)", cstr(s));
                m(C, "5eraseEmm", {s, 1, 2});
                say("...erase(1, 2)", cstr(s));
                num("...rfind('!')", m(CK, "5rfindEcm", {s, '!', 0xFFFFFFFFu}));
                put(scratch + 0x4800, "EL");
                m(C, "6insertEmPKcm", {s, 1, scratch + 0x4800, 2});
                put(scratch + 0x4800, "H");
                m(C, "7replaceEmmPKcm", {s, 0, 1, scratch + 0x4800, 1});
                say("...insert and replace", cstr(s));
                put(scratch + 0x4800, "HEL");
                num("...compare(0, 3, HEL, 3)", m(CK, "7compareEmmPKcm", {s, 0, 3, scratch + 0x4800, 3}));
                put(scratch + 0x4800, "HEX");
                num("...compare(0, 3, HEX)", m(CK, "7compareEmmPKc", {s, 0, 3, scratch + 0x4800}));
                put(scratch + 0x4800, "lo");
                num("...find(lo)", m(CK, "4findEPKcmm", {s, scratch + 0x4800, 0, 2}));
                const uint32_t at = m(C, "6insertENS_11__wrap_iterIPKcEEc", {s, s + 1, 'X'});
                say("...insert at an iterator", cstr(s));
                num("...which answers the new character", at == s + 1);
                const uint32_t size_before = static_cast<uint32_t>(cstr(s).size());
                // __grow_by keeps what it copies and leaves the size alone: the
                // caller sets it.
                m(C, "9__grow_byEmmmmmm", {s, 10, 20, size_before, size_before, 0, 0});
                num("...__grow_by makes it long", memory.read<uint8_t>(s) & 1);
                num("...with room for thirty", ((memory.read<uint32_t>(s) & ~1u) - 1) >= 30);
                say("...and the same characters", cstr(s));
                const uint32_t dst = scratch + 0x4900;
                memset(memory.host(dst), 0, 16);
                num("...copy(dst, 3, 1)", m(CK, "4copyEPcmm", {s, dst, 3, 1}));
                say("...copied", reinterpret_cast<const char*>(memory.host(dst)));
                put(scratch + 0x4800, "Hl");
                num("...find_first_of(Hl, 2)", m(CK, "13find_first_ofEPKcmm", {s, scratch + 0x4800, 2, 2}));
                m(C, "C1ERKS5_mmRKS4_", {t, s, 2, 3, 0});
                say("...a substring constructed", cstr(t));
                m(C, "6appendERKS5_mm", {t, s, 0, 1});
                say("...append(str, 0, 1)", cstr(t));
                // A null source is the guest's own fault, not the launcher's:
                // a guest handed its copy constructor one and the read
                // ended the process with SIGBUS.
                auto refused = [&](const std::string& sym, uint32_t r0, uint32_t r1) {
                    probe.cpu().r[0] = r0;
                    probe.cpu().r[1] = r1;
                    probe.cpu().sp() = scratch + 0xF000;
                    probe.cpu().lr() = 0;
                    std::string serr;
                    return !bridge.libc().call(sym, probe, bridge, &serr) &&
                           serr.find("is not guest memory") != std::string::npos;
                };
                num("...a copy of a null string is refused",
                    refused(C + "C1ERKS5_", scratch + 0x4a00, 0));
                num("...and so is a null this", refused(C + "6appendEPKc", 0, s));
                m(C, "D1Ev", {t});
                m(C, "D1Ev", {s});
                // wchar_t: four bytes a character, one of them in the short form.
                auto wstr = [&](uint32_t p) -> std::string {
                    const bool lng = memory.read<uint8_t>(p) & 1;
                    const uint32_t n = lng ? memory.read<uint32_t>(p + 4) : memory.read<uint8_t>(p) >> 1;
                    const uint32_t d = lng ? memory.read<uint32_t>(p + 8) : p + 4;
                    std::string out;
                    for (uint32_t i = 0; i < n; ++i) out.push_back(static_cast<char>(memory.read<uint32_t>(d + i * 4)));
                    return out;
                };
                const uint32_t wtext = scratch + 0x4A00;
                for (int i = 0; i < 4; ++i) memory.write<uint32_t>(wtext + i * 4, i < 3 ? 'a' + i : 0);
                m(W, "6__initEPKwm", {s, wtext, 1});
                num("wstring of one stays short", (memory.read<uint8_t>(s) & 1) == 0);
                m(W, "9push_backEw", {s, 'b'});
                num("...two make it long", memory.read<uint8_t>(s) & 1);
                m(W, "6appendEPKw", {s, wtext});
                say("...push_back and append", wstr(s));
                num("...find(c)", m(WK, "4findEwm", {s, 'c', 0}));
                num("...compare(abc) of ababc", m(WK, "7compareEPKw", {s, wtext}));
                m(W, "C1ERKS5_", {t, s});
                m(W, "6resizeEmw", {t, 7, 'z'});
                say("...a copy, resized", wstr(t));
                m(W, "aSERKS5_", {t, s});
                say("...assigned back", wstr(t));
                m(W, "D1Ev", {t});
                m(W, "D1Ev", {s});
                // Filled a character at a time: __grow_by doubles the room, so
                // it is moved a few times and not once for each.
                {
                    constexpr uint32_t kFilled = 70000;
                    m(W, "6__initEPKwm", {s, wtext, 1});
                    uint32_t moves = 0, at = 0;
                    const auto began = std::chrono::steady_clock::now();
                    for (uint32_t i = 1; i < kFilled; ++i) {
                        m(W, "9push_backEw", {s, 'a' + i % 26});
                        const uint32_t now = memory.read<uint32_t>(s + 8);
                        if ((memory.read<uint8_t>(s) & 1) && now != at) ++moves, at = now;
                    }
                    const double took = std::chrono::duration<double>(
                        std::chrono::steady_clock::now() - began).count();
                    const std::string all = wstr(s);
                    bool right = all.size() == kFilled && !memory.read<uint32_t>(at + kFilled * 4);
                    for (uint32_t i = 0; right && i < kFilled; ++i)
                        right = all[i] == static_cast<char>('a' + i % 26);
                    num("wstring of 70000 pushed", right);
                    num("...in few moves", moves < 20);
                    num("...in under five seconds", took < 5.0);
                    m(W, "D1Ev", {s});
                }
            }

            // ---- libstdc++'s strings, at both widths.
            {
                auto gnu = [&](uint32_t self) -> std::string {
                    const uint32_t d = memory.read<uint32_t>(self);
                    return std::string(reinterpret_cast<const char*>(memory.host(d)), memory.read<uint32_t>(d - 12));
                };
                const uint32_t s = scratch + 0x5000, t = scratch + 0x5010, alloc = scratch + 0x5020;
                put(scratch + 0x5100, "hello world");
                call("__ZNSsC1EPKcRKSaIcE", {s, scratch + 0x5100, alloc});
                put(scratch + 0x5100, "hel");
                num("libstdc++ find_first_not_of(hel)", call("__ZNKSs17find_first_not_ofEPKcmm", {s, scratch + 0x5100, 0, 3}));
                put(scratch + 0x5100, "dl");
                num("...find_last_not_of(dl)", call("__ZNKSs16find_last_not_ofEPKcmm", {s, scratch + 0x5100, 0xFFFFFFFFu, 2}));
                num("...find_last_not_of('d')", call("__ZNKSs16find_last_not_ofEcm", {s, 'd', 0xFFFFFFFFu}));
                put(scratch + 0x5100, "hello");
                call("__ZNSsC1EPKcRKSaIcE", {t, scratch + 0x5100, alloc});
                num("...compare(0, 5, hello)", call("__ZNKSs7compareEmmRKSs", {s, 0, 5, t}));
                call("__ZNSs14_M_replace_auxEmmmc", {s, 0, 1, 2, 'J'});
                say("..._M_replace_aux(0, 1, 2, J)", gnu(s));
                call("__ZNSs6appendERKSsmm", {s, s, 0, 2});
                call("__ZNSs6insertEmmc", {s, 0, 2, '-'});
                say("...append(self, 0, 2), insert(0, 2, -)", gnu(s));
                const uint32_t dst = scratch + 0x5200;
                memset(memory.host(dst), 0, 16);
                num("...copy(dst, 4, 2)", call("__ZNKSs4copyEPcmm", {s, dst, 4, 2}));
                say("...copied out", reinterpret_cast<const char*>(memory.host(dst)));
                const uint32_t built = call("__ZNSs12_S_constructEmcRKSaIcE", {3, 'x', alloc});
                say("..._S_construct(3, x)", built ? reinterpret_cast<const char*>(memory.host(built)) : "(null)");
                num("...capacity holds the size",
                    call("__ZNKSs8capacityEv", {s}) >= static_cast<uint32_t>(gnu(s).size()));
                // The wide one: four bytes a character behind the same header.
                const uint32_t w = scratch + 0x5030, wtext = scratch + 0x5300;
                for (int i = 0; i < 4; ++i) memory.write<uint32_t>(wtext + i * 4, "abca"[i]);
                call("__ZNSbIwSt11char_traitsIwESaIwEEC1EPKwmRKS1_", {w, wtext, 4, alloc});
                call("__ZNSbIwSt11char_traitsIwESaIwEE9push_backEw", {w, 'z'});
                call("__ZNSbIwSt11char_traitsIwESaIwEE7reserveEm", {w, 64});
                const uint32_t wd = memory.read<uint32_t>(w);
                std::string wide;
                for (uint32_t i = 0; i < memory.read<uint32_t>(wd - 12); ++i)
                    wide.push_back(static_cast<char>(memory.read<uint32_t>(wd + i * 4)));
                say("libstdc++ wstring(abca, 4), push_back(z)", wide);
                num("...reserve(64)", memory.read<uint32_t>(wd - 8) >= 64);
                num("...rfind(a)", call("__ZNKSbIwSt11char_traitsIwESaIwEE5rfindEwm", {w, 'a', 0xFFFFFFFFu}));
            }

            // ---- the C++ runtime's small parts
            {
                auto libcxx = [&](uint32_t p) -> std::string {
                    const bool lng = memory.read<uint8_t>(p) & 1;
                    const uint32_t n = lng ? memory.read<uint32_t>(p + 4) : memory.read<uint8_t>(p) >> 1;
                    const uint32_t d = lng ? memory.read<uint32_t>(p + 8) : p + 1;
                    return std::string(reinterpret_cast<const char*>(memory.host(d)), n);
                };
                const uint32_t out = scratch + 0x5600;
                call("__ZNSt3__19to_stringEi", {out, static_cast<uint32_t>(-42)});
                say("to_string(-42)", libcxx(out));
                double half = 3.5;
                uint64_t hb;
                memcpy(&hb, &half, 8);
                call("__ZNSt3__19to_stringEd", {out, static_cast<uint32_t>(hb), static_cast<uint32_t>(hb >> 32)});
                say("to_string(3.5)", libcxx(out));
                call("__ZNSt3__19to_stringEy", {out, 0xFFFFFFFFu, 1});
                say("to_string(2^33 - 1)", libcxx(out));
                // to_wstring: the same digits as a libc++ wstring, which is
                // short for one character and long from two -- four bytes a
                // character leave room for no more beside the size.
                {
                    auto wide = [&](uint32_t p) -> std::string {
                        const bool lng = memory.read<uint8_t>(p) & 1;
                        const uint32_t n = lng ? memory.read<uint32_t>(p + 4) : memory.read<uint8_t>(p) >> 1;
                        const uint32_t d = lng ? memory.read<uint32_t>(p + 8) : p + 4;
                        std::string t = lng ? "long " : "short ";
                        for (uint32_t i = 0; i < n; ++i) t += static_cast<char>(memory.read<uint32_t>(d + 4 * i));
                        return t + (memory.read<uint32_t>(d + 4 * n) ? " unterminated" : "");
                    };
                    const uint32_t wout = scratch + 0x5620;
                    num("to_wstring answers the caller's room",
                        call("__ZNSt3__110to_wstringEi", {wout, static_cast<uint32_t>(-1234)}) == wout);
                    say("to_wstring(-1234)", wide(wout));
                    call("__ZNSt3__110to_wstringEi", {wout, 7});
                    say("to_wstring(7)", wide(wout));
                    call("__ZNSt3__110to_wstringEy", {wout, 0xFFFFFFFFu, 1});
                    say("to_wstring(2^33 - 1)", wide(wout));
                }
                // libstdc++'s has_facet, for a guest that asks before it
                // takes: a bool, for each facet use_facet answers. A zero word
                // is the classic locale.
                {
                    const uint32_t loc = scratch + 0x5630;
                    memory.write<uint32_t>(loc, 0);
                    std::string has;
                    for (const char* f : {"St8messagesIcE", "St5ctypeIcE", "St5ctypeIwE", "St8numpunctIcE",
                                          "St8numpunctIwE", "St7collateIcE", "St7codecvtIwc11__mbstate_tE"})
                        has += std::to_string(
                            call(("__ZSt9has_facetI" + std::string(f) + "EbRKSt6locale").c_str(), {loc}));
                    say("has_facet, messages<char> first", has);
                }
                // basic_ios<wchar_t>::fill() with no argument, out of line: a
                // space the first time, remembered in the stream (_M_fill at
                // 116, _M_fill_init at 120), then whatever fill(c) set.
                {
                    const uint32_t wios = scratch + 0x5700;
                    memset(memory.host(wios), 0, 140);
                    const char* fill = "__ZNKSt9basic_iosIwSt11char_traitsIwEE4fillEv";
                    const uint32_t first = call(fill, {wios});
                    const uint32_t kept = memory.read<uint32_t>(wios + 116);
                    const uint32_t init = memory.read<uint8_t>(wios + 120);
                    const uint32_t was = call("__ZNSt9basic_iosIwSt11char_traitsIwEE4fillEw", {wios, 0x3042});
                    say("wide fill(): first, kept, init, fill(c), then",
                        std::to_string(first) + " " + std::to_string(kept) + " " + std::to_string(init) + " " +
                            std::to_string(was) + " " + std::to_string(call(fill, {wios})));
                    // The const readers out of line: rdbuf (124), rdstate
                    // (20) and what it says, with eofbit alone and then
                    // failbit too. operator void* is the stream while it has
                    // not failed.
                    const std::string ios = "__ZNKSt9basic_iosIwSt11char_traitsIwEE";
                    memory.write<uint32_t>(wios + 124, 0x1234560);
                    std::string reads;
                    for (uint32_t state : {0u, 2u, 6u}) {
                        memory.write<uint32_t>(wios + 20, state);
                        for (const char* m : {"7rdstateEv", "4goodEv", "3eofEv", "4failEv", "3badEv", "ntEv"})
                            reads += std::to_string(call((ios + m).c_str(), {wios}));
                        reads += call((ios + "cvPvEv").c_str(), {wios}) == wios ? "s" : "0";
                        reads += " ";
                    }
                    reads += std::to_string(call((ios + "5rdbufEv").c_str(), {wios}) == 0x1234560);
                    say("wide rdstate good eof fail bad ! void*, clear eof eof+fail, then rdbuf", reads);
                }
                put(scratch + 0x5640, "ab");
                put(scratch + 0x5680, "cd");
                const uint32_t rhs = scratch + 0x56C0;
                call("__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6__initEPKcm",
                     {rhs, scratch + 0x5680, 2});
                call("__ZNSt3__1plIcNS_11char_traitsIcEENS_9allocatorIcEEEENS_12basic_stringIT_T0_T1_EEPKS6_RKS9_",
                     {out, scratch + 0x5640, rhs});
                say("const char* + string", libcxx(out));
                put(scratch + 0x5680, "123abc");
                call("__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6__initEPKcm",
                     {rhs, scratch + 0x5680, 6});
                const uint32_t idx = scratch + 0x5700;
                num("stoll(123abc)",
                    call("__ZNSt3__15stollERKNS_12basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEEPmi",
                         {rhs, idx, 10}));
                num("...characters it took", memory.read<uint32_t>(idx));
                num("stoi(123abc, 16)",
                    call("__ZNSt3__14stoiERKNS_12basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEEPmi",
                         {rhs, idx, 16}));
                call("__ZNSt3__14stodERKNS_12basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEEPm",
                     {rhs, idx});
                num("stod(123abc) is 123.0 in r0:r1",
                    probe.cpu().r[0] == 0 && probe.cpu().r[1] == 0x405EC000u);
                const uint32_t t0 = scratch + 0x5710, t1 = scratch + 0x5718;
                call("__ZNSt3__16chrono12steady_clock3nowEv", {t0});
                call("__ZNSt3__16chrono12steady_clock3nowEv", {t1});
                num("steady_clock::now goes forward",
                    memory.read<uint64_t>(t1) >= memory.read<uint64_t>(t0) && memory.read<uint64_t>(t0) > 0);
                call("__ZNSt3__16chrono12system_clock3nowEv", {t0});
                const int64_t us = static_cast<int64_t>(memory.read<uint64_t>(t0));
                num("system_clock::now is microseconds since 1970", std::llabs(us / 1000000 - time(nullptr)) < 5);
                num("hardware_concurrency", call("__ZNSt3__16thread20hardware_concurrencyEv", {}));
                const uint32_t ints = scratch + 0x5740;
                const int32_t v[5] = {3, -1, 2, 9, -7};
                memcpy(memory.host(ints), v, sizeof v);
                call("__ZNSt3__16__sortIRNS_6__lessIiiEEPiEEvT0_S5_T_", {ints, ints + 20, 0});
                std::string sorted;
                for (int i = 0; i < 5; ++i) sorted += " " + std::to_string(static_cast<int32_t>(memory.read<uint32_t>(ints + i * 4)));
                say("std::sort of ints", sorted.substr(1));
                const uint32_t ulls = scratch + 0x5780;
                const uint64_t u[3] = {1ull << 40, 5, 1ull << 33};
                memcpy(memory.host(ulls), u, sizeof u);
                call("__ZNSt3__16__sortIRNS_6__lessIyyEEPyEEvT0_S5_T_", {ulls, ulls + 24, 0});
                num("...of unsigned long longs, in order",
                    memory.read<uint64_t>(ulls) == 5 && memory.read<uint64_t>(ulls + 8) == (1ull << 33) &&
                        memory.read<uint64_t>(ulls + 16) == (1ull << 40));
                // The fundamental type_infos: a vptr and the one-letter name.
                const uint32_t tj = bridge.cxxRuntimeSymbol("__ZTIj");
                say("typeinfo for unsigned int",
                    tj ? reinterpret_cast<const char*>(memory.host(memory.read<uint32_t>(tj + 4))) : "(none)");
                const uint32_t tbc = bridge.cxxRuntimeSymbol("__ZTISt8bad_cast");
                say("typeinfo for std::bad_cast",
                    tbc ? reinterpret_cast<const char*>(memory.host(memory.read<uint32_t>(tbc + 4))) : "(none)");
                // std::bad_cast built the way a throw builds it, and what() asked.
                const uint32_t bc = scratch + 0x57C0;
                call("__ZNSt8bad_castC1Ev", {bc});
                num("std::bad_cast's vptr is its vtable's", memory.read<uint32_t>(bc) ==
                    bridge.cxxRuntimeSymbol("__ZTVSt8bad_cast") + 8);
                const uint32_t what = call("__ZNKSt8bad_cast4whatEv", {bc});
                say("...what()", what && what != 0xDEADBEEFu ? reinterpret_cast<const char*>(memory.host(what)) : "(null)");
            }

            // ---- what a later crawl's apps called and were not answered.
            {
                const uint32_t w = scratch + 0x7000;
                // libgcc: leading zeros of a word, zero's being all of them,
                // and a 64-bit left shift across the halves.
                printf("  %-34s  %u %u %u %u\n", "__clzsi2 of 1, 0x10000, 1<<31, 0",
                       call("___clzsi2", {1}), call("___clzsi2", {0x10000}),
                       call("___clzsi2", {0x80000000u}), call("___clzsi2", {0}));
                call("___ashldi3", {1, 0, 40});
                const uint64_t up = probe.cpu().r[0] | (uint64_t(probe.cpu().r[1]) << 32);
                call("___ashldi3", {0x80000001u, 1, 1});
                printf("  %-34s  %llx %llx\n", "__ashldi3 by 40, and by 1", (unsigned long long)up,
                       (unsigned long long)(probe.cpu().r[0] | (uint64_t(probe.cpu().r[1]) << 32)));
                // Two that answer nothing: they have only to come back.
                call("_arc4random_stir", {});
                call("_sync", {});
                num("arc4random_stir and sync come back", 1);
                // sysconf: the tick times() counts in, the limits and versions
                // the library answers, a 32-bit device's own numbers, an option
                // Darwin has not (-1, errno left) and a name that is none
                // (-1, EINVAL).
                {
                    auto conf = [&](const char* what, std::initializer_list<uint32_t> names) {
                        printf("  %-34s ", what);
                        for (uint32_t n : names) printf(" %d", static_cast<int32_t>(call("_sysconf", {n})));
                        printf("\n");
                    };
                    num("sysconf(_SC_CLK_TCK)", call("_sysconf", {3}));
                    // ARG_MAX, STREAM_MAX, THREAD_STACK_MIN, then V6 and XBS5
                    // ILP32_OFF32, ILP32_OFFBIG, LP64_OFF64, LPBIG_OFFBIG.
                    conf("sysconf: the device's own", {1, 26, 93, 103, 104, 105, 106, 122, 123, 124, 125});
                    // CHILD_MAX, NGROUPS_MAX, VERSION, LINE_MAX, 2_VERSION,
                    // TZNAME_MAX, IOV_MAX, GETGR_R, GETPW_R, HOST_NAME,
                    // LOGIN_NAME, THREAD_KEYS_MAX, THREADS, ATEXIT_MAX, PASS_MAX.
                    conf("sysconf: the library's", {2, 4, 8, 15, 17, 27, 56, 70, 71, 72, 73, 86, 96, 107, 131});
                    // PAGESIZE, OPEN_MAX, NPROCESSORS_CONF and _ONLN, PHYS_PAGES.
                    conf("sysconf: the answers it had", {29, 5, 57, 58, 200});
                    const uint32_t cell = call("___error", {});
                    memory.write<int32_t>(cell, 0);
                    const uint32_t timers = call("_sysconf", {41});
                    const int after_option = memory.read<int32_t>(cell);
                    const uint32_t none = call("_sysconf", {0});
                    const int after_none = memory.read<int32_t>(cell);
                    memory.write<int32_t>(cell, 0);
                    const uint32_t past = call("_sysconf", {132});
                    printf("  %-34s  %d %d, %d %d, %d %d\n", "sysconf: no option, no name",
                           static_cast<int32_t>(timers), after_option, static_cast<int32_t>(none),
                           after_none, static_cast<int32_t>(past), memory.read<int32_t>(cell));
                }
                // sem_getvalue is ENOSYS (78) on Darwin and leaves the int.
                {
                    const uint32_t cell = call("___error", {});
                    memory.write<int32_t>(cell, 0);
                    memory.write<int32_t>(w, -7);
                    const uint32_t r = call("_sem_getvalue", {1, w});
                    printf("  %-34s  %d %d %d\n", "sem_getvalue: answer, errno, int",
                           static_cast<int32_t>(r), memory.read<int32_t>(cell), memory.read<int32_t>(w));
                }
                // putw: the int's four bytes as they lie, into the guest's file.
                {
                    char tmpl[] = "/tmp/ios32-survey-putw-XXXXXX";
                    const int tfd = mkstemp(tmpl);
                    if (tfd >= 0) close(tfd);
                    const uint32_t f = call("_fopen", {put(w + 0x40, tmpl), put(w + 0x80, "w")});
                    const uint32_t r = call("_putw", {0x64636261u, f});
                    call("_fclose", {f});
                    char got[8] = {};
                    if (FILE* back = fopen(tmpl, "rb")) {
                        fread(got, 1, sizeof got - 1, back);
                        fclose(back);
                    }
                    unlink(tmpl);
                    printf("  %-34s  %d %s\n", "putw of 0x64636261, and the file", static_cast<int32_t>(r), got);
                }
                // gzputs a C string, and gzgets it back a line at a time: to the
                // newline, or len - 1 bytes, then null at the end.
                {
                    char tmpl[] = "/tmp/ios32-survey-gz-XXXXXX";
                    const int tfd = mkstemp(tmpl);
                    if (tfd >= 0) close(tfd);
                    const uint32_t gw = call("_gzopen", {put(w + 0x40, tmpl), put(w + 0x80, "wb")});
                    const uint32_t n = call("_gzputs", {gw, put(w + 0xC0, "first line\nsecond\n")});
                    call("_gzclose", {gw});
                    const uint32_t gr = call("_gzopen", {put(w + 0x40, tmpl), put(w + 0x80, "rb")});
                    const uint32_t buf = w + 0x100;
                    auto line = [&](uint32_t len) {
                        const uint32_t got = call("_gzgets", {gr, buf, len});
                        if (!got) return std::string("(null)");
                        std::string t = got == buf ? str(buf) : std::string("(elsewhere)");
                        for (char& c : t)
                            if (c == '\n') c = '/';
                        return t;
                    };
                    const std::string l1 = line(64), l2 = line(4), l3 = line(64), l4 = line(64);
                    call("_gzclose", {gr});
                    unlink(tmpl);
                    printf("  %-34s  %d %s %s %s %s\n", "gzputs, then gzgets four times", static_cast<int32_t>(n),
                           l1.c_str(), l2.c_str(), l3.c_str(), l4.c_str());
                }
                // getwd is getcwd into a MAXPATHLEN buffer.
                {
                    const uint32_t wd = w + 0x400, cw = w + 0x800;
                    memset(memory.host(wd), 0, 0x800);
                    num("getwd answers its buffer", call("_getwd", {wd}) == wd);
                    call("_getcwd", {cw, 1024});
                    num("...with what getcwd says", str(wd) == str(cw) && str(wd)[0] == '/');
                }
                // fchdir, to the directory this is in already, so that nothing
                // after it finds itself somewhere else.
                {
                    const uint32_t fd = call("_open", {put(w + 0x40, "."), O_RDONLY, 0});
                    num("fchdir to an open directory", call("_fchdir", {fd}));
                    call("_close", {fd});
                    const uint32_t cell = call("___error", {});
                    memory.write<int32_t>(cell, 0);
                    const uint32_t r = call("_fchdir", {9999});
                    printf("  %-34s  %d %d\n", "fchdir of no descriptor, errno", static_cast<int32_t>(r),
                           memory.read<int32_t>(cell));
                }
                // removefile with no state, and the flags honoured as the
                // library honours them: a file goes; a directory asked for
                // without REMOVEFILE_RECURSIVE (1) is passed over, answered 0
                // and still there, which is what this libc does and not an
                // error; with the flag the whole tree goes; and a name that
                // is not there is ENOENT (2).
                {
                    char tmpl[] = "/tmp/ios32-survey-removefile-XXXXXX";
                    const bool made = mkdtemp(tmpl) != nullptr;
                    const std::string inner = std::string(tmpl) + "/inner";
                    const std::string loose = std::string(tmpl) + "/loose";
                    if (made) {
                        mkdir(inner.c_str(), 0700);
                        if (FILE* f = fopen((inner + "/file").c_str(), "w")) fclose(f);
                        if (FILE* f = fopen(loose.c_str(), "w")) fclose(f);
                    }
                    const uint32_t cell = call("___error", {});
                    struct stat st {};
                    const uint32_t one = call("_removefile", {put(w + 0x100, loose.c_str()), 0, 0});
                    printf("  %-34s  %d %d\n", "removefile of a file, and it is gone", static_cast<int32_t>(one),
                           made && stat(loose.c_str(), &st) != 0);
                    memory.write<int32_t>(cell, 0);
                    const uint32_t plain = call("_removefile", {put(w + 0x40, tmpl), 0, 0});
                    const int plain_errno = memory.read<int32_t>(cell);
                    const bool kept = made && stat(inner.c_str(), &st) == 0;
                    const uint32_t deep = call("_removefile", {w + 0x40, 0, 1});
                    const bool gone = stat(tmpl, &st) != 0;
                    printf("  %-34s  %d %d %d\n", "removefile of a full directory", static_cast<int32_t>(plain),
                           plain_errno, kept);
                    printf("  %-34s  %d %d\n", "...asked to recurse, and it is gone", static_cast<int32_t>(deep), gone);
                    memory.write<int32_t>(cell, 0);
                    const uint32_t again = call("_removefile", {w + 0x40, 0, 1});
                    printf("  %-34s  %d %d\n", "...and of nothing, errno", static_cast<int32_t>(again),
                           memory.read<int32_t>(cell));
                }
                // gethostent walks the host's table into the guest's hostent:
                // localhost is in every one, with an address as long as its
                // family's and reachable through the guest's own pointers.
                {
                    call("_sethostent", {0});
                    bool local = false, shaped = true, any = false;
                    for (int k = 0; k < 256; ++k) {
                        const uint32_t h = call("_gethostent", {});
                        if (!h || h == 0xDEADBEEFu) break;
                        any = true;
                        const int32_t family = memory.read<int32_t>(h + 8), length = memory.read<int32_t>(h + 12);
                        const uint32_t list = memory.read<uint32_t>(h + 16);
                        const uint32_t first = list ? memory.read<uint32_t>(list) : 0;
                        if (!((family == AF_INET && length == 4) || (family == AF_INET6 && length == 16)) ||
                            !first || !memory.read<uint32_t>(h + 4))
                            shaped = false;
                        // 127.0.0.1 as its four bytes lie, in network order.
                        if (str(memory.read<uint32_t>(h)) == "localhost" && family == AF_INET && first &&
                            memcmp(memory.host(first), "\x7f\0\0\1", 4) == 0)
                            local = true;
                    }
                    call("_endhostent", {});
                    num("gethostent reaches 127.0.0.1 localhost", local);
                    num("...every entry a whole hostent", any && shaped);
                }
                // collate<char>::hash on a facet whose do_hash slot holds
                // somebody else's function: that function is what is called,
                // with the facet. Here it is strlen, which measures the facet
                // -- the two bytes of its vptr before the first zero one --
                // where the classic do_hash of an empty range answers 0.
                {
                    const uint32_t mine = w + 0x200, table = w + 0x210;
                    for (uint32_t k = 0; k < 5; ++k)
                        memory.write<uint32_t>(table + 4 * k, loader.trapForSymbol("_strlen"));
                    memory.write<uint32_t>(mine, table);
                    memory.write<uint32_t>(mine + 4, 0);
                    num("collate::hash calls a derived do_hash",
                        call("__ZNKSt7collateIcE4hashEPKcS2_", {mine, w, w}));
                }
                // __gnu_cxx::free_list::_M_get: the size in the word below
                // the answer, in a block operator delete takes at that word.
                {
                    const uint32_t p = call("__ZN9__gnu_cxx9free_list6_M_getEm", {0, 100});
                    const bool ok = p && p != 0xDEADBEEFu;
                    printf("  %-34s  %u %d\n", "free_list::_M_get(100): word, room", ok ? memory.read<uint32_t>(p - 4) : 0,
                           ok && call("_malloc_size", {p - 4}) >= 104);
                    if (ok) call("__ZdlPv", {p - 4});
                }
            }

            // ---- libdispatch: the function forms, walltime, inactive queues,
            //      data sources, dispatch_data and dispatch_io.
            //
            // Through the ObjC bridge's own door, by a trap made for each name
            // whether or not this image imports it. Every guest function here
            // is the OSAtomicIncrement32 trap, which is the one routine this
            // harness can conjure whose effect can be read back: called with
            // a counter's address, it counts. On the FIFO and not on threads,
            // so that a drain is the whole of the wait.
            setenv("IOS32_DISPATCH_THREADS", "0", 1);
            {
                Interpreter warm(img, memory, loader);
                warm.cpu().sp() = scratch + 0xE000;
                StopReason wr = warm.call(loader.trapForSymbol("_pthread_self"), {}, 64);
                if (wr == StopReason::ImportTrap) bridge.dispatch(warm, warm.stopImport());
            }
            auto gcd = [&](const char* sym, std::initializer_list<uint32_t> regs,
                           std::initializer_list<uint32_t> stack = {}) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = scratch + 0xF000;
                uint32_t i = 0;
                for (uint32_t v : regs) probe.cpu().r[i++] = v;
                i = 0;
                for (uint32_t v : stack) memory.write<uint32_t>(scratch + 0xF000 + 4 * i++, v);
                probe.cpu().lr() = 0;
                // At the trap, as a guest's call arrives: a call that blocks
                // leaves the pc there, and one that returns moves it to lr.
                const uint32_t trap = loader.trapForSymbol(sym);
                probe.cpu().pc() = trap;
                const uint32_t idx = loader.importIndexForTrap(trap);
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %-34s  declined: %s\n", sym, br.error.c_str());
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto drain = [&] {
                for (int k = 0; k < 4; ++k) bridge.pumpThreads(false, true);
            };
            num("pthread_main_np on the main context", gcd("_pthread_main_np", {}));
            // libc++'s recursive_mutex, answered as the pthread mutex it is.
            const uint32_t mx = scratch + 0x5800;
            memset(memory.host(mx), 0, 64);
            gcd("__ZNSt3__115recursive_mutexC1Ev", {mx});
            gcd("__ZNSt3__115recursive_mutex4lockEv", {mx});
            gcd("__ZNSt3__115recursive_mutex4lockEv", {mx});
            num("recursive_mutex::try_lock while held by its owner",
                gcd("__ZNSt3__115recursive_mutex8try_lockEv", {mx}));
            for (int i = 0; i < 3; ++i) gcd("__ZNSt3__115recursive_mutex6unlockEv", {mx});
            const uint32_t cv = scratch + 0x5840;
            memset(memory.host(cv), 0, 64);
            gcd("__ZNSt3__118condition_variable10notify_allEv", {cv});
            num("condition_variable::notify_all with nobody waiting", 1);
            const uint32_t count_fn = loader.trapForSymbol("_OSAtomicIncrement32");
            const uint32_t counter = scratch + 0x400;
            memcpy(memory.host(scratch + 0x380), "survey", 7);
            const uint32_t q = gcd("_dispatch_queue_create", {scratch + 0x380, 0});

            // walltime: a given timespec plus the delta, exactly, and a null
            // one is now on the clock dispatch_time also reads.
            const uint32_t ts = scratch + 0x410;
            memory.write<uint32_t>(ts, 1234567890u);
            memory.write<uint32_t>(ts + 4, 5);
            uint64_t wt = gcd("_dispatch_walltime", {ts, 1000, 0});
            wt |= static_cast<uint64_t>(probe.cpu().r[1]) << 32;
            printf("  %-34s  %llu\n", "dispatch_walltime of a timespec", (unsigned long long)wt);
            uint64_t wn = gcd("_dispatch_walltime", {0, 0, 0});
            wn |= static_cast<uint64_t>(probe.cpu().r[1]) << 32;
            uint64_t tn = gcd("_dispatch_time", {0, 0, 0, 0});
            tn |= static_cast<uint64_t>(probe.cpu().r[1]) << 32;
            printf("  %-34s  %s\n", "dispatch_walltime of now",
                   (tn >= wn ? tn - wn : wn - tn) < 1000000000ull ? "dispatch_time's now"
                                                                 : "another clock");

            // The function forms: two asyncs, a group's, an after due now and
            // a three-way apply, each counting once per call.
            memory.write<uint32_t>(counter, 0);
            gcd("_dispatch_async_f", {q, counter, count_fn});
            gcd("_dispatch_barrier_async_f", {q, counter, count_fn});
            const uint32_t g = gcd("_dispatch_group_create", {});
            gcd("_dispatch_group_async_f", {g, q, counter, count_fn});
            num("group count while it is queued", memory.read<uint32_t>(g));
            gcd("_dispatch_after_f", {0, 0, q, counter}, {count_fn});
            num("counter before the drain", memory.read<uint32_t>(counter));
            drain();
            num("counter after the drain", memory.read<uint32_t>(counter));
            num("group count after it ran", memory.read<uint32_t>(g));
            gcd("_dispatch_apply_f", {3, q, counter, count_fn});
            num("counter after apply_f of 3", memory.read<uint32_t>(counter));
            gcd("_dispatch_sync_f", {q, counter, count_fn});
            num("counter after sync_f", memory.read<uint32_t>(counter));

            // Contexts, specifics, qos.
            gcd("_dispatch_set_context", {q, 0x1234});
            num("dispatch_get_context", gcd("_dispatch_get_context", {q}));
            gcd("_dispatch_queue_set_specific", {q, 0x77, 0x88, 0});
            num("dispatch_queue_get_specific", gcd("_dispatch_queue_get_specific", {q, 0x77}));
            num("...for a key never set", gcd("_dispatch_queue_get_specific", {q, 0x78}));
            num("dispatch_queue_get_qos_class", gcd("_dispatch_queue_get_qos_class", {q, 0}));

            // An inactive queue holds its work until dispatch_activate.
            const uint32_t attr = gcd("_dispatch_queue_attr_make_initially_inactive", {0});
            const uint32_t attr2 = gcd("_dispatch_queue_attr_make_with_qos_class", {attr, 0x19, 0});
            num("qos keeps the inactive attribute", attr2 == attr ? 1 : 0);
            const uint32_t iq = gcd("_dispatch_queue_create", {scratch + 0x380, attr2});
            memory.write<uint32_t>(counter, 0);
            gcd("_dispatch_async_f", {iq, counter, count_fn});
            drain();
            num("inactive queue ran", memory.read<uint32_t>(counter));
            gcd("_dispatch_activate", {iq});
            drain();
            num("...and after dispatch_activate", memory.read<uint32_t>(counter));

            // ---- CoreFoundation's collections, by plain pointer and by object.
            // A plain set holds the guest's own words: two of them here are
            // counter cells, so an applier that is the counting trap counts
            // each member once.
            {
                const uint32_t ca = scratch + 0x3000, cb = scratch + 0x3004;
                memory.write<uint32_t>(ca, 0);
                memory.write<uint32_t>(cb, 0);
                const uint32_t set = gcd("_CFSetCreateMutable", {0, 0, 0});
                gcd("_CFSetAddValue", {set, ca});
                gcd("_CFSetAddValue", {set, ca});
                gcd("_CFSetAddValue", {set, cb});
                num("plain CFSet count", gcd("_CFSetGetCount", {set}));
                num("...contains the second", gcd("_CFSetContainsValue", {set, cb}));
                num("...GetValue is the word", gcd("_CFSetGetValue", {set, ca}) == ca);
                gcd("_CFSetApplyFunction", {set, count_fn, 0});
                num("...applier visits each once",
                    memory.read<uint32_t>(ca) + memory.read<uint32_t>(cb));
                gcd("_CFSetRemoveValue", {set, ca});
                num("...after a remove", gcd("_CFSetGetCount", {set}));
                // Objects: two strings that are equal are one member.
                memcpy(memory.host(scratch + 0x3100), "same", 5);
                const uint32_t s1 = gcd("_CFStringCreateWithCString", {0, scratch + 0x3100, 0x08000100});
                const uint32_t s2 = gcd("_CFStringCreateWithCString", {0, scratch + 0x3100, 0x08000100});
                const uint32_t oset = gcd("_CFSetCreateMutable", {0, 0, scratch + 0x3200});
                gcd("_CFSetAddValue", {oset, s1});
                gcd("_CFSetAddValue", {oset, s2});
                num("CFType set of two equal strings", gcd("_CFSetGetCount", {oset}));
                // A plain array keeps words through append and get, sorts by a
                // guest comparator, and answers first-index and contains.
                const uint32_t arr = gcd("_CFArrayCreateMutable", {0, 0, 0});
                for (uint32_t v : {30u, 10u, 20u}) gcd("_CFArrayAppendValue", {arr, v});
                num("plain CFArray keeps a word", gcd("_CFArrayGetValueAtIndex", {arr, 1}));
                num("...first index of 20", gcd("_CFArrayGetFirstIndexOfValue", {arr, 0, 3, 20}));
                num("...contains 40", gcd("_CFArrayContainsValue", {arr, 0, 3, 40}));
                gcd("_CFArrayInsertValueAtIndex", {arr, 0, 5});
                gcd("_CFArraySetValueAtIndex", {arr, 3, 25});
                std::string order;
                for (uint32_t i = 0; i < 4; ++i)
                    order += " " + std::to_string(gcd("_CFArrayGetValueAtIndex", {arr, i}));
                printf("  %-34s %s\n", "...after insert and set", order.c_str());
                // Sorted by a guest comparator: strcmp's trap compares the two
                // words it is handed as C strings, which is what these are.
                const uint32_t words3 = gcd("_CFArrayCreateMutable", {0, 0, 0});
                const char* fruit[] = {"pear", "apple", "fig"};
                for (int i = 0; i < 3; ++i) {
                    const uint32_t at = scratch + 0x3300 + static_cast<uint32_t>(i) * 16;
                    memcpy(memory.host(at), fruit[i], strlen(fruit[i]) + 1);
                    gcd("_CFArrayAppendValue", {words3, at});
                }
                const uint32_t by = loader.trapForSymbol("_strcmp");
                gcd("_CFArraySortValues", {words3, 0, 3, by}, {0});
                std::string sorted;
                for (uint32_t i = 0; i < 3; ++i)
                    sorted += " " + std::string(reinterpret_cast<const char*>(
                                        memory.host(gcd("_CFArrayGetValueAtIndex", {words3, i}))));
                printf("  %-34s %s\n", "CFArraySortValues by strcmp", sorted.c_str());
                memcpy(memory.host(scratch + 0x3400), "fig", 4);
                num("CFArrayBSearchValues for fig",
                    gcd("_CFArrayBSearchValues", {words3, 0, 3, scratch + 0x3400}, {by, 0}));
                memcpy(memory.host(scratch + 0x3400), "zucchini", 9);
                num("...for something after them all",
                    gcd("_CFArrayBSearchValues", {words3, 0, 3, scratch + 0x3400}, {by, 0}));
            }

            // ---- the rest of CoreFoundation's plain calls
            {
                auto cfstr = [&](uint32_t at, const char* s) {
                    memcpy(memory.host(at), s, strlen(s) + 1);
                    return gcd("_CFStringCreateWithCString", {0, at, 0x08000100});
                };
                const uint32_t ca = scratch + 0x3000;
                const uint32_t bag = gcd("_CFBagCreateMutable", {0, 0, 0});
                gcd("_CFBagAddValue", {bag, ca});
                gcd("_CFBagAddValue", {bag, ca});
                num("CFBag counts a member twice", gcd("_CFBagGetCountOfValue", {bag, ca}));
                // Every member as often as it is in the bag: into the guest's
                // array, and through its function -- the counting trap, whose
                // argument is the member, a counter cell here.
                {
                    const uint32_t cb2 = ca + 4;
                    memory.write<uint32_t>(ca, 0);
                    memory.write<uint32_t>(cb2, 0);
                    gcd("_CFBagAddValue", {bag, cb2});
                    const uint32_t vals = scratch + 0x3840;
                    memset(memory.host(vals), 0, 16);
                    gcd("_CFBagGetValues", {bag, vals});
                    uint32_t twice = 0, once = 0;
                    for (uint32_t i = 0; i < 4; ++i) {
                        const uint32_t v = memory.read<uint32_t>(vals + 4 * i);
                        twice += v == ca;
                        once += v == cb2;
                    }
                    printf("  %-34s  %u %u\n", "CFBagGetValues: the twice, the once", twice, once);
                    gcd("_CFBagApplyFunction", {bag, count_fn, 0});
                    printf("  %-34s  %u %u\n", "CFBagApplyFunction visits", memory.read<uint32_t>(ca),
                           memory.read<uint32_t>(cb2));
                }
                // An allocator the guest makes is one that allocates guest memory.
                {
                    const uint32_t al = gcd("_CFAllocatorCreate", {0, scratch + 0x3880});
                    const uint32_t blk = gcd("_CFAllocatorAllocate", {al, 64, 0});
                    num("CFAllocatorCreate answers an allocator", al && bridge.objectFor(al) != nullptr);
                    num("...whose memory is the guest's", blk && memory.isWritable(blk) && memory.isWritable(blk + 63));
                    gcd("_CFAllocatorDeallocate", {al, blk});
                    gcd("_CFRelease", {al});
                }
                // A timer's context comes back with the guest's info in it.
                // CFRunLoopTimerCreate(allocator, fire, interval, flags, order,
                // callout, context), each double two words; never scheduled.
                {
                    const uint32_t tctx = scratch + 0x38C0, back = scratch + 0x3900;
                    const uint32_t ctx_words[5] = {0, 0x5157, 0, 0, 0};
                    memcpy(memory.host(tctx), ctx_words, sizeof ctx_words);
                    const double fire = 1e10;
                    uint64_t bits;
                    memcpy(&bits, &fire, 8);
                    const uint32_t t = gcd("_CFRunLoopTimerCreate",
                                           {0, static_cast<uint32_t>(bits), static_cast<uint32_t>(bits >> 32), 0},
                                           {0, 0, 0, count_fn, tctx});
                    memset(memory.host(back), 0xEE, 20);
                    gcd("_CFRunLoopTimerGetContext", {t, back});
                    printf("  %-34s  %u %#x %u\n", "CFRunLoopTimerGetContext: v, info, rest",
                           memory.read<uint32_t>(back), memory.read<uint32_t>(back + 4),
                           memory.read<uint32_t>(back + 8) | memory.read<uint32_t>(back + 12) |
                               memory.read<uint32_t>(back + 16));
                }
                const uint32_t hay = cfstr(scratch + 0x3700, "abc def");
                const uint32_t ws = gcd("_CFCharacterSetGetPredefined", {2});  // whitespace
                const uint32_t found = scratch + 0x3740;
                num("CFStringFindCharacterFromSet",
                    gcd("_CFStringFindCharacterFromSet", {hay, ws, 0, 7}, {0, found}));
                words("...the range it found", found, 2);
                const uint32_t nf = gcd("_CFNumberFormatterCreate", {0, 0, 1});
                const uint32_t digits = cfstr(scratch + 0x3780, "12345");
                const uint32_t value = scratch + 0x37C0;
                memory.write<uint32_t>(value, 0);
                num("CFNumberFormatterGetValueFromString",
                    gcd("_CFNumberFormatterGetValueFromString", {nf, digits, 0, 14}, {value}));
                num("...as a CFIndex", memory.read<uint32_t>(value));
                const char* bytes = "abc";
                memcpy(memory.host(scratch + 0x3800), bytes, 3);
                using HashFn = CFHashCode (*)(const uint8_t*, CFIndex);
                const auto host_hash = (HashFn)dlsym(RTLD_DEFAULT, "CFHashBytes");
                num("CFHashBytes is CoreFoundation's",
                    host_hash && gcd("_CFHashBytes", {scratch + 0x3800, 3}) ==
                                     static_cast<uint32_t>(host_hash((const uint8_t*)bytes, 3)));
                const uint32_t block = gcd("_CFAllocatorAllocate", {0, 64, 0});
                memcpy(memory.host(block), "kept", 5);
                const uint32_t grown = gcd("_CFAllocatorReallocate", {0, block, 4096, 0});
                printf("  %-34s  %s\n", "CFAllocatorReallocate keeps the bytes",
                       grown ? reinterpret_cast<const char*>(memory.host(grown)) : "(null)");
                gcd("_CFAllocatorDeallocate", {0, grown});
                const uint32_t encs = gcd("_CFStringGetListOfAvailableEncodings", {});
                uint32_t n_enc = 0;
                while (encs && memory.read<uint32_t>(encs + n_enc * 4) != kCFStringEncodingInvalidId &&
                       n_enc < 1000)
                    ++n_enc;
                num("available encodings, as many as the host's", n_enc == [] {
                    const CFStringEncoding* h = CFStringGetListOfAvailableEncodings();
                    uint32_t k = 0;
                    while (h[k] != kCFStringEncodingInvalidId) ++k;
                    return k;
                }());
                // 2009-02-13 23:31:30.0 by value: year, then month, day, hour,
                // minute as bytes, then the seconds as a double.
                double secs = 30.0;
                uint64_t sb;
                memcpy(&sb, &secs, 8);
                const uint32_t packed = 2u | (13u << 8) | (23u << 16) | (31u << 24);
                num("CFGregorianDateIsValid",
                    gcd("_CFGregorianDateIsValid",
                        {2009, packed, static_cast<uint32_t>(sb), static_cast<uint32_t>(sb >> 32)},
                        {0x00FFFFFF}));
                num("...of a thirteenth month",
                    gcd("_CFGregorianDateIsValid",
                        {2009, packed + 11, static_cast<uint32_t>(sb), static_cast<uint32_t>(sb >> 32)},
                        {0x00FFFFFF}));
                const uint32_t cal = gcd("_CFCalendarCreateWithIdentifier",
                                         {0, cfstr(scratch + 0x3840, "gregorian")});
                gcd("_CFCalendarSetTimeZone", {cal, gcd("_CFTimeZoneCreateWithTimeIntervalFromGMT", {0, 0, 0})});
                memcpy(memory.host(scratch + 0x3880), "yMd", 4);
                const uint32_t ymd = scratch + 0x38C0;
                num("CFCalendarDecomposeAbsoluteTime",
                    gcd("_CFCalendarDecomposeAbsoluteTime", {cal, 0, 0, scratch + 0x3880},
                        {ymd, ymd + 4, ymd + 8}));
                words("...the CF epoch as y M d", ymd, 3);
                // A local-center notification, heard by a callback that is
                // dispatch_set_context's trap: it keeps the observer token it
                // is handed second against the center it is handed first.
                const uint32_t center = gcd("_CFNotificationCenterGetLocalCenter", {});
                const uint32_t note = cfstr(scratch + 0x3900, "ios32.survey");
                const uint32_t keep = loader.trapForSymbol("_dispatch_set_context");
                gcd("_CFNotificationCenterAddObserver", {center, 0x5151, keep, note}, {0, 4});
                gcd("_CFNotificationCenterPostNotification", {center, note, 0, 0}, {1});
                num("CFNotificationCenterPostNotification reached the observer",
                    gcd("_dispatch_get_context", {center}) == 0x5151);
                const char* plist =
                    "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\">"
                    "<dict><key>k</key><string>v</string></dict></plist>";
                memcpy(memory.host(scratch + 0x3A00), plist, strlen(plist));
                const uint32_t rs = gcd("_CFReadStreamCreateWithBytesNoCopy",
                                        {0, scratch + 0x3A00, static_cast<uint32_t>(strlen(plist)), 0});
                gcd("_CFReadStreamOpen", {rs});
                const uint32_t fmt = scratch + 0x3980;
                const uint32_t pl = gcd("_CFPropertyListCreateFromStream",
                                        {0, rs, static_cast<uint32_t>(strlen(plist)), 0},
                                        {fmt, 0});
                num("CFPropertyListCreateFromStream, keys", gcd("_CFDictionaryGetCount", {pl}));
                num("...in the XML format", memory.read<uint32_t>(fmt));
                // A stream that was made reads: these are the calls the refusal
                // for streams that were never made used to answer by name.
                memcpy(memory.host(scratch + 0x3B00), "hello", 5);
                const uint32_t ms = gcd("_CFReadStreamCreateWithBytesNoCopy",
                                        {0, scratch + 0x3B00, 5, 0});
                num("CFReadStreamOpen of a memory stream", gcd("_CFReadStreamOpen", {ms}));
                num("...CFReadStreamRead", gcd("_CFReadStreamRead", {ms, scratch + 0x3B40, 16}));
                memory.write<uint8_t>(scratch + 0x3B45, 0);
                printf("  %-34s  %s\n", "...what it read",
                       reinterpret_cast<const char*>(memory.host(scratch + 0x3B40)));
                gcd("_CFReadStreamRead", {ms, scratch + 0x3B40, 16});
                num("...at its end, the status", gcd("_CFReadStreamGetStatus", {ms}));
                num("CFReadStreamOpen of a stream never made", gcd("_CFReadStreamOpen", {0}));
                // An HTTP request parsed as a server reads one, and a response
                // built and serialised as a server writes one.
                auto textOf = [&](uint32_t h) {
                    char buf[256] = "(null)";
                    if (h && h != 0xDEADBEEFu) {
                        CFTypeRef o = (CFTypeRef)bridge.objectFor(h);
                        if (CFGetTypeID(o) == CFURLGetTypeID()) o = CFURLGetString((CFURLRef)o);
                        if (CFGetTypeID(o) == CFDataGetTypeID()) {
                            const CFIndex n = std::min<CFIndex>(CFDataGetLength((CFDataRef)o), 255);
                            memcpy(buf, CFDataGetBytePtr((CFDataRef)o), static_cast<size_t>(n));
                            buf[n] = 0;
                        } else {
                            CFStringGetCString((CFStringRef)o, buf, sizeof buf, kCFStringEncodingUTF8);
                        }
                    }
                    std::string s = buf;
                    for (char& ch : s)
                        if (ch == '\r' || ch == '\n') ch = '|';
                    return s;
                };
                const uint32_t req = gcd("_CFHTTPMessageCreateEmpty", {0, 1});
                const char* wire = "GET /index.html HTTP/1.1\r\nHost: x\r\n\r\n";
                memcpy(memory.host(scratch + 0x3C00), wire, strlen(wire));
                num("CFHTTPMessageAppendBytes",
                    gcd("_CFHTTPMessageAppendBytes", {req, scratch + 0x3C00, static_cast<uint32_t>(strlen(wire))}));
                num("...IsHeaderComplete", gcd("_CFHTTPMessageIsHeaderComplete", {req}));
                printf("  %-34s  %s %s\n", "...method and URL",
                       textOf(gcd("_CFHTTPMessageCopyRequestMethod", {req})).c_str(),
                       textOf(gcd("_CFHTTPMessageCopyRequestURL", {req})).c_str());
                const uint32_t res = gcd("_CFHTTPMessageCreateResponse",
                                         {0, 200, 0, cfstr(scratch + 0x3C80, "HTTP/1.1")});
                memcpy(memory.host(scratch + 0x3CC0), "hi", 2);
                const uint32_t body = gcd("_CFDataCreate", {0, scratch + 0x3CC0, 2});
                gcd("_CFHTTPMessageSetBody", {res, body});
                gcd("_CFHTTPMessageSetHeaderFieldValue",
                    {res, cfstr(scratch + 0x3D00, "Content-Length"), cfstr(scratch + 0x3D40, "2")});
                num("CFHTTPMessageGetResponseStatusCode", gcd("_CFHTTPMessageGetResponseStatusCode", {res}));
                printf("  %-34s  %s\n", "...serialised",
                       textOf(gcd("_CFHTTPMessageCopySerializedMessage", {res})).c_str());
                // A name resolved through the host's resolver.
                const uint32_t host = gcd("_CFHostCreateWithName", {0, cfstr(scratch + 0x3D80, "localhost")});
                const uint32_t herr = scratch + 0x3DC0;
                num("CFHostStartInfoResolution of localhost",
                    gcd("_CFHostStartInfoResolution", {host, 0, herr}));
                const uint32_t got = gcd("_CFHostGetAddressing", {host, scratch + 0x3DD0});
                num("...addresses", got ? gcd("_CFArrayGetCount", {got}) > 0 : 0);
                num("...resolved", memory.read<uint8_t>(scratch + 0x3DD0));
            }

            // ---- CGFunction, SecureTransport and vImage, whose callbacks or
            //      buffers are the guest's.
            {
                const uint32_t keep = loader.trapForSymbol("_dispatch_set_context");
                // A one-in, four-out function whose evaluator keeps the input
                // pointer it was handed against its info; drawn as an axial
                // shading, which is what asks a function for its values.
                const uint32_t dom = scratch + 0x5400, cb = scratch + 0x5440;
                const float d01[2] = {0.0f, 1.0f};
                memcpy(memory.host(dom), d01, 8);
                memory.write<uint32_t>(cb, 0);
                memory.write<uint32_t>(cb + 4, keep);
                memory.write<uint32_t>(cb + 8, 0);
                const uint32_t fn = gcd("_CGFunctionCreate", {0x7171, 1, dom, 4}, {0, cb});
                num("CGFunctionCreate", fn != 0 && fn != 0xDEADBEEFu);
                if (fn && fn != 0xDEADBEEFu) {
                    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
                    CGContextRef ctx = CGBitmapContextCreate(nullptr, 8, 1, 8, 32, rgb,
                                                             kCGImageAlphaPremultipliedLast);
                    CGShadingRef sh = CGShadingCreateAxial(rgb, CGPointMake(0, 0), CGPointMake(8, 0),
                                                           (CGFunctionRef)bridge.objectFor(fn), false, false);
                    CGContextDrawShading(ctx, sh);
                    const uint32_t in = gcd("_dispatch_get_context", {0x7171});
                    float last = -1;
                    if (in) memcpy(&last, memory.host(in), 4);
                    num("...its evaluator was given the guest's input", in != 0 && last >= 0.0f && last <= 1.0f);
                    CGShadingRelease(sh);
                    CGContextRelease(ctx);
                    CGColorSpaceRelease(rgb);
                }
                // SecureTransport's I/O: the write function is handed the
                // ClientHello and keeps where it was against the connection.
                const uint32_t ssl = gcd("_SSLCreateContext", {0, 1, 0});
                num("SSLSetIOFuncs", gcd("_SSLSetIOFuncs", {ssl, keep, keep}));
                num("SSLSetConnection", gcd("_SSLSetConnection", {ssl, 0x4321}));
                gcd("_SSLGetConnection", {ssl, scratch + 0x5480});
                num("...SSLGetConnection gives it back", memory.read<uint32_t>(scratch + 0x5480) == 0x4321);
                const uint32_t hs = gcd("_SSLHandshake", {ssl});
                num("...SSLHandshake fails rather than hangs", hs != 0 && hs != 0xDEADBEEFu);
                num("...after writing through the guest's function",
                    gcd("_dispatch_get_context", {0x4321}) != 0);
                // vImage over the guest's own pixels: a box of three across.
                const uint32_t px = scratch + 0x5500, outp = scratch + 0x5520;
                const uint8_t pixels[12] = {0, 0, 0, 0, 30, 30, 30, 30, 60, 60, 60, 60};
                memcpy(memory.host(px), pixels, 12);
                memset(memory.host(outp), 0, 12);
                auto buffer = [&](uint32_t at, uint32_t data) {
                    memory.write<uint32_t>(at, data);
                    memory.write<uint32_t>(at + 4, 1);
                    memory.write<uint32_t>(at + 8, 3);
                    memory.write<uint32_t>(at + 12, 12);
                };
                buffer(scratch + 0x5540, px);
                buffer(scratch + 0x5560, outp);
                num("vImageBoxConvolve_ARGB8888",
                    gcd("_vImageBoxConvolve_ARGB8888", {scratch + 0x5540, scratch + 0x5560, 0, 0},
                        {0, 1, 3, 0, 8 /* kvImageEdgeExtend */}));
                printf("  %-34s  %u %u %u\n", "...the averages", memory.read<uint8_t>(outp),
                       memory.read<uint8_t>(outp + 4), memory.read<uint8_t>(outp + 8));
                const uint32_t mat = scratch + 0x5580;
                for (int i = 0; i < 16; ++i) memory.write<uint16_t>(mat + i * 2, i % 5 == 0 ? 2 : 0);
                num("vImageMatrixMultiply_ARGB8888",
                    gcd("_vImageMatrixMultiply_ARGB8888", {scratch + 0x5540, scratch + 0x5560, mat, 1},
                        {0, 0, 0}));
                printf("  %-34s  %u %u %u\n", "...doubled", memory.read<uint8_t>(outp),
                       memory.read<uint8_t>(outp + 4), memory.read<uint8_t>(outp + 8));
            }

            // ---- CoreFoundation callouts that are guest functions. The
            // callout is dispatch_set_context's trap, which keeps the second
            // word it is handed against the first -- the timer and its info,
            // the observer and the activity, the descriptor and what is ready
            // -- so dispatch_get_context reads back what the callout was given.
            {
                const uint32_t keep = loader.trapForSymbol("_dispatch_set_context");
                memcpy(memory.host(scratch + 0x3500), "kCFRunLoopDefaultMode", 22);
                const uint32_t mode = gcd("_CFStringCreateWithCString",
                                          {0, scratch + 0x3500, 0x08000100});
                const uint32_t rl = gcd("_CFRunLoopGetCurrent", {});
                const uint32_t tctx = scratch + 0x3600;
                memset(memory.host(tctx), 0, 20);
                memory.write<uint32_t>(tctx + 4, 0xC0FFEE);
                const double now = CFAbsoluteTimeGetCurrent();
                uint64_t bits;
                memcpy(&bits, &now, 8);
                // (allocator, fire date, interval, flags, order, callout,
                // context): the date in r1:r2 and the interval across r3 and
                // the first stack word.
                const uint32_t timer = gcd("_CFRunLoopTimerCreate",
                                           {0, static_cast<uint32_t>(bits),
                                            static_cast<uint32_t>(bits >> 32), 0},
                                           {0, 0, 0, keep, tctx});
                gcd("_CFRunLoopAddTimer", {rl, timer, mode});
                const uint32_t octx = scratch + 0x3640;
                memset(memory.host(octx), 0, 20);
                const uint32_t observer = gcd("_CFRunLoopObserverCreate",
                                              {0, 0x0FFFFFFF, 1, 0}, {keep, octx});
                gcd("_CFRunLoopAddObserver", {rl, observer, mode});
                const uint32_t fds = scratch + 0x3680;
                call("_pipe", {fds});
                const uint32_t rfd = memory.read<uint32_t>(fds), wfd = memory.read<uint32_t>(fds + 4);
                const uint32_t fdref = gcd("_CFFileDescriptorCreate", {0, rfd, 0, keep}, {octx});
                if (fdref && fdref != 0xDEADBEEFu) {
                    gcd("_CFFileDescriptorEnableCallBacks", {fdref, 1});
                    const uint32_t fsrc =
                        gcd("_CFFileDescriptorCreateRunLoopSource", {0, fdref, 0});
                    gcd("_CFRunLoopAddSource", {rl, fsrc, mode});
                }
                write(static_cast<int>(wfd), "x", 1);
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
                num("CFRunLoopTimer's callout had its info",
                    gcd("_dispatch_get_context", {timer}) == 0xC0FFEE);
                num("CFRunLoopObserver's callout had an activity",
                    gcd("_dispatch_get_context", {observer}) != 0);
                num("CFFileDescriptor's callout, ready to read",
                    gcd("_dispatch_get_context", {fdref}));
                gcd("_CFRunLoopTimerInvalidate", {timer});
                gcd("_CFRunLoopObserverInvalidate", {observer});
                if (fdref && fdref != 0xDEADBEEFu) gcd("_CFFileDescriptorInvalidate", {fdref});
                // A pipe is no socket on Darwin, and send says so: ENOTSOCK
                // (38), not the EBADF (9) of a descriptor that is not open.
                {
                    const uint32_t cell = call("___error", {});
                    memory.write<int32_t>(cell, 0);
                    const uint32_t sent = call("_send", {wfd, fds, 1, 0x80});
                    num("send on a pipe fails with ENOTSOCK (38)",
                        sent == 0xFFFFFFFFu ? memory.read<int32_t>(cell) : -1);
                }
                call("_close", {rfd});
                call("_close", {wfd});
            }

            // A DATA_ADD source: what was merged, coalesced into one firing,
            // and nothing while it is suspended. The handler is a literal whose
            // invoke is the counting trap, so it counts its own runs in its
            // first word.
            const uint32_t add_type = scratch + 0x440;
            bridge.noteDispatchVariable("__dispatch_source_type_data_add", add_type);
            const uint32_t src = gcd("_dispatch_source_create", {add_type, 0, 0, q});
            const uint32_t handler = scratch + 0x480;
            memset(memory.host(handler), 0, 32);
            memory.write<uint32_t>(handler + 12, count_fn);
            gcd("_dispatch_source_set_event_handler", {src, handler});
            gcd("_dispatch_source_merge_data", {src, 3});
            drain();
            num("data source runs while suspended", memory.read<uint32_t>(handler));
            gcd("_dispatch_resume", {src});
            drain();
            num("...after the resume", memory.read<uint32_t>(handler));
            num("...with get_data", gcd("_dispatch_source_get_data", {src}));
            gcd("_dispatch_source_merge_data", {src, 2});
            gcd("_dispatch_source_merge_data", {src, 5});
            drain();
            num("two merges, runs", memory.read<uint32_t>(handler));
            num("...with get_data", gcd("_dispatch_source_get_data", {src}));
            gcd("_dispatch_source_merge_data", {src, 0});
            drain();
            num("a merge of nothing, runs", memory.read<uint32_t>(handler));
            num("testcancel before", gcd("_dispatch_source_testcancel", {src}));
            gcd("_dispatch_source_cancel", {src});
            num("testcancel after", gcd("_dispatch_source_testcancel", {src}));

            // The handler set by function: the counting trap again, which is
            // handed the source's context and so counts in whichever cell the
            // context names when the source fires -- the first set after the
            // handler was, the second between two firings. A null function
            // takes the handler away.
            {
                const uint32_t fsrc = gcd("_dispatch_source_create", {add_type, 0, 0, q});
                const uint32_t c1 = scratch + 0x4c0, c2 = scratch + 0x4c4;
                memory.write<uint32_t>(c1, 0);
                memory.write<uint32_t>(c2, 0);
                gcd("_dispatch_source_set_event_handler_f", {fsrc, count_fn});
                gcd("_dispatch_set_context", {fsrc, c1});
                gcd("_dispatch_resume", {fsrc});
                gcd("_dispatch_source_merge_data", {fsrc, 1});
                drain();
                gcd("_dispatch_source_merge_data", {fsrc, 1});
                drain();
                gcd("_dispatch_set_context", {fsrc, c2});
                gcd("_dispatch_source_merge_data", {fsrc, 4});
                drain();
                printf("  %-34s  %u %u %u\n", "event_handler_f: cells, get_data", memory.read<uint32_t>(c1),
                       memory.read<uint32_t>(c2), gcd("_dispatch_source_get_data", {fsrc}));
                gcd("_dispatch_source_set_event_handler_f", {fsrc, 0});
                gcd("_dispatch_source_merge_data", {fsrc, 1});
                drain();
                printf("  %-34s  %u %u\n", "...and with the function taken away", memory.read<uint32_t>(c1),
                       memory.read<uint32_t>(c2));
                gcd("_dispatch_source_cancel", {fsrc});
            }

            // CFStringAppendFormatAndArguments over a va_list of the guest's:
            // four-byte words in its own memory, an int, a C string and an
            // object, appended to what the string already held.
            {
                const uint32_t at = scratch + 0x7c00;
                memcpy(memory.host(at), "%d-%s|%@", 9);
                memcpy(memory.host(at + 0x20), "cstr", 5);
                memcpy(memory.host(at + 0x30), "obj", 4);
                const uint32_t fmt = gcd("_CFStringCreateWithCString", {0, at, 0x08000100});
                const uint32_t arg = gcd("_CFStringCreateWithCString", {0, at + 0x30, 0x08000100});
                const uint32_t into = gcd("_CFStringCreateMutable", {0, 0});
                gcd("_CFStringAppendCString", {into, at + 0x30, 0x08000100});
                const uint32_t va = at + 0x40;
                memory.write<uint32_t>(va, 42);
                memory.write<uint32_t>(va + 4, at + 0x20);
                memory.write<uint32_t>(va + 8, arg);
                gcd("_CFStringAppendFormatAndArguments", {into, 0, fmt, va});
                char buf[64] = "(no string)";
                if (void* o = bridge.objectFor(into))
                    CFStringGetCString((CFStringRef)o, buf, sizeof buf, kCFStringEncodingUTF8);
                printf("  %-34s  %s\n", "CFStringAppendFormatAndArguments", buf);
                // An immutable string is left as it was, not raised over.
                gcd("_CFStringAppendFormatAndArguments", {fmt, 0, fmt, va});
                num("...an immutable string is left", CFStringGetLength((CFStringRef)bridge.objectFor(fmt)) == 8);
                // And the variadic form, whose class test let the same raise
                // through: every CFString answers YES to NSMutableString.
                gcd("_CFStringAppendFormat", {fmt, 0, fmt, 42});
                num("...by the variadic form too", CFStringGetLength((CFStringRef)bridge.objectFor(fmt)) == 8);
            }

            // dispatch_data: made, measured, mapped, cut, joined and walked.
            const uint32_t text = scratch + 0x500;
            memcpy(memory.host(text), "hello, world", 12);
            const uint32_t d1 = gcd("_dispatch_data_create", {text, 12, 0, 0});
            memcpy(memory.host(text), "XXXXX", 5);  // the default destructor copied it
            num("dispatch_data_get_size", gcd("_dispatch_data_get_size", {d1}));
            const uint32_t outs = scratch + 0x540;
            gcd("_dispatch_data_create_map", {d1, outs, outs + 4});
            printf("  %-34s  %.*s (%u)\n", "dispatch_data_create_map",
                   static_cast<int>(memory.read<uint32_t>(outs + 4)),
                   reinterpret_cast<const char*>(memory.host(memory.read<uint32_t>(outs))),
                   memory.read<uint32_t>(outs + 4));
            const uint32_t d2 = gcd("_dispatch_data_create_subrange", {d1, 7, 100});
            const uint32_t d3 = gcd("_dispatch_data_create_concat", {d2, d1});
            gcd("_dispatch_data_create_map", {d3, outs, outs + 4});
            printf("  %-34s  %.*s\n", "subrange then concat",
                   static_cast<int>(memory.read<uint32_t>(outs + 4)),
                   reinterpret_cast<const char*>(memory.host(memory.read<uint32_t>(outs))));
            // An applier that is the counting trap counts its own literal's
            // first word and answers nonzero, which is "go on".
            const uint32_t applier = scratch + 0x580;
            memset(memory.host(applier), 0, 32);
            memory.write<uint32_t>(applier + 12, count_fn);
            num("dispatch_data_apply", gcd("_dispatch_data_apply", {d3, applier}));
            num("...regions it was shown", memory.read<uint32_t>(applier));

            // dispatch_io: a file written through a channel, read back whole
            // through another, and the handler told so on the queue.
            char tmpl[] = "/tmp/ios32-survey-io-XXXXXX";
            const int tfd = mkstemp(tmpl);
            if (tfd >= 0) close(tfd);
            memcpy(memory.host(scratch + 0x600), tmpl, sizeof tmpl);
            const uint32_t wch = gcd("_dispatch_io_create_with_path",
                                     {1, scratch + 0x600, O_WRONLY | O_TRUNC, 0644},
                                     {q, 0});
            const uint32_t io_handler = scratch + 0x640;
            memset(memory.host(io_handler), 0, 32);
            memory.write<uint32_t>(io_handler + 12, count_fn);
            gcd("_dispatch_io_write", {wch, 0, 0, d1}, {q, io_handler});
            drain();
            num("dispatch_io_write's handler ran", memory.read<uint32_t>(io_handler));
            gcd("_dispatch_io_close", {wch, 0});
            const uint32_t rch = gcd("_dispatch_io_create_with_path",
                                     {1, scratch + 0x600, O_RDONLY, 0}, {q, 0});
            gcd("_dispatch_io_read", {rch, 0, 0, 0xFFFFFFFFu}, {q, io_handler});
            drain();
            num("dispatch_io_read's handler ran", memory.read<uint32_t>(io_handler));
            gcd("_dispatch_io_close", {rch, 0});
            FILE* back = fopen(tmpl, "rb");
            char got[32] = {};
            if (back) {
                fread(got, 1, sizeof got - 1, back);
                fclose(back);
            }
            printf("  %-34s  %s\n", "the file dispatch_io wrote", got);
            // dispatch_read's handler is (data, error), which puts the data in
            // r1 -- where dispatch_set_context takes its value -- so a handler
            // whose invoke is that trap hangs what it was handed on its own
            // literal, and dispatch_get_context reads it back.
            const uint32_t rfd = call("_open", {scratch + 0x600, O_RDONLY, 0});
            const uint32_t keeper = scratch + 0x680;
            memset(memory.host(keeper), 0, 32);
            memory.write<uint32_t>(keeper + 12, loader.trapForSymbol("_dispatch_set_context"));
            gcd("_dispatch_read", {rfd, 5, q, keeper});
            drain();
            const uint32_t read_back = gcd("_dispatch_get_context", {keeper});
            gcd("_dispatch_data_create_map", {read_back, outs, outs + 4});
            printf("  %-34s  %.*s\n", "dispatch_read of five bytes",
                   static_cast<int>(memory.read<uint32_t>(outs + 4)),
                   reinterpret_cast<const char*>(memory.host(memory.read<uint32_t>(outs))));
            call("_close", {rfd});
            unlink(tmpl);
            return 0;
        }

// Part of core/host/m32run.cpp: main's probes --xml and --sqlite.
        if (do_xml) {
            hdr("libxml2");
            // The libxml2 the launcher ships for the apps that link
            // /usr/lib/libxml2.2.dylib, entered through its own exports the way
            // the app's code enters it. What an app reads straight out of the
            // tree -- node->name, ->children, ->next, an XPath node set -- is
            // read here the same way, at the offsets the iOS SDK's headers put
            // them, because that layout is the reason this is the guest's own
            // library and not the Mac's.
            //
            // First the question the launch asks before it may leave this
            // library out for Automatic: whether the bridge answers a name by
            // itself. A function it has a row for, an allocator hook, a
            // variable, one it has nothing for, and a name nothing has.
            for (const char* n : {"_xmlReadMemory", "_xmlFree", "_xmlLastError", "_xmlRelaxNGParse",
                                  "_xmlNoSuchName"})
                printf("  host answers %-24s %s\n", n, LibcBridge::answersLibxml2(n) ? "yes" : "no");
            std::unordered_map<std::string_view, uint32_t> sym;
            for (const auto& [image, slide] : loader.images()) {
                if (!image->isLibrary()) continue;
                const ImageExport* e = image->exports();
                for (uint32_t i = 0; i < image->exportCount(); ++i)
                    sym.emplace(image->str(e[i].sym_off), e[i].addr + slide);
            }
            if (!sym.count("_xmlReadMemory")) {
                printf("  no library here exports xmlReadMemory (see --lib)\n");
                return 1;
            }
            const uint32_t scratch = 0xC0400000u, span = 0x400000u;
            std::string xerr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &xerr) ||
                !memory.commit(&xerr)) {
                fprintf(stderr, "error: %s\n", xerr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            uint32_t bump = scratch + 0x100;
            auto put = [&](const void* p, size_t n) {
                const uint32_t at = bump;
                memcpy(memory.host(at), p, n);
                memory.host(at)[n] = 0;
                bump = (bump + static_cast<uint32_t>(n) + 16) & ~15u;
                return at;
            };
            auto cstr = [&](const char* s) { return put(s, strlen(s)); };
            auto gstr = [&](uint32_t at) -> std::string {
                return at ? std::string(reinterpret_cast<const char*>(memory.host(at)))
                          : std::string("(null)");
            };
            const uint32_t out = scratch + 0x10;  // a word or two for out-arguments

            Interpreter probe(img, memory, loader);
            uint64_t last_steps = 0;
            double last_ms = 0;
            const uint64_t kBudget = 4000000000ull;
            auto run = [&](uint32_t addr, const std::vector<uint32_t>& args) -> uint32_t {
                const uint32_t sp = scratch + span - 0x1000;
                std::vector<uint32_t> regs(args.begin(),
                                           args.begin() + std::min<size_t>(4, args.size()));
                for (size_t i = 4; i < args.size(); ++i)
                    memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4, args[i]);
                probe.cpu().sp() = sp;
                const uint64_t s0 = probe.steps();
                const auto t0 = std::chrono::steady_clock::now();
                StopReason r = probe.call(addr, regs, kBudget);
                while (r == StopReason::ImportTrap) {
                    BridgeResult br = bridge.dispatch(probe, probe.stopImport());
                    if (!br.handled) break;
                    r = probe.run(kBudget);
                }
                last_ms = std::chrono::duration<double, std::milli>(
                              std::chrono::steady_clock::now() - t0).count();
                last_steps = probe.steps() - s0;
                if (r != StopReason::Returned) {
                    uint32_t idx = probe.stopImport();
                    printf("  %#x stopped: %s%s%s\n", addr, stopReasonName(r),
                           r == StopReason::ImportTrap ? " at " : "",
                           r == StopReason::ImportTrap && idx < loader.imports().size()
                               ? loader.imports()[idx].symbol.c_str() : "");
                    return 0;
                }
                return probe.cpu().r[0];
            };
            auto call = [&](const char* name, const std::vector<uint32_t>& args) {
                auto it = sym.find(name);
                if (it == sym.end()) {
                    printf("  %s is not exported\n", name);
                    return 0u;
                }
                return run(it->second, args);
            };
            // xmlFree is a variable holding a function, and the app calls
            // through it; so does this.
            auto xfree = [&](uint32_t p) {
                if (p) run(memory.read<uint32_t>(sym.at("_xmlFree")), {p});
            };
            // struct _xmlNode, 32-bit: type +4, name +8, children +12,
            // next +24, ns +36. struct _xmlNs: href +8, prefix +12.
            auto type = [&](uint32_t n) { return memory.read<uint32_t>(n + 4); };
            auto name = [&](uint32_t n) { return gstr(memory.read<uint32_t>(n + 8)); };
            auto kids = [&](uint32_t n) { return memory.read<uint32_t>(n + 12); };
            auto next = [&](uint32_t n) { return memory.read<uint32_t>(n + 24); };
            std::function<uint32_t(uint32_t)> elements = [&](uint32_t n) {
                uint32_t k = 0;
                for (uint32_t c = kids(n); c; c = next(c))
                    if (type(c) == 1) k += 1 + elements(c);
                return k;
            };
            auto hex = [&](const std::string& s) {
                std::string h;
                char b[4];
                for (unsigned char c : s) { snprintf(b, sizeof b, "%02x", c); h += b; }
                return h;
            };

            call("_xmlInitParser", {});
            const char* text =
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                "<feed xmlns:x=\"urn:x\"><entry id=\"1\"><title>\xe4\xb8\x80</title></entry>"
                "<entry id=\"2\"><title>two &amp; more</title></entry>"
                "<x:meta>m</x:meta></feed>";
            const uint32_t doc = call("_xmlReadMemory",
                                      {cstr(text), static_cast<uint32_t>(strlen(text)),
                                       cstr("survey.xml"), 0, 0});
            printf("  xmlReadMemory                      %s\n", doc ? "a document" : "null");
            if (!doc) return 1;
            const uint32_t root = call("_xmlDocGetRootElement", {doc});
            printf("  root                               %s (type %u)\n", name(root).c_str(),
                   type(root));
            std::string names;
            uint32_t entry1 = 0, entry2 = 0, meta = 0;
            for (uint32_t c = kids(root); c; c = next(c)) {
                if (type(c) != 1) continue;
                names += " " + name(c);
                if (!entry1) entry1 = c;
                else if (!entry2) entry2 = c;
                else meta = c;
            }
            printf("  its elements                      %s\n", names.c_str());
            uint32_t id = call("_xmlGetProp", {entry1, cstr("id")});
            printf("  xmlGetProp(id) of the first        %s\n", gstr(id).c_str());
            xfree(id);
            uint32_t content = call("_xmlNodeGetContent", {kids(entry2)});
            printf("  content of the second title        %s\n", gstr(content).c_str());
            xfree(content);
            content = call("_xmlNodeGetContent", {kids(entry1)});
            printf("  content of the first title         %s\n", hex(gstr(content)).c_str());
            xfree(content);
            const uint32_t ns = meta ? memory.read<uint32_t>(meta + 36) : 0;
            printf("  x:meta's namespace                 %s %s\n",
                   ns ? gstr(memory.read<uint32_t>(ns + 12)).c_str() : "(none)",
                   ns ? gstr(memory.read<uint32_t>(ns + 8)).c_str() : "");

            // XPath. xmlXPathObject: type +0, nodesetval +4; xmlNodeSet:
            // nodeNr +0, nodeTab +8.
            const uint32_t xctx = call("_xmlXPathNewContext", {doc});
            call("_xmlXPathRegisterNs", {xctx, cstr("x"), cstr("urn:x")});
            auto xpath = [&](const char* expr) -> std::pair<uint32_t, uint32_t> {
                const uint32_t obj = call("_xmlXPathEvalExpression", {cstr(expr), xctx});
                if (!obj) return {0xFFFFFFFFu, 0};
                const uint32_t set = memory.read<uint32_t>(obj + 4);
                const uint32_t nr = set ? memory.read<uint32_t>(set) : 0;
                const uint32_t first = nr ? memory.read<uint32_t>(memory.read<uint32_t>(set + 8)) : 0;
                const uint32_t kind = memory.read<uint32_t>(obj);
                call("_xmlXPathFreeObject", {obj});
                return {kind << 16 | nr, first};
            };
            auto [k1, n1] = xpath("//entry");
            printf("  xpath //entry                      type %u, %u nodes\n", k1 >> 16,
                   k1 & 0xFFFF);
            auto [k2, n2] = xpath("//entry[@id='2']/title");
            content = n2 ? call("_xmlNodeGetContent", {n2}) : 0;
            printf("  xpath //entry[@id='2']/title       %u nodes, %s\n", k2 & 0xFFFF,
                   gstr(content).c_str());
            xfree(content);
            auto [k3, n3] = xpath("//x:meta");
            printf("  xpath //x:meta                     %u nodes, %s\n", k3 & 0xFFFF,
                   n3 ? name(n3).c_str() : "-");
            (void)n1;
            call("_xmlXPathFreeContext", {xctx});

            // Writing it back out.
            call("_xmlDocDumpMemory", {doc, out, out + 4});
            const uint32_t dumped = memory.read<uint32_t>(out);
            printf("  xmlDocDumpMemory                   %d bytes, %s\n",
                   static_cast<int32_t>(memory.read<uint32_t>(out + 4)),
                   gstr(dumped).substr(0, 21).c_str());
            xfree(dumped);
            call("_xmlFreeDoc", {doc});

            // Shift_JIS in, UTF-8 out: the iconv the library was built with.
            const char* sjis =
                "<?xml version=\"1.0\" encoding=\"Shift_JIS\"?><a>\x88\xea\x82\xa0</a>";
            const uint32_t jdoc = call("_xmlReadMemory",
                                       {cstr(sjis), static_cast<uint32_t>(strlen(sjis)),
                                        0, 0, 0});
            content = jdoc ? call("_xmlNodeGetContent",
                                  {call("_xmlDocGetRootElement", {jdoc})}) : 0;
            printf("  a Shift_JIS document's text        %s\n", hex(gstr(content)).c_str());
            xfree(content);
            if (jdoc) call("_xmlFreeDoc", {jdoc});

            // The HTML parser, which forgives what the XML one refuses.
            const char* html = "<html><body><p>a<br>b<p>c</body></html>";
            const uint32_t hdoc = call("_htmlReadMemory",
                                       {cstr(html), static_cast<uint32_t>(strlen(html)), 0,
                                        0, 0x20 | 0x40});
            const uint32_t hroot = hdoc ? call("_xmlDocGetRootElement", {hdoc}) : 0;
            printf("  htmlReadMemory                     %s, %u elements under it\n",
                   hroot ? name(hroot).c_str() : "null", hroot ? elements(hroot) : 0);
            if (hdoc) call("_xmlFreeDoc", {hdoc});

            // The streaming reader.
            const uint32_t reader = call("_xmlReaderForMemory",
                                         {cstr(text), static_cast<uint32_t>(strlen(text)),
                                          0, 0, 0});
            uint32_t reads = 0, starts = 0;
            while (reader && static_cast<int32_t>(call("_xmlTextReaderRead", {reader})) == 1) {
                ++reads;
                if (call("_xmlTextReaderNodeType", {reader}) == 1) ++starts;
            }
            printf("  xmlTextReader                      %u reads, %u element starts\n",
                   reads, starts);
            if (reader) call("_xmlFreeTextReader", {reader});

            // How long it takes, which is the question shipping it raised.
            // Without a file: a feed of 500 items, about 100 KB, the size of
            // what an app of the time fetched and parsed.
            std::string big;
            if (!xml_file.empty()) {
                FILE* fh = fopen(xml_file.c_str(), "rb");
                if (!fh) {
                    fprintf(stderr, "error: %s: %s\n", xml_file.c_str(), strerror(errno));
                    return 1;
                }
                char b[65536];
                size_t n;
                while ((n = fread(b, 1, sizeof b, fh)) > 0) big.append(b, n);
                fclose(fh);
            } else {
                big = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<rss version=\"2.0\"><channel>"
                      "<title>bench</title>";
                char item[512];
                for (int i = 0; i < 500; ++i) {
                    snprintf(item, sizeof item,
                             "<item><title>Item %d \xe3\x81\x82\xe3\x81\x84</title>"
                             "<link>http://example.com/items/%d</link>"
                             "<pubDate>Fri, 13 Feb 2009 23:31:%02d GMT</pubDate>"
                             "<description>Text for item %d, with an &amp; and a "
                             "&lt;tag&gt; in it, long enough to look like a summary."
                             "</description><category domain=\"x\">c%d</category></item>",
                             i, i, i % 60, i, i % 7);
                    big += item;
                }
                big += "</channel></rss>";
            }
            if (big.size() + 0x10000 > span) {
                printf("  %zu bytes is more than the scratch holds\n", big.size());
                return 1;
            }
            const uint32_t bbuf = put(big.data(), big.size());
            const uint32_t bdoc = call("_xmlReadMemory",
                                       {bbuf, static_cast<uint32_t>(big.size()), 0, 0, 0});
            const double parse_ms = last_ms;
            const uint64_t parse_steps = last_steps;
            const uint32_t broot = bdoc ? call("_xmlDocGetRootElement", {bdoc}) : 0;
            const uint32_t count = broot ? 1 + elements(broot) : 0;
            printf("  %zu bytes: %u elements\n", big.size(), count);
            printf("    parse %.1f ms, %.1f M guest instructions (%.0f instructions/byte, %.1f M instructions/s)\n",
                   parse_ms, parse_steps / 1e6,
                   static_cast<double>(parse_steps) / static_cast<double>(big.size()),
                   parse_steps / (parse_ms * 1e3));
            if (bdoc) {
                const uint32_t bctx = call("_xmlXPathNewContext", {bdoc});
                const uint32_t obj = call("_xmlXPathEvalExpression",
                                          {cstr("//item[category='c3']/title"), bctx});
                const double xp_ms = last_ms;
                const uint32_t set = obj ? memory.read<uint32_t>(obj + 4) : 0;
                printf("    xpath //item[category='c3']/title: %u nodes in %.1f ms\n",
                       set ? memory.read<uint32_t>(set) : 0, xp_ms);
                if (obj) call("_xmlXPathFreeObject", {obj});
                call("_xmlXPathFreeContext", {bctx});
                call("_xmlFreeDoc", {bdoc});
                printf("    free %.1f ms\n", last_ms);
            }
            return 0;
        }

        if (do_sqlite) {
            hdr("SQLite");
            // The boundary, not the database.
            //
            // Every line below goes through LibcBridge::call the way a guest's
            // trap does -- registers in, r0 out -- with the host's own SQLite
            // doing the work behind it. So what is under test is the handles,
            // the copies out of and into guest memory, and the argument
            // convention; the database is :memory: because none of that is
            // about a file.
            //
            // The callbacks are why this probe exists, and the guest side of
            // one here is a *trap address* rather than machine code planted in
            // a scratch page. The interpreter runs IR that was lowered when the
            // image was built, so an instruction assembled at a scratch address
            // has none and stops the run before it does anything; a trap does
            // have one -- it is where every import already goes -- and
            // callGuest services it and returns. That makes "a guest function
            // which is exactly one bridge call" the only guest routine this
            // harness can conjure, and each one below is chosen for what its
            // own answer then says about how it was called.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0200000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);

            bool handled = false;
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                const uint32_t sp = scratch + 0x7000;
                // Past the fourth, an argument is on the stack -- which is where
                // create_function's last four live, and getting that wrong is
                // exactly the kind of mistake this is here to catch.
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4,
                                             args[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
                std::string serr;
                handled = bridge.libc().call(sym, probe, bridge, &serr);
                if (!handled) {
                    printf("  %-42s declined: %s\n", sym, serr.c_str());
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const char* what, uint32_t v) {
                printf("  %-42s %d\n", what, static_cast<int32_t>(v));
            };
            auto answered = [&](const char* what, const char* sym,
                                const std::vector<uint32_t>& args) {
                call(sym, args);
                num(what, handled ? 1 : 0);
            };
            auto put = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            const uint32_t sql = scratch + 0x100, name = scratch + 0x600,
                           out = scratch + 0x800;

            // callGuest declines until the session has run guest code, which it
            // decides on the first *locked* trap; see session_live_. One trap
            // through the ordinary door is what makes that true, and a trap is
            // all a guest function is here anyway.
            {
                Interpreter warm(img, memory, loader);
                warm.cpu().sp() = scratch + 0x7000;
                StopReason r = warm.call(loader.trapForSymbol("_sqlite3_libversion"),
                                         {}, 64);
                if (r == StopReason::ImportTrap) bridge.dispatch(warm, warm.stopImport());
            }

            num("threadsafe", call("_sqlite3_threadsafe", {}));
            num("sleep(5) says it slept 5", call("_sqlite3_sleep", {5}));

            memory.write<uint32_t>(out, 0);
            num("open :memory:", call("_sqlite3_open", {put(sql, ":memory:"), out}));
            const uint32_t db = memory.read<uint32_t>(out);
            num("open handed back a handle", db ? 1 : 0);
            num("exec create and three inserts",
                call("_sqlite3_exec",
                     {db,
                      put(sql, "CREATE TABLE t(a INTEGER, b TEXT);"
                               "INSERT INTO t VALUES(1,'one');"
                               "INSERT INTO t VALUES(2,'two');"
                               "INSERT INTO t VALUES(3,'three');"),
                      0, 0, 0}));

            memory.write<uint32_t>(out, 0);
            num("prepare a select",
                call("_sqlite3_prepare_v2",
                     {db, put(sql, "SELECT a, b FROM t WHERE a > :low ORDER BY a"),
                      0xFFFFFFFFu, out, 0}));
            const uint32_t st = memory.read<uint32_t>(out);
            num("parameter index of :low",
                call("_sqlite3_bind_parameter_index", {st, put(name, ":low")}));
            num("parameter index of a name it has not",
                call("_sqlite3_bind_parameter_index", {st, put(name, ":none")}));
            num("data_count before a row", call("_sqlite3_data_count", {st}));
            num("bind :low = 1", call("_sqlite3_bind_int", {st, 1, 1}));
            num("step", call("_sqlite3_step", {st}));
            num("data_count on a row", call("_sqlite3_data_count", {st}));
            // The iOS 6 VPN configuration API, answered as a system with no
            // VPN: no configuration and nothing enabled, rather than an
            // unbridged import that stops the guest.
            {
                const uint32_t made = call("_VPNConfigurationCreate", {0, 0});
                const bool made_ok = handled;
                const uint32_t on = call("_VPNConfigurationEnableVPNType", {0});
                printf("  %-42s %s\n", "VPNConfiguration answered as none",
                       made_ok && handled && made == 0 && on == 0 ? "yes" : "no");
            }
            // pthread_once, with an initialiser that is one bridge call and
            // leaves a number in r0: rand. It has to run once -- the sequence
            // srand(1) starts moves on by one value, and only once -- and
            // pthread_once has to answer zero all the same. It answered what
            // the initialiser left in r0, and a guest took that for an
            // error: "pthread once: Unknown error: 1353411184", then abort().
            {
                const uint32_t ctl = scratch + 0x1000;
                memory.write<uint32_t>(ctl, 0);
                call("_srand", {1});
                const uint32_t v1 = call("_rand", {});
                const uint32_t v2 = call("_rand", {});
                const uint32_t v3 = call("_rand", {});
                call("_srand", {1});
                const uint32_t init = loader.trapForSymbol("_rand");
                const uint32_t first = call("_pthread_once", {ctl, init});
                const uint32_t next = call("_rand", {});
                const uint32_t second = call("_pthread_once", {ctl, init});
                const uint32_t after = call("_rand", {});
                num("pthread_once after its initialiser", first);
                num("...whose initialiser ran, once", v1 != 0 && next == v2 ? 1 : 0);
                num("...a second call runs nothing",
                    second == 0 && after == v3 ? 1 : 0);
            }
            // The declared type, which the column readers' prefix used to
            // claim and answer "no bridge" for.
            {
                const uint32_t p = call("_sqlite3_column_decltype", {st, 1});
                printf("  %-42s %s\n", "column_decltype of b",
                       !handled ? "declined"
                       : p ? reinterpret_cast<const char*>(memory.host(p)) : "null");
            }
            num("clear_bindings", call("_sqlite3_clear_bindings", {st}));
            num("next_stmt names the one prepared",
                call("_sqlite3_next_stmt", {db, 0}) == st ? 1 : 0);
            num("next_stmt after it is nothing", call("_sqlite3_next_stmt", {db, st}));
            // A handle that names no statement must not be read as "start at
            // the beginning", which is what a null second argument means.
            num("next_stmt from a stale handle",
                call("_sqlite3_next_stmt", {db, st + 0x400}));
            answered("interrupt is answered", "_sqlite3_interrupt", {db});
            num("db_handle is the connection's handle", call("_sqlite3_db_handle", {st}) == db);
            num("finalize", call("_sqlite3_finalize", {st}));

            // get_table: the names, then each row, as one block the guest
            // gives back with free_table.
            const uint32_t tab_at = out, rows_at = out + 4, cols_at = out + 8;
            num("get_table",
                call("_sqlite3_get_table",
                     {db, put(sql, "SELECT a, b FROM t ORDER BY a"), tab_at, rows_at, cols_at, 0}));
            {
                const uint32_t tab = memory.read<uint32_t>(tab_at);
                std::string cells;
                const uint32_t n = (memory.read<uint32_t>(rows_at) + 1) * memory.read<uint32_t>(cols_at);
                for (uint32_t i = 0; tab && i < n && i < 16; ++i) {
                    const uint32_t p = memory.read<uint32_t>(tab + 4 * i);
                    cells += (i ? "," : "") + std::string(p ? reinterpret_cast<const char*>(memory.host(p)) : "NULL");
                }
                printf("  %-34s  %u x %u: %s\n", "get_table's answer", memory.read<uint32_t>(rows_at),
                       memory.read<uint32_t>(cols_at), cells.c_str());
                answered("free_table is answered", "_sqlite3_free_table", {tab});
            }
            num("config of a threading mode is agreed to", call("_sqlite3_config", {2}));
            num("initialize", call("_sqlite3_initialize", {}));
            num("extended_result_codes on", call("_sqlite3_extended_result_codes", {db, 1}));
            memory.write<uint32_t>(out, 0xFFFF);
            num("db_config ENABLE_FKEY on", call("_sqlite3_db_config", {db, 1002, 1, out}));
            num("...and it says so", memory.read<uint32_t>(out));

            // The UTF-16 column readers: a value outside ASCII, its byte
            // count, its two-zero terminator, and the column's name.
            {
                memory.write<uint32_t>(out, 0);
                call("_sqlite3_prepare_v2",
                     {db, put(sql, "SELECT 'a\xC3\xA9' AS nm"), 0xFFFFFFFFu, out, 0});
                const uint32_t st16 = memory.read<uint32_t>(out);
                call("_sqlite3_step", {st16});
                const uint32_t t16 = call("_sqlite3_column_text16", {st16, 0});
                num("column_bytes16 of a, e-acute", call("_sqlite3_column_bytes16", {st16, 0}));
                num("...text16 is a, e-acute, then 0",
                    t16 && memory.read<uint16_t>(t16) == 'a' && memory.read<uint16_t>(t16 + 2) == 0xE9 &&
                            memory.read<uint16_t>(t16 + 4) == 0
                        ? 1
                        : 0);
                const uint32_t n16 = call("_sqlite3_column_name16", {st16, 0});
                num("...and name16 is the name",
                    n16 && memory.read<uint16_t>(n16) == 'n' && memory.read<uint16_t>(n16 + 2) == 'm' &&
                            memory.read<uint16_t>(n16 + 4) == 0
                        ? 1
                        : 0);
                call("_sqlite3_finalize", {st16});
            }

            // ---- the callbacks
            //
            // sqlite3_sleep answers with the number of milliseconds it was
            // asked for, and the exec callback's first argument is the guest
            // word the guest registered. So the guest's own `arg` decides what
            // the callback answers, and the answer decides whether the exec
            // goes on -- which makes one trap two cases and pins that `arg`
            // arrives at all.
            const uint32_t sleeper = loader.trapForSymbol("_sqlite3_sleep");
            num("exec whose rows say go on",
                call("_sqlite3_exec",
                     {db, put(sql, "SELECT a, b FROM t ORDER BY a"), sleeper, 0, 0}));
            num("exec whose first row says stop",
                call("_sqlite3_exec",
                     {db, put(sql, "SELECT a, b FROM t ORDER BY a"), sleeper, 1, 0}));

            // sqlite3_result_int64 takes its value in the register pair after
            // the context, which is where a scalar function's argc and argv
            // are. So the number the function answers with *is* how it was
            // called: argc in the low half, the guest address of the argv array
            // in the high one.
            const uint32_t result64 = loader.trapForSymbol("_sqlite3_result_int64");
            num("register a scalar function",
                call("_sqlite3_create_function",
                     {db, put(name, "probe"), 0xFFFFFFFFu, 1, 0x2A2A2A2Au, result64,
                      0, 0}));
            // An aggregate, whose xStep is sqlite3_aggregate_context itself --
            // entered as (ctx, argc, argv), it allocates argc bytes for the
            // group and answers them -- and whose xFinal is
            // sqlite3_aggregate_count, which sets no result. So the query
            // runs both halves through their trampolines and the
            // accumulator's allocation, and comes back with one NULL row.
            const uint32_t agg_ctx = loader.trapForSymbol("_sqlite3_aggregate_context");
            const uint32_t agg_count = loader.trapForSymbol("_sqlite3_aggregate_count");
            num("register an aggregate",
                call("_sqlite3_create_function",
                     {db, put(name, "agg"), 1, 1, 0, 0, agg_ctx, agg_count}));
            {
                memory.write<uint32_t>(out, 0);
                call("_sqlite3_prepare_v2",
                     {db, put(sql, "SELECT agg(a) FROM t"), 0xFFFFFFFFu, out, 0});
                const uint32_t sta = memory.read<uint32_t>(out);
                num("the aggregate runs over the table", call("_sqlite3_step", {sta}));
                num("...and its final set no result", call("_sqlite3_column_type", {sta, 0}));
                call("_sqlite3_finalize", {sta});
            }
            // The UTF-16 spellings: a statement prepared from UTF-16 with its
            // tail mapped back into the guest's own text, and a value bound
            // from UTF-16 read back as UTF-8.
            {
                const uint32_t sql16 = scratch + 0xC00;
                const char16_t text16[] = u"SELECT ?; X";
                memcpy(memory.host(sql16), text16, sizeof text16);
                const uint32_t tail = scratch + 0xBF0;
                memory.write<uint32_t>(out, 0);
                num("prepare16_v2", call("_sqlite3_prepare16_v2",
                                         {db, sql16, 0xFFFFFFFFu, out, tail}));
                num("...its tail is the unit after ;",
                    (memory.read<uint32_t>(tail) - sql16) / 2);
                const uint32_t st16 = memory.read<uint32_t>(out);
                const uint32_t val16 = scratch + 0xC40;
                const char16_t e_acute[] = u"\u00e9t\u00e9";
                memcpy(memory.host(val16), e_acute, sizeof e_acute);
                num("bind_text16", call("_sqlite3_bind_text16", {st16, 1, val16, 6, 0}));
                call("_sqlite3_step", {st16});
                num("...read back as UTF-8 bytes",
                    call("_sqlite3_column_bytes", {st16, 0}));
                call("_sqlite3_finalize", {st16});
            }
            memory.write<uint32_t>(out, 0);
            num("prepare a call of it",
                call("_sqlite3_prepare_v2",
                     {db, put(sql, "SELECT probe(1,2)"), 0xFFFFFFFFu, out, 0}));
            const uint32_t st2 = memory.read<uint32_t>(out);
            num("step it", call("_sqlite3_step", {st2}));
            num("the guest function saw two arguments",
                call("_sqlite3_column_int64", {st2, 0}));
            const uint32_t argv_at = probe.cpu().r[1];
            num("...through an argv in the guest heap", inMallocArena(argv_at) ? 1 : 0);
            num("finalize it", call("_sqlite3_finalize", {st2}));
            num("register a busy handler",
                call("_sqlite3_busy_handler", {db, sleeper, 0}));
            num("clear it again", call("_sqlite3_busy_handler", {db, 0, 0}));

            // The transaction and row hooks, entered through traps that act on
            // their own arguments, as the exec callback is above. A commit hook
            // that answers non-zero turns the commit into a rollback, so
            // sqlite3_sleep(arg) is a hook whose word decides: 1 refuses.
            num("register a commit hook",
                call("_sqlite3_commit_hook", {db, sleeper, 1}));
            num("...and a commit it refuses",
                call("_sqlite3_exec",
                     {db, put(sql, "INSERT INTO t VALUES(9,'nine')"), 0, 0, 0}));
            num("...answering the word it was given before",
                call("_sqlite3_commit_hook", {db, 0, 0}));
            // An update hook entered as bzero(arg, op): the row's operation is
            // how many bytes of the guest's marker it clears -- 18 for an
            // insert -- so the count says the hook ran and with what.
            const uint32_t marker = scratch + 0xA00;
            memset(memory.host(marker), 0xFF, 32);
            num("register an update hook",
                call("_sqlite3_update_hook", {db, loader.trapForSymbol("_bzero"), marker}));
            num("...and an insert under it",
                call("_sqlite3_exec",
                     {db, put(sql, "INSERT INTO t VALUES(10,'ten')"), 0, 0, 0}));
            uint32_t cleared = 0;
            for (uint32_t i = 0; i < 32; ++i) cleared += memory.read<uint8_t>(marker + i) == 0;
            num("...which told the hook it was an insert", cleared);
            num("...and answers the word before it",
                call("_sqlite3_update_hook", {db, 0, 0}) == marker ? 1 : 0);
            num("a rollback hook, and a rollback under it",
                call("_sqlite3_rollback_hook", {db, sleeper, 0}) +
                    call("_sqlite3_exec",
                         {db, put(sql, "BEGIN; INSERT INTO t VALUES(11,'x'); ROLLBACK;"),
                          0, 0, 0}));
            call("_sqlite3_rollback_hook", {db, 0, 0});
            call("_sqlite3_soft_heap_limit", {1 << 20});
            num("the 32-bit soft heap limit is answered", handled ? 1 : 0);
            // The plain questions guests ask.
            num("autocommit outside a transaction", call("_sqlite3_get_autocommit", {db}));
            num("errstr(1) names an error",
                std::string(reinterpret_cast<const char*>(memory.host(call("_sqlite3_errstr", {1}))))
                        .empty() ? 0 : 1);
            num("a :memory: connection is not read-only",
                call("_sqlite3_db_readonly", {db, 0}));
            memory.write<uint32_t>(out, 0);
            call("_sqlite3_prepare_v2", {db, put(sql, "SELECT a FROM t"), 0xFFFFFFFFu, out, 0});
            const uint32_t ro = memory.read<uint32_t>(out);
            num("a SELECT is a read-only statement", call("_sqlite3_stmt_readonly", {ro}));
            const uint32_t origin = call("_sqlite3_column_table_name", {ro, 0});
            printf("  %-42s %s\n", "...whose column comes from table",
                   origin ? reinterpret_cast<const char*>(memory.host(origin)) : "(null)");
            call("_sqlite3_finalize", {ro});
            const uint32_t meta = scratch + 0xA40;
            memset(memory.host(meta), 0xEE, 20);
            num("table_column_metadata of t.a",
                call("_sqlite3_table_column_metadata",
                     {db, 0, put(name, "t"), put(scratch + 0xA80, "a"), meta, meta + 4, meta + 8,
                      meta + 12, meta + 16}));
            printf("  %-42s %s %d\n", "...declares its type and its key",
                   memory.read<uint32_t>(meta) ? reinterpret_cast<const char*>(
                                                  memory.host(memory.read<uint32_t>(meta)))
                                            : "(null)",
                   memory.read<int32_t>(meta + 12));

            // A connection's file, as SQLITE_FCNTL_FILE_POINTER hands it to
            // the guest: a stand-in whose methods reach the host file's.
            // A guest can sync its notebook through pMethods->xSync, and was
            // answered "not found" with its slot left uninitialised.
            {
                const char* tmp = getenv("TMPDIR");
                const std::string path =
                    std::string(tmp && *tmp ? tmp : "/tmp") + "/ios32-fcntl-probe.db";
                ::unlink(path.c_str());
                memory.write<uint32_t>(out, 0);
                call("_sqlite3_open", {put(name, path.c_str()), out});
                const uint32_t fdb = memory.read<uint32_t>(out);
                call("_sqlite3_exec", {fdb, put(sql, "CREATE TABLE f(a); INSERT INTO f VALUES(1);"),
                                       0, 0, 0});
                memory.write<uint32_t>(out, 0);
                const uint32_t rc = call("_sqlite3_file_control", {fdb, 0, 7, out});
                const uint32_t file = memory.read<uint32_t>(out);
                const uint32_t methods = file ? memory.read<uint32_t>(file) : 0;
                num("FILE_POINTER hands a v1 stand-in",
                    rc == 0 && file && methods && memory.read<uint32_t>(methods) == 1);
                num("...whose xSync reaches the file", call("_sqlite3_ios32_file_xSync", {file, 2}));
                const uint32_t size_at = out + 8;
                memory.write<uint64_t>(size_at, 0);
                call("_sqlite3_ios32_file_xFileSize", {file, size_at});
                num("...and whose xFileSize answers",
                    memory.read<uint64_t>(size_at) > 0);
                call("_sqlite3_close", {fdb});
                ::unlink(path.c_str());
            }

            // The message an exec leaves behind, and the free the guest is
            // then obliged to make. What the guest holds is this side's cell,
            // so the free has to leave it exactly where it is: a guest that
            // logs the message does so after freeing it, which is what the
            // real contract allows because the real pointer was its own.
            memory.write<uint32_t>(out, 0);
            num("exec of something that is not SQL",
                call("_sqlite3_exec", {db, put(sql, "NOT SQL AT ALL"), 0, 0, out}));
            const uint32_t emsg = memory.read<uint32_t>(out);
            const bool in_heap = inMallocArena(emsg);
            num("...left its message in the guest's heap", in_heap ? 1 : 0);
            answered("...which sqlite3_free is answered for", "_sqlite3_free", {emsg});
            num("...and which is still there afterwards",
                in_heap && *reinterpret_cast<const char*>(memory.host(emsg)) ? 1 : 0);

            // A handle from a call that has ended, which is every context and
            // every value the moment the function that was given them returns.
            num("a stale value read as a type", call("_sqlite3_value_type", {0xF1030000u}));
            num("...as an int", call("_sqlite3_value_int", {0xF1030000u}));
            num("...as text", call("_sqlite3_value_text", {0xF1030000u}));
            num("...as a blob", call("_sqlite3_value_blob", {0xF1030000u}));
            num("...for its length", call("_sqlite3_value_bytes", {0xF1030000u}));
            num("a stale context's user data", call("_sqlite3_user_data", {0xF1020000u}));
            answered("a result set on a stale context", "_sqlite3_result_int",
                     {0xF1020000u, 7});
            answered("...and an error", "_sqlite3_result_error",
                     {0xF1020000u, put(name, "no"), 0xFFFFFFFFu});
            answered("...and a null", "_sqlite3_result_null", {0xF1020000u});

            // A failing prepare, so that the two error codes have something to
            // report. Last, because it leaves the connection holding an error.
            memory.write<uint32_t>(out, 0);
            num("prepare of nonsense",
                call("_sqlite3_prepare_v2",
                     {db, put(sql, "SELECT nope FROM nothing"), 0xFFFFFFFFu, out, 0}));
            num("extended_errcode", call("_sqlite3_extended_errcode", {db}));
            num("errcode agrees with it", call("_sqlite3_errcode", {db}));
            num("close", call("_sqlite3_close", {db}));

            // The descriptors the guest was given, at the end of its session.
            // One is closed behind its back, as an NSFileHandle it wrapped the
            // number in closes it on -closeFile, and the number is given to a
            // file of the host's. The sweep has to leave that one open and
            // still close the descriptor the guest kept. The number can have
            // gone to a descriptor SQLite guards, and closing that ends the
            // process. Last, because the sweep closes everything.
            {
                char dir[] = "/tmp/m32run-fds-XXXXXX";
                if (::mkdtemp(dir)) {
                    const std::string fa = std::string(dir) + "/a", fb = std::string(dir) + "/b",
                                      fc = std::string(dir) + "/c";
                    for (const std::string& p : {fa, fb, fc}) {
                        if (FILE* f = ::fopen(p.c_str(), "w")) {
                            ::fputs(p.c_str(), f);
                            ::fclose(f);
                        }
                    }
                    const int given = static_cast<int32_t>(
                        call("_open", {put(name, fa.c_str()), O_RDONLY, 0}));
                    const int kept = static_cast<int32_t>(
                        call("_open", {put(name, fc.c_str()), O_RDONLY, 0}));
                    bool host_open = false;
                    if (given > 2 && kept > 2) {
                        ::close(given);
                        const int host = ::open(fb.c_str(), O_RDONLY);
                        if (host >= 0 && host != given) {
                            ::dup2(host, given);
                            ::close(host);
                        }
                        bridge.libc().closeOpenFiles();
                        host_open = ::fcntl(given, F_GETFD) != -1;
                        num("fd closed for the guest stays the host's", host_open ? 1 : 0);
                        num("...and one the guest kept is closed",
                            ::fcntl(kept, F_GETFD) == -1 ? 1 : 0);
                        if (host_open) ::close(given);
                    }
                    for (const std::string& p : {fa, fb, fc}) ::unlink(p.c_str());
                    ::rmdir(dir);
                }
            }
            return 0;
        }

// Part of core/host/m32run.cpp: main's probe --survey, its first half.
        // The gaps the compatibility survey found (tools/compat), closed in the
        // order of how many apps each one stopped, and checked here the way
        // --strings checks the string shims: called as the guest calls them,
        // answers read back out of guest memory at the guest's widths.
        if (do_survey) {
            hdr("survey gaps");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0000000u, span = 0x10000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = scratch + 0xF000;
                uint32_t i = 0;
                for (uint32_t v : regs) {
                    if (i < 4) probe.cpu().r[i] = v;
                    else memory.write<uint32_t>(probe.cpu().sp() + (i - 4) * 4, v);
                    ++i;
                }
                probe.cpu().lr() = 0;
                std::string serr;
                if (!bridge.libc().call(sym, probe, bridge, &serr)) {
                    printf("  %-34s  declined: %s\n", sym, serr.c_str());
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const char* what, uint32_t v) {
                printf("  %-34s  %d\n", what, static_cast<int32_t>(v));
            };
            auto off = [&](const char* what, uint32_t v) {
                printf("  %-34s  %d\n", what, v ? static_cast<int>(v - scratch) : -1);
            };
            auto words = [&](const char* what, uint32_t at, int n) {
                printf("  %-34s ", what);
                for (int i = 0; i < n; ++i)
                    printf(" %d", static_cast<int32_t>(memory.read<uint32_t>(at + i * 4)));
                printf("\n");
            };

            {
                // operator>> with an ios_base manipulator, which is entered
                // with the stream's basic_ios. The manipulator here is
                // srand48, so the generator it seeds says what it was handed:
                // a draw after it and a draw after seeding with the stream's
                // own basic_ios are the same number. callGuest declines
                // until one trap has gone through the ordinary door; see the
                // SQLite probe's warm-up.
                {
                    Interpreter warm(img, memory, loader);
                    warm.cpu().sp() = scratch + 0xE000;
                    StopReason r = warm.call(loader.trapForSymbol("_getpid"), {}, 64);
                    if (r == StopReason::ImportTrap) bridge.dispatch(warm, warm.stopImport());
                }
                const uint32_t ss = scratch + 0x1800;
                call("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC1ESt13_Ios_Openmode",
                     {ss, 0x18});
                const uint32_t ios = ss + memory.read<uint32_t>(memory.read<uint32_t>(ss) - 12);
                num("in >> manipulator answers the stream",
                    call("__ZNSirsEPFRSt8ios_baseS0_E", {ss, loader.trapForSymbol("_srand48")}) == ss);
                call("_drand48", {});
                const uint64_t first = probe.cpu().r[0] | (uint64_t)probe.cpu().r[1] << 32;
                call("_srand48", {ios});
                call("_drand48", {});
                const uint64_t second = probe.cpu().r[0] | (uint64_t)probe.cpu().r[1] << 32;
                num("...having handed the manipulator its basic_ios", first == second);
                call("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev", {ss});
                // funopen over the guest's own four functions -- here read,
                // write, lseek and close themselves, whose signatures are
                // funopen's with the cookie as a descriptor -- so a stream
                // written, sought and read back went through every callback.
                const char* tmpdir = getenv("TMPDIR");
                const std::string fpath = std::string(tmpdir && *tmpdir ? tmpdir : "/tmp") +
                                          "/ios32-funopen-probe.bin";
                const uint32_t gp = scratch + 0x1A00;
                memcpy(memory.host(gp), fpath.c_str(), fpath.size() + 1);
                const uint32_t fd = call("_open", {gp, 0x0602, 0644});  // O_RDWR|O_CREAT|O_TRUNC
                const uint32_t fs = call("_funopen", {fd, loader.trapForSymbol("_read"),
                                                      loader.trapForSymbol("_write"),
                                                      loader.trapForSymbol("_lseek"),
                                                      loader.trapForSymbol("_close")});
                const uint32_t text = scratch + 0x1A80, back = scratch + 0x1AC0;
                memcpy(memory.host(text), "cookie", 7);
                call("_fwrite", {text, 1, 6, fs});
                call("_fseek", {fs, 0, 0});
                memset(memory.host(back), 0, 16);
                const uint32_t got = call("_fread", {back, 1, 6, fs});
                call("_fclose", {fs});
                num("funopen writes, seeks and reads through the guest's functions",
                    got == 6 && memcmp(memory.host(back), "cookie", 6) == 0);
                ::remove(fpath.c_str());
                // fprintf, fputc, putc and fputs into a file the guest opened
                // reach the file. They had answered every stream with the log,
                // and TinyXML's SaveFile kept only what gcc had made into
                // fwrite calls: a guest's save came out 11 bytes.
                {
                    const std::string ppath = std::string(tmpdir && *tmpdir ? tmpdir : "/tmp") +
                                              "/ios32-fprintf-probe.txt";
                    memcpy(memory.host(gp), ppath.c_str(), ppath.size() + 1);
                    memcpy(memory.host(text), "w", 2);
                    const uint32_t pf = call("_fopen", {gp, text});
                    memcpy(memory.host(text), "<%s", 4);
                    memcpy(memory.host(back), "ud", 3);
                    num("fprintf into a file answers its length", call("_fprintf", {pf, text, back}));
                    call("_fputc", {' ', pf});
                    call("_putc", {'a', pf});
                    memcpy(memory.host(text), "=1", 3);
                    call("_fputs", {text, pf});
                    call("_fclose", {pf});
                    char wrote[32] = {};
                    if (FILE* hf = ::fopen(ppath.c_str(), "r")) {
                        if (!::fgets(wrote, sizeof wrote, hf)) wrote[0] = 0;
                        ::fclose(hf);
                    }
                    num("...and they all reach the file", strcmp(wrote, "<ud a=1") == 0);
                    // Giving the file to the guest's own ids, which a device
                    // allows: the guest is 501 and the file is the host user's.
                    num("chown to the guest's own ids", call("_chown", {gp, 501, 501}));
                    // And stat says the file is the guest's own: mobile, 501,
                    // which is what getuid answers, not the host user it
                    // really belongs to. Office's WLM mapping checks a share
                    // it created against geteuid() and gave it up otherwise.
                    {
                        const uint32_t st = scratch + 0x1D00;
                        call("_stat", {gp, st});
                        num("stat's owner is the one getuid answers",
                            memory.read<uint32_t>(st + 16) == call("_geteuid", {}) &&
                                memory.read<uint32_t>(st + 20) == call("_getegid", {}));
                    }
                    ::remove(ppath.c_str());
                }
                // Two shared mappings of one file see each other's bytes
                // through it -- the first is written back before the second
                // reads -- and a shared mapping of some other file is not
                // written back for it.
                {
                    const std::string dir(tmpdir && *tmpdir ? tmpdir : "/tmp");
                    const std::string a_path = dir + "/ios32-mmap-a.bin",
                                      b_path = dir + "/ios32-mmap-b.bin";
                    for (const std::string& p : {a_path, b_path}) {
                        if (FILE* f = ::fopen(p.c_str(), "wb")) {
                            const char zeros[64] = {};
                            ::fwrite(zeros, 1, sizeof zeros, f);
                            ::fclose(f);
                        }
                    }
                    const uint32_t pa = scratch + 0x1D40, pb = scratch + 0x1DC0;
                    memcpy(memory.host(pa), a_path.c_str(), a_path.size() + 1);
                    memcpy(memory.host(pb), b_path.c_str(), b_path.size() + 1);
                    const uint32_t fa = call("_open", {pa, 2}), fb = call("_open", {pb, 2});
                    const uint32_t ma = call("_mmap", {0, 64, 3, 1, fa, 0, 0});
                    const uint32_t mb = call("_mmap", {0, 64, 3, 1, fb, 0, 0});
                    if (ma && mb && ma != 0xFFFFFFFFu && mb != 0xFFFFFFFFu) {
                        memcpy(memory.host(ma), "AB", 2);
                        memcpy(memory.host(mb), "CD", 2);
                    }
                    const uint32_t fa2 = call("_open", {pa, 0});
                    const uint32_t ma2 = call("_mmap", {0, 64, 1, 1, fa2, 0, 0});
                    char b_now[2] = {1, 1};
                    if (FILE* f = ::fopen(b_path.c_str(), "rb")) {
                        if (::fread(b_now, 1, 2, f) != 2) b_now[0] = 1;
                        ::fclose(f);
                    }
                    num("a second mapping of a file sees the first's bytes, and another file is left",
                        ma2 && ma2 != 0xFFFFFFFFu && memcmp(memory.host(ma2), "AB", 2) == 0 &&
                            b_now[0] == 0);
                    for (uint32_t m : {ma, mb, ma2}) call("_munmap", {m, 64});
                    for (uint32_t f : {fa, fb, fa2}) call("_close", {f});
                    ::remove(a_path.c_str());
                    ::remove(b_path.c_str());
                }
                // A ring buffer's mirror, made the way TPCircularBuffer makes
                // it: twice the length allocated, the upper half given back,
                // the lower half remapped there with copy FALSE. A write
                // through either half is read through the other; and once the
                // upper half is given back it no longer follows the lower, so
                // the next hand-out of those addresses is nobody's view.
                {
                    const uint32_t cell = scratch + 0x1E80;
                    const uint32_t len = 0x10000;
                    uint32_t mirrored = 0;
                    if (call("_vm_allocate", {0, cell, 2 * len, 1}) == 0) {
                        const uint32_t base = memory.read<uint32_t>(cell);
                        call("_vm_deallocate", {0, base + len, len});
                        memory.write<uint32_t>(cell + 4, base + len);
                        const uint32_t kr = call("_vm_remap", {0, cell + 4, len, 0, 0, 0, base, 0,
                                                               cell + 8, cell + 12, 1});
                        if (kr == 0 && memory.read<uint32_t>(cell + 4) == base + len) {
                            memory.write<uint32_t>(base + 16, 0x1234ABCDu);
                            const bool seen = memory.read<uint32_t>(base + len + 16) == 0x1234ABCDu;
                            memory.write<uint32_t>(base + len + 32, 0x55AA55AAu);
                            const bool back = memory.read<uint32_t>(base + 32) == 0x55AA55AAu;
                            call("_vm_deallocate", {0, base + len, len});
                            memory.write<uint32_t>(base + 48, 0x77u);
                            const bool apart = memory.read<uint32_t>(base + len + 48) != 0x77u;
                            mirrored = seen && back && apart;
                        }
                        call("_vm_deallocate", {0, base, len});
                    }
                    num("a ring buffer's mirror is its pages, and lets go when given back", mirrored);
                }
                // A __block variable moved to the heap runs its own copy
                // helper over the copy, (copy, original): the helper here is
                // strcat, so the copy's first word "XY" becomes "XYXY".
                {
                    const uint32_t byref = scratch + 0x1C00, slot = scratch + 0x1C40;
                    memset(memory.host(byref), 0, 0x40);
                    memcpy(memory.host(byref), "XY", 2);
                    memory.write<uint32_t>(byref + 4, byref);
                    memory.write<uint32_t>(byref + 8, 1u << 25);  // BLOCK_BYREF_HAS_COPY_DISPOSE
                    memory.write<uint32_t>(byref + 12, 28);
                    memory.write<uint32_t>(byref + 16, loader.trapForSymbol("_strcat"));
                    call("__Block_object_assign", {slot, byref, 8});
                    const uint32_t moved = memory.read<uint32_t>(slot);
                    num("a moved __block runs its copy helper",
                        moved && moved != byref &&
                            memcmp(memory.host(moved), "XYXY", 5) == 0);
                    // And a block made inside the heap block captures the
                    // variable through the heap copy itself: that is the same
                    // variable, not one to move again.
                    // (strcat's NUL landed on the low byte of the copy's
                    // forwarding word; a real helper leaves the header alone.)
                    const uint32_t inner = scratch + 0x1C48;
                    if (moved) memory.write<uint32_t>(moved + 4, moved);
                    call("__Block_object_assign", {inner, moved, 8});
                    num("a heap __block captured again is the same variable",
                        moved && memory.read<uint32_t>(inner) == moved &&
                            memory.read<uint32_t>(byref + 4) == moved);
                }
            }

            // ---- time: the reentrant conversions, into the caller's cell.
            // 2009-02-13 23:31:30 UTC, the day the clock read 1234567890.
            const uint32_t when = scratch + 0x100, cell = scratch + 0x200;
            memory.write<uint32_t>(when, 1234567890u);
            off("gmtime_r answers its cell", call("_gmtime_r", {when, cell}));
            words("gmtime_r fields", cell, 10);
            auto zoneOf = [&](uint32_t at) {
                const uint32_t name = memory.read<uint32_t>(at + 40);
                return name ? std::string(reinterpret_cast<const char*>(memory.host(name))) : std::string("(null)");
            };
            printf("  %-34s  %s\n", "gmtime_r's zone", zoneOf(cell).c_str());
            off("gmtime_r with no cell", call("_gmtime_r", {when, 0}));
            // Before 1970: time_t is a signed long on the guest.
            memory.write<uint32_t>(when, static_cast<uint32_t>(-86400));
            call("_gmtime_r", {when, cell});
            words("gmtime_r of a day before 1970", cell, 6);
            memory.write<uint32_t>(when, 1234567890u);
            // localtime_r in UTC, so the answer does not depend on the Mac.
            setenv("TZ", "UTC", 1);
            tzset();
            off("localtime_r answers its cell", call("_localtime_r", {when, cell}));
            words("localtime_r fields", cell, 10);
            printf("  %-34s  %s\n", "localtime_r's zone", zoneOf(cell).c_str());

            // ---- rand_r: the caller's own state, stepped and written back.
            const uint32_t seed = scratch + 0x300;
            memory.write<uint32_t>(seed, 1);
            num("rand_r from 1", call("_rand_r", {seed}));
            num("rand_r's state after", memory.read<uint32_t>(seed));
            num("rand_r with no state", call("_rand_r", {0}));

            // ---- the small libc ones from the top of the survey's list
            auto put = [&](uint32_t at, const char* text) {
                memcpy(memory.host(at), text, strlen(text) + 1);
                return at;
            };
            auto str = [&](uint32_t at) -> std::string {
                return at && at != 0xDEADBEEFu
                           ? std::string(reinterpret_cast<const char*>(memory.host(at)))
                           : std::string("(null)");
            };
            auto say = [&](const char* what, const std::string& v) {
                printf("  %-34s  %s\n", what, v.c_str());
            };
            num("getgid", call("_getgid", {}));
            num("getegid", call("_getegid", {}));
            // The next stretch of the list.
            say("getlogin", str(call("_getlogin", {})));
            num("fnmatch(*.png, a.png)", call("_fnmatch", {put(scratch + 0x1000, "*.png"),
                                                            put(scratch + 0x1020, "a.png"), 0}));
            num("fnmatch(*.png, a.jpg)", call("_fnmatch", {scratch + 0x1000,
                                                            put(scratch + 0x1020, "a.jpg"), 0}));
            num("mbstowcs(nihongo) count", call("_mbstowcs", {0, put(scratch + 0x1000, "\xe6\x97\xa5\xe6\x9c\xac"), 0}));
            {
                const uint32_t w1 = scratch + 0x1400, w2 = scratch + 0x1440;
                for (uint32_t i = 0; i < 4; ++i) {
                    memory.write<uint32_t>(w1 + 4 * i, 'a' + i);
                    memory.write<uint32_t>(w2 + 4 * i, 'a' + i + (i == 3));
                }
                num("wmemcmp(abcd, abce, 3)", call("_wmemcmp", {w1, w2, 3}));
                num("wmemcmp(abcd, abce, 4) < 0", (int32_t)call("_wmemcmp", {w1, w2, 4}) < 0);
                memory.write<uint64_t>(scratch + 0x1480, 0xFFFFFFFFull);
                call("_OSAtomicAdd64", {1, 0, scratch + 0x1480});
                say("OSAtomicAdd64(1) over 0xffffffff",
                    std::to_string(memory.read<uint64_t>(scratch + 0x1480)));
                // GCC's __sync builtins, out of line: which value each form
                // answers, and that the narrow ones touch only their own bytes.
                {
                    const uint32_t c = scratch + 0x14A0;
                    memory.write<uint32_t>(c, 10);
                    const uint32_t fa = call("___sync_fetch_and_add_4", {c, 5});
                    const uint32_t af = call("___sync_add_and_fetch_4", {c, 5});
                    const uint32_t cas_no = call("___sync_bool_compare_and_swap_4", {c, 99, 1});
                    const uint32_t cas_val = call("___sync_val_compare_and_swap_4", {c, 20, 7});
                    const uint32_t ts = call("___sync_lock_test_and_set_4", {c, 3});
                    say("__sync_4 fetch_and_add, add_and_fetch, failed bool cas, val cas, "
                        "test_and_set, final",
                        std::to_string(fa) + " " + std::to_string(af) + " " +
                            std::to_string(cas_no) + " " + std::to_string(cas_val) + " " +
                            std::to_string(ts) + " " + std::to_string(memory.read<uint32_t>(c)));
                    memory.write<uint32_t>(c, 0x11223344);
                    call("___sync_fetch_and_or_1", {c + 1, 0x80});
                    call("___sync_sub_and_fetch_2", {c + 2, 0x0022});
                    call("___sync_lock_release_1", {c});
                    char hex[16];
                    snprintf(hex, sizeof hex, "%#x", memory.read<uint32_t>(c));
                    say("__sync_1 and _2 on their own bytes", hex);
                }
                // A mutex attribute object keeps the type it was given, which
                // pthread_mutex_init reads back to decide whether another
                // context's unlock may release the mutex.
                {
                    const uint32_t at = scratch + 0x14C0, out = scratch + 0x14D0;
                    call("_pthread_mutexattr_init", {at});
                    call("_pthread_mutexattr_gettype", {at, out});
                    const uint32_t fresh = memory.read<uint32_t>(out);
                    call("_pthread_mutexattr_settype", {at, 2});
                    call("_pthread_mutexattr_gettype", {at, out});
                    const uint32_t set = memory.read<uint32_t>(out);
                    const uint32_t bad = call("_pthread_mutexattr_settype", {at, 7});
                    say("mutexattr type fresh, after settype(RECURSIVE), settype(7)",
                        std::to_string(fresh) + " " + std::to_string(set) + " " +
                            std::to_string(bad));
                }
                const uint32_t wbuf = scratch + 0x1500, wfmt = scratch + 0x1580;
                const char* f = "n=%d";
                for (uint32_t i = 0; i <= strlen(f); ++i) memory.write<uint32_t>(wfmt + 4 * i, (uint8_t)f[i]);
                num("swprintf(n=%d, 42) length", call("_swprintf", {wbuf, 16, wfmt, 42}));
                std::string back;
                for (uint32_t p = wbuf; memory.read<uint32_t>(p); p += 4) back.push_back((char)memory.read<uint32_t>(p));
                say("swprintf's text", back);
            }
            say("zError(-3)", str(call("_zError", {(uint32_t)-3})));
            {
                // compiler-rt's checked multiply, one that fits and one that
                // does not.
                const uint32_t ov = scratch + 0x1490;
                const uint32_t lo = call("___mulodi4", {6, 0, 7, 0, ov});
                const uint32_t ov1 = memory.read<uint32_t>(ov);
                call("___mulodi4", {0, 0x40000000u, 4, 0, ov});
                say("__mulodi4 6*7, then 2^62*4",
                    std::to_string(lo) + " " + std::to_string(ov1) + " " + std::to_string(memory.read<uint32_t>(ov)));
                const uint8_t mac[6] = {0x00, 0x1b, 0x63, 0xaa, 0x0f, 0xff};
                memcpy(memory.host(scratch + 0x14a0), mac, 6);
                say("ether_ntoa", str(call("_ether_ntoa", {scratch + 0x14a0})));
                say("alGetString(AL_VERSION)", str(call("_alGetString", {0xB002})));
                say("alGetString(AL_INVALID_ENUM)", str(call("_alGetString", {0xA002})));
                say("alGetString(AL_VENDOR), (AL_RENDERER)",
                    str(call("_alGetString", {0xB001})) + ", " + str(call("_alGetString", {0xB003})));
                say("alGetString(AL_EXTENSIONS)", str(call("_alGetString", {0xB004})));
                {
                    // An enum it has no string for: a null, and AL_INVALID_ENUM
                    // for the next alGetError, which is the AL bridge's to
                    // answer -- and then nothing.
                    const uint32_t none = call("_alGetString", {0x1234});
                    std::string aerr;
                    std::string errs;
                    for (int i = 0; i < 2; ++i) {
                        probe.cpu().r[0] = 0xDEADBEEFu;
                        bridge.al().call("_alGetError", probe, memory, &aerr);
                        char b[16];
                        snprintf(b, sizeof b, " %#x", probe.cpu().r[0]);
                        errs += b;
                    }
                    say("alGetString(0x1234), alGetError twice", (none ? std::string("a string") : "null") + errs);
                }
                // Of a device (any token: the libc bridge answers the list
                // for one), and of none, which iOS answers with a null.
                say("alcGetString(ALC_EXTENSIONS)", str(call("_alcGetString", {1, 0x1006})));
                say("alcGetString(ALC_EXTENSIONS) of no device",
                    call("_alcGetString", {0, 0x1006}) ? "a list" : "null");
                say("alcGetString(ALC_DEFAULT_DEVICE_SPECIFIER)", str(call("_alcGetString", {0, 0x1004})));
                say("SCErrorString(0)", str(call("_SCErrorString", {0})));
                num("getchar at no console is EOF", call("_getchar", {}) == 0xFFFFFFFFu);
            }
            {
                // The stretch after it: string copies, the C locale's wide
                // conversions, the environment, the generic atomics and a
                // LIFO queue.
                const uint32_t d = scratch + 0x1800;
                const uint32_t end = call("_stpcpy", {d, put(scratch + 0x1000, "abc")});
                num("stpcpy answers the terminator", end - d);
                put(scratch + 0x1000, "abcdef");
                call("_swab", {scratch + 0x1000, d, 6});
                say("swab of abcdef", std::string(reinterpret_cast<const char*>(memory.host(d)), 6));
                const uint32_t wc = scratch + 0x1840;
                num("mbrtowc of x", call("_mbrtowc", {wc, put(scratch + 0x1000, "x"), 1, 0}));
                num("mbrtowc's character", memory.read<uint32_t>(wc));
                const uint32_t src_at = scratch + 0x1844;
                memory.write<uint32_t>(src_at, put(scratch + 0x1000, "hi"));
                num("mbsrtowcs of hi", call("_mbsrtowcs", {scratch + 0x1860, src_at, 8, 0}));
                num("mbsrtowcs leaves no source", memory.read<uint32_t>(src_at));
                call("_putenv", {put(scratch + 0x1880, "IOS32_PUTENV=yes")});
                say("getenv after putenv", str(call("_getenv", {put(scratch + 0x1000, "IOS32_PUTENV")})));
                const uint32_t at = scratch + 0x18c0, want = at + 8, give = at + 16;
                memory.write<uint64_t>(at, 5);
                memory.write<uint64_t>(want, 4);
                memory.write<uint64_t>(give, 9);
                const uint32_t miss = call("___atomic_compare_exchange", {8, at, want, give, 5, 5});
                const uint32_t hit = call("___atomic_compare_exchange", {8, at, want, give, 5, 5});
                say("__atomic_compare_exchange miss, hit, value",
                    std::to_string(miss) + " " + std::to_string(hit) + " " + std::to_string(memory.read<uint64_t>(at)));
                const uint32_t q = scratch + 0x1900, e1 = q + 16, e2 = q + 32;
                memset(memory.host(q), 0, 48);
                call("_OSAtomicEnqueue", {q, e1, 4});
                call("_OSAtomicEnqueue", {q, e2, 4});
                const uint32_t first = call("_OSAtomicDequeue", {q, 4});
                const uint32_t second = call("_OSAtomicDequeue", {q, 4});
                num("OSAtomicDequeue is last in, first out", first == e2 && second == e1);
                num("OSAtomicDequeue of none", call("_OSAtomicDequeue", {q, 4}));
                num("valloc is page aligned", (call("_valloc", {100}) & 0xFFF) == 0);
                num("__fpclassify(1.0) is FP_NORMAL", call("___fpclassify", {0, 0x3FF00000u}));
                num("__isnanf(nan)", call("___isnanf", {0x7FC00000u}));
                say("cabsf(3, 4)", std::to_string(call("_cabsf", {0x40400000u, 0x40800000u})));
                num("getrlimit(NOFILE)", call("_getrlimit", {8, scratch + 0x1940}));
                num("its soft limit is set", memory.read<uint64_t>(scratch + 0x1940) > 0);
                num("argc", memory.read<uint32_t>(call("__NSGetArgc", {})));
                num("bootstrap_look_up is refused", call("_bootstrap_look_up", {0x707, put(scratch + 0x1000, "x"), d}));
                // nftw over a directory of two, once with a callback that
                // answers non-zero at once and once with one that answers zero.
                // Both callbacks are traps, which callGuest runs only once the
                // session has taken one trap through the ordinary door.
                {
                    Interpreter warm(img, memory, loader);
                    warm.cpu().sp() = scratch + 0xE000;
                    StopReason r = warm.call(loader.trapForSymbol("_getpid"), {}, 64);
                    if (r == StopReason::ImportTrap) bridge.dispatch(warm, warm.stopImport());
                }
                char dir[] = "/tmp/ios32_nftw_XXXXXX";
                if (mkdtemp(dir)) {
                    const std::string sub = std::string(dir) + "/sub";
                    mkdir(sub.c_str(), 0755);
                    if (FILE* fp = fopen((sub + "/f").c_str(), "w")) fclose(fp);
                    const uint32_t root = put(scratch + 0x1000, dir);
                    num("nftw stops with the callback's answer",
                        call("_nftw", {root, loader.trapForSymbol("_strlen"), 4, 0x04}) == strlen(dir) + 6);
                    num("nftw walks to the end", call("_nftw", {root, loader.trapForSymbol("_isatty"), 4, 0x01}));
                    unlink((sub + "/f").c_str());
                    rmdir(sub.c_str());
                    rmdir(dir);
                }
                const std::string tmp = str(call("_tmpnam", {0}));
                num("tmpnam names something not yet there", tmp.find("/tmp.") != std::string::npos &&
                                                               access(tmp.c_str(), F_OK) != 0);
                const uint32_t he = call("_getipnodebyname", {put(scratch + 0x1000, "localhost"), 2, 0, d});
                const uint32_t addr0 = he ? memory.read<uint32_t>(memory.read<uint32_t>(he + 16)) : 0;
                say("getipnodebyname(localhost)",
                    he ? std::to_string(memory.read<uint32_t>(he + 12)) + " " +
                             std::to_string(memory.read<uint8_t>(addr0)) + "." + std::to_string(memory.read<uint8_t>(addr0 + 3))
                       : "(none)");
                call("_freehostent", {he});
            }
            {
                // OpenAL's read-backs and vector forms, on the framework, with
                // a context current as a guest would have one.
                auto al = [&](const char* sym, std::initializer_list<uint32_t> regs) {
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().sp() = scratch + 0xF000;
                    uint32_t i = 0;
                    for (uint32_t v : regs) {
                        if (i < 4) probe.cpu().r[i] = v;
                        else memory.write<uint32_t>(probe.cpu().sp() + (i - 4) * 4, v);
                        ++i;
                    }
                    std::string serr;
                    if (!bridge.al().call(sym, probe, memory, &serr)) {
                        printf("  %-34s  declined: %s\n", sym, serr.c_str());
                        return 0xDEADBEEFu;
                    }
                    return probe.cpu().r[0];
                };
                // Two calls before there is a device or a context, as an engine
                // that sets its volumes first makes them. What they raise is no
                // context's, and the first alGetError in the context made after
                // them has nothing to say.
                al("_alSourcef", {0, 0x100A /* AL_GAIN */, 0x3f800000u /* 1.0f */});
                al("_alSourcef", {0, 0x100A /* AL_GAIN */, 0x3f000000u /* 0.5f */});
                const uint32_t dev = al("_alcOpenDevice", {0});
                const uint32_t ctx = dev ? al("_alcCreateContext", {dev, 0}) : 0;
                num("an AL context is current", ctx && al("_alcMakeContextCurrent", {ctx}));
                {
                    const uint32_t first = scratch + 0x1a30;
                    al("_alGenBuffers", {1, first});
                    num("alGetError in a first context", al("_alGetError", {}));
                    al("_alDeleteBuffers", {1, first});
                }
                num("alGetInteger(AL_DISTANCE_MODEL)", al("_alGetInteger", {0xD000}));
                const uint32_t sos = al("_alGetFloat", {0xC003});
                float sos_f;
                memcpy(&sos_f, &sos, 4);
                num("alGetFloat(AL_SPEED_OF_SOUND) x10", static_cast<uint32_t>(sos_f * 10 + 0.5f));
                al("_alGetDouble", {0xC000});
                const uint64_t df_bits = probe.cpu().r[0] | (uint64_t(probe.cpu().r[1]) << 32);
                double df;
                memcpy(&df, &df_bits, 8);
                num("alGetDouble(AL_DOPPLER_FACTOR) is one", df == 1.0);
                const uint32_t names = scratch + 0x1a00, iv = scratch + 0x1a10;
                al("_alGenSources", {2, names});
                memory.write<uint32_t>(iv, 1);
                al("_alSourceiv", {memory.read<uint32_t>(names), 0x1007 /* AL_LOOPING */, iv});
                memory.write<uint32_t>(iv, 0);
                al("_alGetSourceiv", {memory.read<uint32_t>(names), 0x1007, iv});
                num("alSourceiv then alGetSourceiv", memory.read<uint32_t>(iv));
                al("_alSource3i", {memory.read<uint32_t>(names), 0x1004 /* AL_POSITION */, 1, 2, 3});
                al("_alGetSource3f", {memory.read<uint32_t>(names), 0x1004, iv, iv + 4, iv + 8});
                printf("  %-34s  %g %g %g\n", "alSource3i then alGetSource3f", memory.read<float>(iv),
                       memory.read<float>(iv + 4), memory.read<float>(iv + 8));
                // A second of silence for both, since a source with nothing
                // queued stays AL_INITIAL whatever it is told.
                const uint32_t buf_name = scratch + 0x1a20, pcm = scratch + 0x2000;
                memset(memory.host(pcm), 0, 0x4000);
                al("_alGenBuffers", {1, buf_name});
                al("_alBufferData", {memory.read<uint32_t>(buf_name), 0x1101 /* MONO16 */, pcm, 0x4000, 8192});
                for (uint32_t k = 0; k < 2; ++k)
                    al("_alSourcei", {memory.read<uint32_t>(names + 4 * k), 0x1009 /* AL_BUFFER */,
                                      memory.read<uint32_t>(buf_name)});
                al("_alSourcePlayv", {2, names});
                al("_alGetSourcei", {memory.read<uint32_t>(names + 4), 0x1010 /* AL_SOURCE_STATE */, iv});
                num("alSourcePlayv: the second's state", memory.read<uint32_t>(iv));
                al("_alSourceStopv", {2, names});
                al("_alGetSourcei", {memory.read<uint32_t>(names + 4), 0x1010 /* AL_SOURCE_STATE */, iv});
                num("alSourceStopv: the second's state", memory.read<uint32_t>(iv));
                num("no AL error on the way", al("_alGetError", {}));
                // A buffer of sound from nowhere -- a guest's decode that
                // failed -- is OpenAL's AL_INVALID_VALUE and not the end of
                // the guest's call.
                num("alBufferData of nothing is AL_INVALID_VALUE",
                    al("_alBufferData", {memory.read<uint32_t>(buf_name), 0x1101, 0, 0x4000, 8192}) != 0xDEADBEEFu
                        ? al("_alGetError", {}) : 0);
                {
                    // alcGetProcAddress by a name the library has, which is a
                    // trap the call comes back through, the same one each
                    // time; and by what is no entry point of OpenAL's -- a
                    // string holding one control character, and a C function
                    // of another library -- which the library answers NULL.
                    const uint32_t asked = scratch + 0x1a40;
                    auto proc = [&](const char* sym, const char* name) {
                        memcpy(memory.host(asked), name, strlen(name) + 1);
                        return sym[3] == 'c' ? al(sym, {dev, asked}) : al(sym, {asked});
                    };
                    const uint32_t known = proc("_alcGetProcAddress", "alBufferDataStatic");
                    num("alcGetProcAddress of an extension",
                        known && known != 0xDEADBEEFu &&
                            proc("_alGetProcAddress", "alBufferDataStatic") == known);
                    num("...of a control character", proc("_alcGetProcAddress", "\t"));
                    num("...of another library's", proc("_alGetProcAddress", "printf"));
                    num("...of nothing", proc("_alcGetProcAddress", ""));
                }
                {
                    // A listener gain of zero is silence. The framework refuses
                    // a zero (minus infinity decibels) without a word and plays
                    // on at the gain before it, so this is measured rather than
                    // read back: Apple's output capturer hears what the current
                    // context rendered. First a gain of a thousandth, so the
                    // capturer is shown to hear at all -- a sawtooth at -75 dB --
                    // then zero after it, which without the bridge's answer
                    // goes on at that thousandth.
                    using Prep = void (*)(unsigned, int, int);
                    using Go = void (*)();
                    using Avail = int (*)();
                    using Take = void (*)(void*, int);
                    using GetProc = void* (*)(void*, const char*);
                    auto get_proc = (GetProc)dlsym(RTLD_DEFAULT, "alcGetProcAddress");
                    auto prep = get_proc ? (Prep)get_proc(nullptr, "alcOutputCapturerPrepare") : nullptr;
                    auto start = get_proc ? (Go)get_proc(nullptr, "alcOutputCapturerStart") : nullptr;
                    auto stop = get_proc ? (Go)get_proc(nullptr, "alcOutputCapturerStop") : nullptr;
                    auto avail = get_proc ? (Avail)get_proc(nullptr, "alcOutputCapturerAvailableSamples") : nullptr;
                    auto take = get_proc ? (Take)get_proc(nullptr, "alcOutputCapturerSamples") : nullptr;
                    auto peak_over = [&](int ms) {
                        int16_t frames[2048 * 2];
                        int peak = 0;
                        for (int t = 0; t < ms; t += 10) {
                            usleep(10000);
                            for (int n = avail(); n > 0;) {
                                const int k = std::min(n, 2048);
                                take(frames, k);
                                for (int i = 0; i < k * 2; ++i) peak = std::max(peak, std::abs(int(frames[i])));
                                n -= k;
                            }
                        }
                        return peak;
                    };
                    if (prep && start && stop && avail && take) {
                        prep(44100, 0x1103 /* AL_FORMAT_STEREO16 */, 44100);
                        start();
                        const uint32_t tone_name = scratch + 0x1a30, tone_src = scratch + 0x1a34;
                        for (uint32_t i = 0; i < 0x2000; ++i)
                            memory.write<int16_t>(pcm + 2 * i, int16_t((i * 40) % 2000 * 6 - 6000));
                        al("_alGenBuffers", {1, tone_name});
                        al("_alBufferData", {memory.read<uint32_t>(tone_name), 0x1101 /* MONO16 */, pcm, 0x4000, 22050});
                        al("_alGenSources", {1, tone_src});
                        al("_alSourcei", {memory.read<uint32_t>(tone_src), 0x1009 /* AL_BUFFER */,
                                          memory.read<uint32_t>(tone_name)});
                        auto heard_at = [&](float gain) {
                            uint32_t bits;
                            memcpy(&bits, &gain, 4);
                            al("_alListenerf", {0x100A /* AL_GAIN */, bits});
                            peak_over(40);
                            al("_alSourcePlay", {memory.read<uint32_t>(tone_src)});
                            const int peak = peak_over(400);
                            al("_alSourceStop", {memory.read<uint32_t>(tone_src)});
                            return peak;
                        };
                        num("a listener gain of a thousandth is heard", heard_at(0.001f) > 0);
                        num("...and one of zero after it is not", heard_at(0.0f) == 0);
                        al("_alGetListenerf", {0x100A, iv});
                        num("...and reads back as the zero it was", memory.read<uint32_t>(iv));
                        stop();
                        al("_alListenerf", {0x100A, 0x3f800000u /* 1.0f */});
                        al("_alDeleteSources", {1, tone_src});
                        al("_alDeleteBuffers", {1, tone_name});
                        num("no AL error from the gains", al("_alGetError", {}));
                        // The deletes above asked OpenAL afterwards which names
                        // were gone, and the framework's alIsSource raises
                        // AL_INVALID_NAME for each; a delete of nothing is
                        // still the guest's own error.
                        memory.write<uint32_t>(iv, 0xFFFFu);
                        al("_alDeleteSources", {1, iv});
                        num("...and a delete of no source is the guest's error", al("_alGetError", {}));
                    } else {
                        printf("  %-34s  no output capturer\n", "a listener gain of zero");
                    }
                }
                // An error the bridge's attribution read out on the way into the
                // next call is still the guest's to ask for, once.
                al("_alSourcef", {0xFFFFu, 0x100A /* AL_GAIN */, 0x3f800000u /* 1.0f */});
                al("_alGetInteger", {0xD000});
                num("alGetError after a bad name and one call more", al("_alGetError", {}));
                num("...and asked again", al("_alGetError", {}));
                const uint32_t list = call("_alcGetString", {0, 0x1005});
                const size_t named = list ? strlen(reinterpret_cast<const char*>(memory.host(list))) : 0;
                num("alcGetString's device list ends twice",
                    list && named && memory.read<uint8_t>(list + named) == 0 &&
                        memory.read<uint8_t>(list + named + 1) == 0);
                // What is no context is refused and changes nothing: a word
                // that was never a token of OpenAL's (a guest handed over the
                // context it draws with), the device's own token, and a
                // context that has been destroyed. The context that was
                // current stays current, its sources still answer, and the
                // refusal is ALC's to report, once each.
                al("_alcGetError", {dev});
                num("alcMakeContextCurrent(a stranger)", al("_alcMakeContextCurrent", {0x00C0FFEEu}) & 0xFF);
                num("...the context still current", ctx && al("_alcGetCurrentContext", {}) == ctx);
                {
                    const uint32_t once = al("_alcGetError", {dev});
                    printf("  %-34s  %u %u\n", "...alcGetError after it, twice", once,
                           al("_alcGetError", {dev}));
                }
                al("_alSourceStop", {memory.read<uint32_t>(names)});
                num("...a source stopped after it", al("_alGetError", {}));
                {
                    const uint32_t made = al("_alcMakeContextCurrent", {dev}) & 0xFF;
                    const uint32_t still = ctx && al("_alcGetCurrentContext", {}) == ctx;
                    printf("  %-34s  %u %u %u\n", "alcMakeContextCurrent(the device)", made, still,
                           al("_alcGetError", {dev}));
                }
                {
                    const uint32_t gone = dev ? al("_alcCreateContext", {dev, 0}) : 0;
                    if (gone) al("_alcDestroyContext", {gone});
                    const uint32_t made = gone ? al("_alcMakeContextCurrent", {gone}) & 0xFF : 0xFF;
                    const uint32_t still = ctx && al("_alcGetCurrentContext", {}) == ctx;
                    printf("  %-34s  %u %u %u\n", "alcMakeContextCurrent(one destroyed)", made, still,
                           al("_alcGetError", {dev}));
                }
                num("no AL error from the refusals", al("_alGetError", {}));
                // Two contexts with a source in each, and the one that is not
                // current destroyed. It takes its own source and nothing of
                // the other's: the context that was current is current, its
                // source is a source and plays, and neither AL nor ALC has an
                // error for the guest. Destroyed a second time it is no
                // context: nothing changes and ALC says so, once.
                {
                    const uint32_t theirs = scratch + 0x1a40;
                    const uint32_t mine = memory.read<uint32_t>(names);
                    const uint32_t other = dev ? al("_alcCreateContext", {dev, 0}) : 0;
                    memory.write<uint32_t>(theirs, 0);
                    if (other) al("_alcMakeContextCurrent", {other});
                    if (other) al("_alGenSources", {1, theirs});
                    al("_alcMakeContextCurrent", {ctx});
                    const uint32_t made = other && memory.read<uint32_t>(theirs) &&
                                          memory.read<uint32_t>(theirs) != mine;
                    al("_alGetError", {});
                    al("_alcGetError", {dev});
                    if (other) al("_alcDestroyContext", {other});
                    {
                        const uint32_t still = ctx && al("_alcGetCurrentContext", {}) == ctx;
                        const uint32_t err = al("_alGetError", {});
                        printf("  %-34s  %u %u %u %u\n", "alcDestroyContext of another context", made,
                               still, err, al("_alcGetError", {dev}));
                    }
                    {
                        const uint32_t is = al("_alIsSource", {mine}) & 0xFF;
                        al("_alSourcePlay", {mine});
                        al("_alGetSourcei", {mine, 0x1010 /* AL_SOURCE_STATE */, iv});
                        printf("  %-34s  %u %u %u\n", "...the source of the one that stays", is,
                               memory.read<uint32_t>(iv), al("_alGetError", {}));
                        al("_alSourceStop", {mine});
                    }
                    // The framework's alIsSource raises AL_INVALID_NAME for a
                    // name that is none, and here the question is the guest's.
                    num("...and the source of the one destroyed",
                        al("_alIsSource", {memory.read<uint32_t>(theirs)}) & 0xFF);
                    al("_alGetError", {});
                    if (other) al("_alcDestroyContext", {other});
                    {
                        const uint32_t still = ctx && al("_alcGetCurrentContext", {}) == ctx;
                        const uint32_t once = al("_alcGetError", {dev});
                        printf("  %-34s  %u %u %u %u\n", "a second alcDestroyContext of it", still, once,
                               al("_alcGetError", {dev}), al("_alGetError", {}));
                    }
                }
                al("_alDeleteSources", {2, names});
                al("_alDeleteBuffers", {1, buf_name});
                // And no token at all is no context current, as it always was.
                {
                    const uint32_t made = al("_alcMakeContextCurrent", {0}) & 0xFF;
                    printf("  %-34s  %u %u\n", "alcMakeContextCurrent(none)", made,
                           al("_alcGetCurrentContext", {}));
                }
                // A device closed with a context still on it takes the
                // context with it, and a guest that destroys that context
                // afterwards -- a teardown in the wrong order -- destroys
                // nothing.
                {
                    const uint32_t last = dev ? al("_alcCreateContext", {dev, 0}) : 0;
                    if (ctx) al("_alcDestroyContext", {ctx});
                    const uint32_t closed = dev ? al("_alcCloseDevice", {dev}) & 0xFF : 0xFF;
                    if (last) al("_alcDestroyContext", {last});
                    printf("  %-34s  %u %u\n", "alcDestroyContext after its device", closed,
                           last ? al("_alcGetError", {0}) : 0xFF);
                }
            }
            {
                // NSDecimal by hand, as the guest's bitfields lay it out: the
                // exponent in the low byte, the length in the next four bits,
                // compact at bit 13, then the digits. 15 and 2.5.
                const uint32_t x = scratch + 0x1b00, y = x + 20, z = x + 40;
                memset(memory.host(x), 0, 60);
                memory.write<uint32_t>(x, 0x2100);
                memory.write<uint16_t>(x + 4, 15);
                memory.write<uint32_t>(y, 0x21FF);
                memory.write<uint16_t>(y + 4, 25);
                auto text = [&](uint32_t d) {
                    const uint32_t h = call("_NSDecimalString", {d, 0});
                    char buf[64] = "(none)";
                    if (h && h != 0xDEADBEEFu)
                        CFStringGetCString((CFStringRef)bridge.objectFor(h), buf, sizeof buf, kCFStringEncodingUTF8);
                    return std::string(buf);
                };
                num("NSDecimalAdd", call("_NSDecimalAdd", {z, x, y, 0}));
                say("15 + 2.5", text(z));
                call("_NSDecimalDivide", {z, x, y, 0});
                say("15 / 2.5", text(z));
                call("_NSDecimalPower", {z, y, 2, 0});
                say("2.5 ^ 2", text(z));
                call("_NSDecimalMultiplyByPowerOf10", {z, y, static_cast<uint32_t>(-1), 0});
                say("2.5 x 10^-1", text(z));
                num("NSDecimalCompare(15, 2.5)", call("_NSDecimalCompare", {x, y}));
                num("NSDecimalDivide by zero", call("_NSDecimalDivide", {z, x, z + 40, 0}));
            }
            {
                // An audio sample buffer: a description made through the
                // bridge from the guest's ASBD, a hundred stereo 16-bit frames
                // made here, and the list the guest reads them through.
                const uint32_t asbd = scratch + 0x1c00, out = scratch + 0x1c40;
                const double rate = 44100.0;
                memcpy(memory.host(asbd), &rate, 8);
                const uint32_t fields[8] = {'lpcm', 12, 4, 1, 4, 2, 16, 0};
                memcpy(memory.host(asbd + 8), fields, 32);
                num("CMAudioFormatDescriptionCreate",
                    call("_CMAudioFormatDescriptionCreate", {0, asbd, 0, 0, 0, 0, 0, out}));
                auto desc = (CMAudioFormatDescriptionRef)bridge.objectFor(memory.read<uint32_t>(out));
                CMBlockBufferRef bb = nullptr;
                CMSampleBufferRef sb = nullptr;
                uint8_t pcm[400];
                for (int i = 0; i < 400; ++i) pcm[i] = static_cast<uint8_t>(i);
                if (desc &&
                    CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, 400, nullptr, nullptr, 0, 400,
                                                       kCMBlockBufferAssureMemoryNowFlag, &bb) == noErr &&
                    CMBlockBufferReplaceDataBytes(pcm, bb, 0, 400) == noErr)
                    CMAudioSampleBufferCreateWithPacketDescriptions(nullptr, bb, true, nullptr, nullptr, desc,
                                                                    100, kCMTimeZero, nullptr, &sb);
                const uint32_t sbh = sb ? bridge.handleFor((void*)sb) : 0;
                const uint32_t needed = scratch + 0x1c50, list = scratch + 0x1c60, block = scratch + 0x1c90;
                num("GetAudioBufferList's size, asked first",
                    call("_CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer",
                         {sbh, needed, 0, 0, 0, 0, 0, 0}));
                num("...is one buffer's worth", memory.read<uint32_t>(needed));
                num("GetAudioBufferList",
                    call("_CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer",
                         {sbh, 0, list, 64, 0, 0, 0, block}));
                const uint32_t data = memory.read<uint32_t>(list + 12);
                printf("  %-34s  %u %u %u %u..%u %d\n", "its list: n, channels, bytes, data",
                       memory.read<uint32_t>(list), memory.read<uint32_t>(list + 4), memory.read<uint32_t>(list + 8),
                       data ? memory.read<uint8_t>(data + 1) : 0, data ? memory.read<uint8_t>(data + 399) : 0,
                       memory.read<uint32_t>(block) != 0);
                num("too small a list is refused", call("_CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer",
                                                        {sbh, 0, list, 8, 0, 0, 0, 0}));
                const uint32_t timing = scratch + 0x1d00, count = scratch + 0x1cf0;
                num("GetSampleTimingInfoArray",
                    call("_CMSampleBufferGetSampleTimingInfoArray", {sbh, 1, timing, count}));
                num("...entries", memory.read<uint32_t>(count));
                if (sb) CFRelease(sb);
                if (bb) CFRelease(bb);
            }
            {
                // IOKit as a sandboxed app finds it, ICU's properties, the
                // person's caption style, a surface's mirror, and a proxy
                // auto-configuration answered through the guest's callback.
                const uint32_t port = scratch + 0x1e00, iter = scratch + 0x1e04;
                memory.write<uint32_t>(port, 0xFFFF);
                num("IOMasterPort", call("_IOMasterPort", {0, port}));
                const uint32_t matching = call("_IOServiceMatching", {put(scratch + 0x1000, "IOPlatformExpertDevice")});
                num("IOServiceMatching makes a dictionary", matching != 0 && matching != 0xDEADBEEFu);
                memory.write<uint32_t>(iter, 0xFFFF);
                num("IOServiceGetMatchingServices", call("_IOServiceGetMatchingServices", {0, matching, iter}));
                num("...and nothing matches", call("_IOIteratorNext", {memory.read<uint32_t>(iter)}));
                num("u_charDirection of alef is R or AL",
                    call("_u_charDirection", {0x05D0}) == 1 || call("_u_charDirection", {0x05D0}) == 13);
                num("u_getIntPropertyValue(a, UCHAR_SCRIPT) is Latin", call("_u_getIntPropertyValue", {'a', 0x100A}));
                num("u_toupper(a)", call("_u_toupper", {'a'}));
                {
                    const uint32_t src = scratch + 0x1e40, dst = scratch + 0x1e80, st = scratch + 0x1ec0;
                    const char* word = "istanbul";
                    for (uint32_t i = 0; i <= strlen(word); ++i) memory.write<uint16_t>(src + 2 * i, (uint8_t)word[i]);
                    memory.write<int32_t>(st, 0);
                    const uint32_t n = call("_u_strToUpper", {dst, 16, src, static_cast<uint32_t>(-1),
                                                              put(scratch + 0x1000, "tr"), st});
                    num("u_strToUpper in Turkish: length", n);
                    num("...its first is a dotted capital I", memory.read<uint16_t>(dst) == 0x0130);
                }
                const uint32_t behavior = scratch + 0x1f00;
                memory.write<uint32_t>(behavior, 0xFFFF);
                const uint32_t size_bits = call("_MACaptionAppearanceGetRelativeCharacterSize", {0, behavior});
                float size_f;
                memcpy(&size_f, &size_bits, 4);
                num("caption size is positive", size_f > 0.0f);
                num("...and its behavior was written", memory.read<uint32_t>(behavior) != 0xFFFF);
                const uint32_t fg = call("_MACaptionAppearanceCopyForegroundColor", {0, 0});
                num("caption colour is a colour", fg != 0 && fg != 0xDEADBEEFu);
                const uint32_t domain = call("_CPCopySharedResourcesPreferencesDomainForDomain",
                                             {bridge.handleFor((void*)CFSTR("com.apple.springboard"))});
                char path[128] = "(none)";
                if (domain && domain != 0xDEADBEEFu)
                    CFStringGetCString((CFStringRef)bridge.objectFor(domain), path, sizeof path, kCFStringEncodingUTF8);
                say("CPCopySharedResourcesPreferencesDomainForDomain", path);
                // A 16x16 BGRA surface: write through the mirror, unlock, lock
                // read-only and see the write in what comes back.
                const int w = 16, h = 16, bpe = 4;
                CFNumberRef nw = CFNumberCreate(nullptr, kCFNumberIntType, &w);
                CFNumberRef nh = CFNumberCreate(nullptr, kCFNumberIntType, &h);
                CFNumberRef nb = CFNumberCreate(nullptr, kCFNumberIntType, &bpe);
                const void* keys[3] = {CFSTR("IOSurfaceWidth"), CFSTR("IOSurfaceHeight"), CFSTR("IOSurfaceBytesPerElement")};
                const void* vals[3] = {nw, nh, nb};
                CFDictionaryRef props = CFDictionaryCreate(nullptr, keys, vals, 3, &kCFTypeDictionaryKeyCallBacks,
                                                           &kCFTypeDictionaryValueCallBacks);
                const uint32_t surface = call("_IOSurfaceCreate", {bridge.handleFor((void*)props)});
                num("IOSurfaceCreate", surface != 0 && surface != 0xDEADBEEFu);
                num("IOSurfaceGetAllocSize covers it", call("_IOSurfaceGetAllocSize", {surface}) >= 1024);
                num("IOSurfaceLock", call("_IOSurfaceLock", {surface, 0, 0}));
                const uint32_t pixels = call("_IOSurfaceGetBaseAddress", {surface});
                if (pixels && pixels != 0xDEADBEEFu) memory.write<uint32_t>(pixels, 0x11223344u);
                num("IOSurfaceUnlock", call("_IOSurfaceUnlock", {surface, 0, 0}));
                if (pixels && pixels != 0xDEADBEEFu) memory.write<uint32_t>(pixels, 0);
                call("_IOSurfaceLock", {surface, 1, 0});
                num("a read-only lock sees the write", pixels && pixels != 0xDEADBEEFu &&
                                                          memory.read<uint32_t>(pixels) == 0x11223344u);
                call("_IOSurfaceUnlock", {surface, 1, 0});
                CFRelease(props);
                CFRelease(nw);
                CFRelease(nh);
                CFRelease(nb);
                // The callback is putenv, and the context's info the string it
                // is handed first -- so the variable is set only if the guest's
                // callback really ran, with the guest's own info.
                const uint32_t pac_ctx = scratch + 0x1f40;
                memory.write<uint32_t>(pac_ctx, 0);
                memory.write<uint32_t>(pac_ctx + 4, put(scratch + 0x1f60, "IOS32_PAC=answered"));
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().r[2] = loader.trapForSymbol("_putenv");
                probe.cpu().r[3] = pac_ctx;
                std::string serr;
                bridge.cg().call("_CFNetworkExecuteProxyAutoConfigurationURL", probe, memory, bridge, &serr);
                const uint32_t source = probe.cpu().r[0];
                num("CFNetworkExecuteProxyAutoConfigurationURL gives a source", source != 0);
                if (source) {
                    CFRunLoopAddSource(CFRunLoopGetCurrent(), (CFRunLoopSourceRef)bridge.objectFor(source),
                                       kCFRunLoopDefaultMode);
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
                    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), (CFRunLoopSourceRef)bridge.objectFor(source),
                                          kCFRunLoopDefaultMode);
                }
                say("...whose callback ran with the guest's info",
                    str(call("_getenv", {put(scratch + 0x1000, "IOS32_PAC")})));
            }
            {
                // The three-app stretch: wide characters, bzip2, MapKit and
                // GLKit's arithmetic, os_log, ICU's breaks, URL sets, vImage.
                const uint32_t w = scratch + 0x2400;
                num("wcrtomb(A)", call("_wcrtomb", {w, 'A', 0}));
                num("wcrtomb of a wide one fails", call("_wcrtomb", {w, 0x3042, 0}) == 0xFFFFFFFFu);
                num("wctob(0x3042) is EOF", call("_wctob", {0x3042}) == 0xFFFFFFFFu);
                num("btowc(A)", call("_btowc", {'A'}));
                num("btowc(0xe9)", call("_btowc", {0xE9}));
                num("btowc(EOF) is WEOF", call("_btowc", {0xFFFFFFFFu}) == 0xFFFFFFFFu);
                const char* number = "2.5e3x";
                for (uint32_t i = 0; i <= strlen(number); ++i) memory.write<uint32_t>(w + 4 * i, (uint8_t)number[i]);
                call("_wcstod", {w, w + 0x40});
                const uint64_t bits = probe.cpu().r[0] | (uint64_t(probe.cpu().r[1]) << 32);
                double v;
                memcpy(&v, &bits, 8);
                num("wcstod(2.5e3x)", static_cast<uint32_t>(v));
                num("...stops at the x", (memory.read<uint32_t>(w + 0x40) - w) / 4);
                // The float form, returned in r0 as a float's bits.
                call("_wcstof", {w, w + 0x40});
                float fv;
                const uint32_t fbits = probe.cpu().r[0];
                memcpy(&fv, &fbits, 4);
                num("wcstof(2.5e3x)", static_cast<uint32_t>(fv));
                {
                    // Compressed here with the host's own libbz2, decompressed
                    // through the bridge in two calls with a small output.
                    void* bz = dlopen("/usr/lib/libbz2.1.0.dylib", RTLD_LAZY);
                    auto compress = bz ? (int (*)(char*, unsigned*, char*, unsigned, int, int, int))
                                             dlsym(bz, "BZ2_bzBuffToBuffCompress")
                                       : nullptr;
                    char plain[200];
                    for (int i = 0; i < 200; ++i) plain[i] = static_cast<char>('a' + i % 26);
                    char packed[512];
                    unsigned packed_n = sizeof packed;
                    const uint32_t strm = scratch + 0x2500, in = scratch + 0x2600, out = scratch + 0x2900;
                    if (compress && compress(packed, &packed_n, plain, 200, 9, 0, 30) == 0) {
                        memcpy(memory.host(in), packed, packed_n);
                        memset(memory.host(strm), 0, 48);
                        num("BZ2_bzDecompressInit", call("_BZ2_bzDecompressInit", {strm, 0, 0}));
                        memory.write<uint32_t>(strm, in);
                        memory.write<uint32_t>(strm + 4, packed_n);
                        memory.write<uint32_t>(strm + 16, out);
                        memory.write<uint32_t>(strm + 20, 120);
                        const uint32_t first = call("_BZ2_bzDecompress", {strm});
                        memory.write<uint32_t>(strm + 20, 200);
                        const uint32_t second = call("_BZ2_bzDecompress", {strm});
                        printf("  %-34s  %d %d %u %d\n", "BZ2_bzDecompress twice: rc, rc, total, same",
                               first, second, memory.read<uint32_t>(strm + 24),
                               memcmp(memory.host(out), plain, 200) == 0);
                        num("BZ2_bzDecompressEnd", call("_BZ2_bzDecompressEnd", {strm}));
                    }
                }
                {
                    // MapKit: a union with the null rect is the other rect; the
                    // world's points per metre at the equator.
                    const double r1[4] = {INFINITY, INFINITY, 0, 0}, r2[4] = {10, 20, 30, 40};
                    uint32_t words[17];
                    words[0] = scratch + 0x2a00;
                    memcpy(words + 1, r1, 32);
                    memcpy(words + 9, r2, 32);
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    for (int i = 0; i < 4; ++i) probe.cpu().r[i] = words[i];
                    probe.cpu().sp() = scratch + 0xF000;
                    memcpy(memory.host(probe.cpu().sp()), words + 4, 13 * 4);
                    std::string serr;
                    bridge.libc().call("_MKMapRectUnion", probe, bridge, &serr);
                    double u[4];
                    memcpy(u, memory.host(scratch + 0x2a00), 32);
                    printf("  %-34s  %g %g %g %g\n", "MKMapRectUnion(null, r)", u[0], u[1], u[2], u[3]);
                    call("_MKMapPointsPerMeterAtLatitude", {0, 0});
                    const uint64_t pb = probe.cpu().r[0] | (uint64_t(probe.cpu().r[1]) << 32);
                    double ppm;
                    memcpy(&ppm, &pb, 8);
                    num("MKMapPointsPerMeterAtLatitude(0) x1000", static_cast<uint32_t>(ppm * 1000 + 0.5));
                }
                {
                    // GLKit: a scale-and-translate matrix and its inverse.
                    float m[16] = {2, 0, 0, 0, 0, 4, 0, 0, 0, 0, 8, 0, 1, 2, 3, 1};
                    uint32_t words[18];
                    words[0] = scratch + 0x2b00;
                    memcpy(words + 1, m, 64);
                    words[17] = scratch + 0x2b80;
                    for (int i = 0; i < 4; ++i) probe.cpu().r[i] = words[i];
                    probe.cpu().sp() = scratch + 0xF000;
                    memcpy(memory.host(probe.cpu().sp()), words + 4, 14 * 4);
                    std::string serr;
                    bridge.libc().call("_GLKMatrix4Invert", probe, bridge, &serr);
                    float r[16];
                    memcpy(r, memory.host(scratch + 0x2b00), 64);
                    printf("  %-34s  %g %g %g %g %g %g %u\n", "GLKMatrix4Invert: diagonal, translation, ok",
                           r[0], r[5], r[10], r[12], r[13], r[14], memory.read<uint8_t>(scratch + 0x2b80));
                }
                {
                    // os_log: a string, an int and an object, packed as the
                    // compiler packs them, through the impl form.
                    const uint32_t log = call("_os_log_create", {put(scratch + 0x2c00, "jp.test"), put(scratch + 0x2c20, "probe")});
                    num("os_log_create", log != 0);
                    num("os_log_type_enabled(debug)", call("_os_log_type_enabled", {log, 2}));
                    const uint32_t buf = scratch + 0x2c80;
                    const uint32_t text = put(scratch + 0x2d00, "world");
                    const uint32_t obj = bridge.handleFor((void*)CFSTR("thing"));
                    uint8_t packed[] = {2, 3, 0x22, 4, 0, 0, 0, 0, 0x00, 4, 0, 0, 0, 0, 0x42, 4, 0, 0, 0, 0};
                    memcpy(packed + 4, &text, 4);
                    const int32_t n = 42;
                    memcpy(packed + 10, &n, 4);
                    memcpy(packed + 16, &obj, 4);
                    memcpy(memory.host(buf), packed, sizeof packed);
                    const uint32_t fmt = put(scratch + 0x2d40, "hello %{public}s %d %@");
                    call("__os_log_impl", {0, log, 0, fmt, buf, sizeof packed});
                }
                {
                    // ICU's word breaks over "ab cd", and a regex clone.
                    const uint32_t t = scratch + 0x2e00, st = scratch + 0x2e40;
                    const char* words = "ab cd";
                    for (uint32_t i = 0; i <= strlen(words); ++i) memory.write<uint16_t>(t + 2 * i, (uint8_t)words[i]);
                    memory.write<int32_t>(st, 0);
                    const uint32_t bi = call("_ubrk_open", {1 /* UBRK_WORD */, put(scratch + 0x2e60, "en"), t, 5, st});
                    printf("  %-34s  %d %d %d\n", "ubrk word breaks: following 0, 2; preceding 5",
                           call("_ubrk_following", {bi, 0}), call("_ubrk_following", {bi, 2}),
                           call("_ubrk_preceding", {bi, 5}));
                    call("_ubrk_close", {bi});
                    memory.write<int32_t>(st, 0);
                    const uint32_t pat = scratch + 0x2e80;
                    for (uint32_t i = 0; i <= 2; ++i) memory.write<uint16_t>(pat + 2 * i, (uint8_t)"c+"[i]);
                    const uint32_t re = call("_uregex_open", {pat, static_cast<uint32_t>(-1), 0, 0, st});
                    const uint32_t copy = call("_uregex_clone", {re, st});
                    num("uregex_clone answers a second handle", copy != 0 && copy != re && memory.read<int32_t>(st) == 0);
                }
                const uint32_t host_set = call("__CFURLComponentsGetURLHostAllowedCharacterSet", {});
                num("URLHostAllowedCharacterSet keeps a and drops /",
                    host_set && CFCharacterSetIsCharacterMember((CFCharacterSetRef)bridge.objectFor(host_set), 'a') &&
                        !CFCharacterSetIsCharacterMember((CFCharacterSetRef)bridge.objectFor(host_set), '/'));
                {
                    // vImage: a buffer made for a 4x2 ARGB image, its row
                    // length the one vImage prefers, out of the guest's heap.
                    const uint32_t vb = scratch + 0x2f00;
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().r[0] = vb;
                    probe.cpu().r[1] = 2;
                    probe.cpu().r[2] = 4;
                    probe.cpu().r[3] = 32;
                    probe.cpu().sp() = scratch + 0xF000;
                    memory.write<uint32_t>(probe.cpu().sp(), 0);
                    std::string serr;
                    bridge.cg().call("_vImageBuffer_Init", probe, memory, bridge, &serr);
                    printf("  %-34s  %d %u %u %d %d\n", "vImageBuffer_Init: rc, h, w, rowBytes>=16, in the heap",
                           static_cast<int32_t>(probe.cpu().r[0]), memory.read<uint32_t>(vb + 4), memory.read<uint32_t>(vb + 8),
                           memory.read<uint32_t>(vb + 12) >= 16,
                           inMallocArena(memory.read<uint32_t>(vb)));
                }
            }
            {
                // The two-app stretch. getc_unlocked first, done as the macro
                // does it: decrement the count inside the FILE, and only when
                // it goes negative call __srget.
                char path[] = "/tmp/ios32_srget_XXXXXX";
                const int fd = mkstemp(path);
                if (fd >= 0) {
                    (void)!write(fd, "hi", 2);
                    close(fd);
                    const uint32_t fp = call("_fopen", {put(scratch + 0x1000, path), put(scratch + 0x1100, "r")});
                    auto guest_getc = [&]() -> int32_t {
                        const int32_t r = memory.read<int32_t>(fp + 4) - 1;
                        memory.write<int32_t>(fp + 4, r);
                        if (r < 0) return static_cast<int32_t>(call("___srget", {fp}));
                        return -2;  // the inline read, which an always-spent count never reaches
                    };
                    const int32_t c1 = guest_getc(), c2 = guest_getc(), c3 = guest_getc();
                    printf("  %-34s  %c%c %d %d\n", "getc_unlocked through __srget", c1, c2, c3,
                           memory.read<int32_t>(fp + 4));
                    call("_fclose", {fp});
                    unlink(path);
                }
                const uint32_t ctx = scratch + 0x3000, md = scratch + 0x3100;
                call("_CC_SHA512_Init", {ctx});
                call("_CC_SHA512_Update", {ctx, put(scratch + 0x1000, "abc"), 3});
                call("_CC_SHA512_Final", {md, ctx});
                printf("  %-34s  %02x%02x%02x%02x\n", "SHA-512(abc) begins", memory.read<uint8_t>(md),
                       memory.read<uint8_t>(md + 1), memory.read<uint8_t>(md + 2), memory.read<uint8_t>(md + 3));
                const uint32_t cell64 = scratch + 0x3200;
                memory.write<uint64_t>(cell64, 0x100000005ull);
                const uint32_t cas_miss = call("_OSAtomicCompareAndSwap64", {4, 1, 9, 0, cell64});
                const uint32_t cas_hit = call("_OSAtomicCompareAndSwap64", {5, 1, 9, 0, cell64});
                say("OSAtomicCompareAndSwap64 miss, hit, value",
                    std::to_string(cas_miss) + " " + std::to_string(cas_hit) + " " + std::to_string(memory.read<uint64_t>(cell64)));
                const uint32_t svc = scratch + 0x3210, ts = scratch + 0x3220;
                call("_host_get_clock_service", {0, 1, svc});
                call("_clock_get_time", {memory.read<uint32_t>(svc), ts});
                num("clock_get_time(CALENDAR) is now", std::abs(static_cast<int64_t>(memory.read<uint32_t>(ts)) -
                                                                static_cast<int64_t>(::time(nullptr))) <= 2);
                {
                    const uint32_t res = scratch + 0x3228, cnt = scratch + 0x322c, service = memory.read<uint32_t>(svc);
                    memory.write<uint32_t>(cnt, 1);
                    const uint32_t kr = call("_clock_get_attributes", {service, 1, res, cnt});
                    const int32_t ns = memory.read<int32_t>(res);
                    const uint32_t alarm = call("_clock_get_attributes", {service, 4, res, cnt});
                    const int32_t alarm_ns = memory.read<int32_t>(res);
                    memory.write<uint32_t>(cnt, 0);
                    const uint32_t none = call("_clock_get_attributes", {service, 1, res, cnt});
                    say("clock_get_attributes: res kr ns, alarm kr ns, count 0 kr",
                        std::to_string(kr) + " " + std::to_string(ns) + " " + std::to_string(alarm) + " " +
                            std::to_string(alarm_ns) + " " + std::to_string(none));
                }
                const uint32_t pat = scratch + 0x3230, fill = scratch + 0x3240;
                memory.write<uint32_t>(pat, 0x04030201u);
                call("_memset_pattern4", {fill, pat, 10});
                printf("  %-34s  %u %u %u\n", "memset_pattern4 over ten", memory.read<uint8_t>(fill + 4),
                       memory.read<uint8_t>(fill + 8), memory.read<uint8_t>(fill + 9));
                {
                    // A DNS answer for one A record, parsed as the guest's
                    // ns_msg and ns_rr.
                    const uint8_t msg[] = {0x12, 0x34, 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0,
                                           1, 'a', 0, 0, 1, 0, 1,
                                           0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 10, 0, 0, 7};
                    const uint32_t m = scratch + 0x3300, handle = scratch + 0x3380, rr = scratch + 0x3400;
                    memcpy(memory.host(m), msg, sizeof msg);
                    num("ns_initparse", call("_res_9_ns_initparse", {m, sizeof msg, handle}));
                    printf("  %-34s  %u %u\n", "...id and answer count", memory.read<uint16_t>(handle + 8),
                           memory.read<uint16_t>(handle + 12 + 2));
                    num("ns_parserr(answer, 0)", call("_res_9_ns_parserr", {handle, 1, 0, rr}));
                    const uint32_t rdata = memory.read<uint32_t>(rr + 1040);
                    printf("  %-34s  %s %u %u %u.%u\n", "...name, type, ttl, address", str(rr).c_str(),
                           memory.read<uint16_t>(rr + 1026), memory.read<uint32_t>(rr + 1032),
                           rdata ? memory.read<uint8_t>(rdata) : 0, rdata ? memory.read<uint8_t>(rdata + 3) : 0);
                }
                {
                    // vDSP: four interleaved complex numbers split and joined
                    // again, and the largest of a vector with its index.
                    const uint32_t c = scratch + 0x3500, re = scratch + 0x3540, im = scratch + 0x3560;
                    const uint32_t sc = scratch + 0x3580, back = scratch + 0x35a0;
                    for (int i = 0; i < 8; ++i) memory.write<float>(c + 4 * i, static_cast<float>(i));
                    memory.write<uint32_t>(sc, re);
                    memory.write<uint32_t>(sc + 4, im);
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().r[0] = c; probe.cpu().r[1] = 2; probe.cpu().r[2] = sc; probe.cpu().r[3] = 1;
                    probe.cpu().sp() = scratch + 0xF000;
                    memory.write<uint32_t>(probe.cpu().sp(), 4);
                    std::string serr;
                    bridge.cg().call("_vDSP_ctoz", probe, memory, bridge, &serr);
                    printf("  %-34s  %g %g %g %g\n", "vDSP_ctoz: re[0..1], im[0..1]", memory.read<float>(re),
                           memory.read<float>(re + 4), memory.read<float>(im), memory.read<float>(im + 4));
                    probe.cpu().r[0] = sc; probe.cpu().r[1] = 1; probe.cpu().r[2] = back; probe.cpu().r[3] = 2;
                    memory.write<uint32_t>(probe.cpu().sp(), 4);
                    bridge.cg().call("_vDSP_ztoc", probe, memory, bridge, &serr);
                    num("vDSP_ztoc gives them back", memcmp(memory.host(c), memory.host(back), 32) == 0);
                    const uint32_t value = scratch + 0x35e0, index = scratch + 0x35e4;
                    memory.write<float>(c + 4 * 5, 99.0f);
                    probe.cpu().r[0] = c; probe.cpu().r[1] = 1; probe.cpu().r[2] = value; probe.cpu().r[3] = index;
                    memory.write<uint32_t>(probe.cpu().sp(), 8);
                    bridge.cg().call("_vDSP_maxvi", probe, memory, bridge, &serr);
                    printf("  %-34s  %g %u\n", "vDSP_maxvi: value, index", memory.read<float>(value),
                           memory.read<uint32_t>(index));
                }
                {
                    // libxml2: a document parsed by the host and walked by
                    // the guest through its mirror.
                    const char* xml = "<a x='1'><b>hi</b><b>yo</b></a>";
                    const uint32_t src = put(scratch + 0x3600, xml);
                    const uint32_t doc = call("_xmlReadMemory", {src, static_cast<uint32_t>(strlen(xml)), 0, 0, 0});
                    const uint32_t root = call("_xmlDocGetRootElement", {doc});
                    const uint32_t b1 = root ? memory.read<uint32_t>(root + 12) : 0;
                    const uint32_t b2 = b1 ? memory.read<uint32_t>(b1 + 24) : 0;
                    const uint32_t t1 = b1 ? memory.read<uint32_t>(b1 + 12) : 0;
                    printf("  %-34s  %s %s %s %s %d\n", "xml mirror: root, child, its text, next",
                           root ? str(memory.read<uint32_t>(root + 8)).c_str() : "-",
                           b1 ? str(memory.read<uint32_t>(b1 + 8)).c_str() : "-",
                           t1 ? str(memory.read<uint32_t>(t1 + 40)).c_str() : "-",
                           b2 ? str(memory.read<uint32_t>(b2 + 8)).c_str() : "-",
                           b2 ? memory.read<uint32_t>(b2 + 20) == root : 0);
                    say("xmlGetProp(root, x)", str(call("_xmlGetProp", {root, put(scratch + 0x3700, "x")})));
                    say("xmlNodeGetContent(second b)", str(call("_xmlNodeGetContent", {b2})));
                    const uint32_t xctx = call("_xmlXPathNewContext", {doc});
                    const uint32_t res = call("_xmlXPathEvalExpression", {put(scratch + 0x3720, "//b"), xctx});
                    const uint32_t set = res ? memory.read<uint32_t>(res + 4) : 0;
                    printf("  %-34s  %d %d\n", "xpath //b: count, second is the mirror",
                           set ? memory.read<int32_t>(set) : -1,
                           set ? memory.read<uint32_t>(memory.read<uint32_t>(set + 8) + 4) == b2 : 0);
                    const uint32_t count = call("_xmlXPathEvalExpression", {put(scratch + 0x3740, "count(//b)"), xctx});
                    printf("  %-34s  %g\n", "xpath count(//b)", count ? memory.read<double>(count + 12) : -1.0);
                    call("_xmlXPathFreeObject", {res});
                    call("_xmlXPathFreeObject", {count});
                    call("_xmlXPathFreeContext", {xctx});
                    const uint32_t added = call("_xmlNewNode", {0, put(scratch + 0x3760, "c")});
                    call("_xmlAddChild", {root, added});
                    num("xmlAddChild: the mirror's last is it", memory.read<uint32_t>(root + 16) == added &&
                                                                    memory.read<uint32_t>(b2 + 24) == added);
                    call("_xmlFreeDoc", {doc});
                }
                num("xmlStrlen(four)", call("_xmlStrlen", {put(scratch + 0x1000, "four")}));
                num("MIDIGetNumberOfDestinations answers", call("_MIDIGetNumberOfDestinations", {}) != 0xDEADBEEFu);
                num("dlsym of a bridged function is its trap",
                    call("_dlsym", {0, put(scratch + 0x1000, "SecItemCopyMatching")}) ==
                        loader.trapForSymbol("_SecItemCopyMatching"));
                num("dlsym of an unknown one is still null", call("_dlsym", {0, put(scratch + 0x1000, "ios32_nothing_by_this_name")}));
                // A guest string longer than a path: every string shim used to
                // stop reading at 4096 bytes, so a needle past that was not
                // there and a copy came out short. A guest can find its shader
                // includes by strstr over a source of 4.3 KB.
                {
                    const uint32_t big = scratch + 0x9000, copy = scratch + 0xB000;
                    std::string text(5000, 'a');
                    text += "NEEDLE";
                    text += std::string(500, 'b');
                    memcpy(memory.host(big), text.c_str(), text.size() + 1);
                    const uint32_t needle = put(scratch + 0x8F00, "NEEDLE");
                    num("strstr finds a needle past 4096 bytes",
                        call("_strstr", {big, needle}) == big + 5000);
                    num("strchr finds a byte past 4096 bytes",
                        call("_strchr", {big, 'N'}) == big + 5000);
                    call("_strcpy", {copy, big});
                    num("strcpy copies a string past 4096 bytes whole",
                        strlen(reinterpret_cast<const char*>(memory.host(copy))) == text.size());
                    const uint32_t dup = call("_strdup", {big});
                    num("strdup copies a string past 4096 bytes whole",
                        dup && strlen(reinterpret_cast<const char*>(memory.host(dup))) == text.size());
                    if (dup) call("_free", {dup});
                }
                // A constant the image imports, asked for by name. The answer
                // is the variable -- what the bind wrote into the slot -- so
                // one dereference reaches the object, the way RegexKitLite's
                // does. The slot itself was one short: a guest handed
                // the cell to NSNotificationCenter as a name.
                {
                    std::string which;
                    uint32_t want = 0;
                    for (const auto& imp : loader.imports()) {
                        if (imp.sites.empty() || imp.addend(0) || imp.symbol.size() < 2 ||
                            imp.symbol.compare(0, 6, "_OBJC_") == 0)
                            continue;
                        const uint32_t held = memory.read<uint32_t>(imp.sites.front());
                        if (!held || Loader::isTrap(held) || !memory.isMapped(held)) continue;
                        if (!ObjCBridge::isHandle(memory.read<uint32_t>(held))) continue;
                        which = imp.symbol.substr(1);
                        want = held;
                        break;
                    }
                    const uint32_t at = which.empty() ? 0
                        : call("_dlsym", {0, put(scratch + 0x1000, which.c_str())});
                    num("dlsym of an imported constant is its variable",
                        !which.empty() && at == want && ObjCBridge::isHandle(memory.read<uint32_t>(at)));
                }
                // Chartboost's way: the framework by its path, then the function
                // from that handle (a guest went to address 0 on it).
                const uint32_t sc = call("_dlopen", {put(scratch + 0x1000,
                    "/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration"), 1});
                num("dlopen of a system framework by path answers", sc != 0);
                num("dlsym from it of a function the host has is its trap",
                    call("_dlsym", {sc, put(scratch + 0x1100, "SCNetworkReachabilityCreateWithAddress")}) ==
                        loader.trapForSymbol("_SCNetworkReachabilityCreateWithAddress"));
                num("dlsym from it of an unknown one is null",
                    call("_dlsym", {sc, put(scratch + 0x1100, "ios32_nothing_by_this_name")}));
                // A class by its symbol is the class, as objc_getClass gives it:
                // the Facebook SDK resolves ACAccountStore this way, and was
                // handed a function's trap.
                {
                    const uint32_t by_name = bridge.handleFor((void*)objc_getClass("NSObject"));
                    const uint32_t by_symbol =
                        call("_dlsym", {sc, put(scratch + 0x1180, "OBJC_CLASS_$_NSObject")});
                    num("dlsym of a class symbol is the class objc_getClass gives",
                        by_name != 0 && by_symbol == by_name && !Loader::isTrap(by_symbol));
                    num("...and of a class nobody has, null",
                        call("_dlsym", {sc, put(scratch + 0x1180, "OBJC_CLASS_$_Ios32NoSuchClass")}));
                }
                num("dlopen of a path outside /System/Library still fails",
                    call("_dlopen", {put(scratch + 0x1000, "/Library/Frameworks/Nope.framework/Nope"), 1}));
                // MonoTouch's way: libobjc by its /usr/lib path, then
                // sel_registerName through it.
                {
                    const uint32_t objc_h = call("_dlopen", {put(scratch + 0x1000, "/usr/lib/libobjc.dylib"), 1});
                    num("dlopen of /usr/lib/libobjc.dylib answers", objc_h != 0);
                    num("...and sel_registerName from it is its trap",
                        objc_h && call("_dlsym", {objc_h, put(scratch + 0x1100, "sel_registerName")}) ==
                                      loader.trapForSymbol("_sel_registerName"));
                }
                // Mono's [DllImport("sqlite3")]: libsqlite3.dylib by its leaf
                // name, found along dyld's fallback path.
                {
                    const uint32_t sq = call("_dlopen", {put(scratch + 0x1000, "libsqlite3.dylib"), 1});
                    num("dlopen of a /usr/lib library by its leaf name answers", sq != 0);
                    num("...and sqlite3_open_v2 from it is its trap",
                        sq && call("_dlsym", {sq, put(scratch + 0x1100, "sqlite3_open_v2")}) ==
                                  loader.trapForSymbol("_sqlite3_open_v2"));
                    num("...but a leaf name the system lacks still fails",
                        call("_dlopen", {put(scratch + 0x1000, "libsqlite3.so"), 1}));
                }
                // A failed fopen says why in the guest's errno: a guest can
                // retry for as long as it reads 0 there.
                {
                    const uint32_t cell = call("___error", {});
                    memory.write<int32_t>(cell, 0);
                    const uint32_t f = call("_fopen", {put(scratch + 0x1000, "/ios32/no/such/file"),
                                                       put(scratch + 0x1100, "rb")});
                    num("a failed fopen answers null with ENOENT (2) in errno",
                        f == 0 ? memory.read<int32_t>(cell) : -1);
                }
                // A stream this side never issued -- the null a failed fopen
                // answered, read anyway -- is a stream at its end: EOF for a
                // character, never a NUL a line reader would take for ever.
                // fflush(NULL) names every stream and is no error.
                // IOS32_UNISSUED_STREAM_EOF=0 answers 0 to most of them.
                {
                    const uint32_t cell = call("___error", {});
                    memory.write<int32_t>(cell, 0);
                    num("getc of a stream never issued", call("_getc", {0}));
                    num("...fgetc of one", call("_fgetc", {0}));
                    num("...feof of one is set", call("_feof", {0}) != 0);
                    num("...ferror of one is set", call("_ferror", {0}) != 0);
                    num("...fgets of one", call("_fgets", {scratch + 0x1000, 16, 0}));
                    num("...fseek of one", call("_fseek", {0, 0, 0}));
                    num("...ftell of one", call("_ftell", {0}));
                    num("...ungetc to one", call("_ungetc", {'x', 0}));
                    num("...fclose of one", call("_fclose", {0}));
                    num("...and errno after them", memory.read<int32_t>(cell));
                    memory.write<int32_t>(cell, 0);
                    num("...a handle that is not null either", call("_getc", {0x12345678}));
                    num("...but fflush(NULL) is every stream", call("_fflush", {0}));
                }
                // fread writes what it reads and nothing past it, so a count
                // past the end of the file is answered with the file's bytes
                // even where the count runs past the end of guest memory too:
                // a guest that reads a length one word past the end of a table
                // of offsets has a difference of two of them, a count that is
                // negative as a signed number, and asks for that many bytes of
                // a short remainder into a buffer the remainder's size. More in
                // the file than the memory can take is still refused, which is
                // where the device faults.
                {
                    char path[] = "/tmp/ios32_fread_XXXXXX";
                    const int fd = mkstemp(path);
                    constexpr uint32_t kRemainder = 64;
                    constexpr uint32_t kNegative = 0u - 0x1000u;
                    uint8_t bytes[kRemainder];
                    for (uint32_t i = 0; i < kRemainder; ++i) bytes[i] = static_cast<uint8_t>(i + 1);
                    const bool made = fd >= 0 && static_cast<size_t>(write(fd, bytes, sizeof bytes)) == sizeof bytes;
                    if (fd >= 0) close(fd);
                    const uint32_t f = made ? call("_fopen", {put(scratch + 0x1000, path),
                                                              put(scratch + 0x1100, "rb")})
                                            : 0;
                    const uint32_t buf = scratch + 0x6000;
                    memset(memory.host(buf), 0xEE, kRemainder + 16);
                    num("fread of a count past the file and the memory answers the file's bytes",
                        f ? call("_fread", {buf, 1, kNegative, f}) : 0);
                    num("...the last of them arrived, and nothing after it",
                        memory.read<uint8_t>(buf + kRemainder - 1) == kRemainder &&
                            memory.read<uint8_t>(buf + kRemainder) == 0xEE);
                    // Not through `call`, which reports a refusal as a gap.
                    bool refused = false;
                    if (f) {
                        call("_fseek", {f, 0, 0});
                        for (uint32_t& r : probe.cpu().r) r = 0;
                        probe.cpu().r[0] = scratch + span - 16;
                        probe.cpu().r[1] = 1;
                        probe.cpu().r[2] = kNegative;
                        probe.cpu().r[3] = f;
                        probe.cpu().sp() = scratch + 0xF000;
                        std::string serr;
                        refused = !bridge.libc().call("_fread", probe, bridge, &serr) &&
                                  memory.regionEnd(scratch + span - 16) == scratch + span;
                        call("_fclose", {f});
                    }
                    num("...but more in the file than the memory can take is refused", refused);
                    if (fd >= 0) unlink(path);
                }
                // getdirentries read the way a runtime's own directory walker
                // reads it: into a buffer too small for the whole directory,
                // again and again until it answers 0, and each block walked as
                // the kernel packed it -- d_ino in four bytes, d_reclen in two,
                // d_type and d_namlen in one each, then the name and its NUL
                // padded to four. The base a call reports is where its block
                // began, so seeking there reads the block again. A base that
                // cannot be written and a buffer with no room for the next
                // record are refused.
                {
                    char dir[] = "/tmp/ios32_getdirentries_XXXXXX";
                    if (mkdtemp(dir)) {
                        const std::string in = dir;
                        for (const char* leaf : {"a.rms", "bb", "ccc"})
                            if (FILE* fp = fopen((in + "/" + leaf).c_str(), "w")) fclose(fp);
                        mkdir((in + "/sub").c_str(), 0755);
                        const uint32_t cell = call("___error", {});
                        const uint32_t fd = call("_open", {put(scratch + 0x1000, dir), 0, 0});
                        const uint32_t buf = scratch + 0x6000, base = scratch + 0x1300;
                        auto nameAt = [&](uint32_t rec) {
                            return std::string(reinterpret_cast<const char*>(memory.host(rec + 8)),
                                               memory.read<uint8_t>(rec + 7));
                        };
                        std::vector<std::string> names, firsts;
                        std::vector<int32_t> bases;
                        std::map<std::string, int> types;
                        bool whole = true;
                        int32_t last = -1;
                        for (int block = 0; block < 16; ++block) {
                            memset(memory.host(buf), 0xEE, 64);
                            memory.write<int32_t>(base, -1);
                            last = static_cast<int32_t>(call("_getdirentries", {fd, buf, 40, base}));
                            if (last <= 0) break;
                            bases.push_back(memory.read<int32_t>(base));
                            for (int32_t at = 0; at < last;) {
                                const uint32_t rec = buf + static_cast<uint32_t>(at);
                                const uint16_t reclen = memory.read<uint16_t>(rec + 4);
                                const uint8_t namlen = memory.read<uint8_t>(rec + 7);
                                whole = whole && reclen % 4 == 0 && 8u + namlen < reclen &&
                                        memory.read<uint8_t>(rec + 8 + namlen) == 0 && memory.read<uint32_t>(rec) != 0;
                                if (at == 0) firsts.push_back(nameAt(rec));
                                names.push_back(nameAt(rec));
                                types[names.back()] = memory.read<uint8_t>(rec + 6);
                                if (reclen == 0) break;
                                at += reclen;
                            }
                        }
                        std::sort(names.begin(), names.end());
                        std::string listed;
                        for (const std::string& n : names) listed += (listed.empty() ? "" : " ") + n;
                        say("getdirentries names, sorted", listed.empty() ? "(none)" : listed);
                        say("...a directory's type and a file's",
                            std::to_string(types["sub"]) + " " + std::to_string(types["bb"]));
                        num("...every record whole, at the old layout", whole && !names.empty());
                        num("...and the call after the last block", static_cast<uint32_t>(last));
                        bool again = false;
                        if (bases.size() > 1) {
                            call("_lseek", {fd, static_cast<uint32_t>(bases[1]), 0, 0});
                            again = static_cast<int32_t>(call("_getdirentries", {fd, buf, 40, base})) > 0 &&
                                    nameAt(buf) == firsts[1];
                        }
                        num("...seeking to a block's base reads it again", again);
                        call("_lseek", {fd, 0, 0, 0});
                        memory.write<int32_t>(cell, 0);
                        const int32_t no_base = static_cast<int32_t>(call("_getdirentries", {fd, buf, 40, 0}));
                        say("...with no base to write, EFAULT (14)",
                            std::to_string(no_base) + " " + std::to_string(memory.read<int32_t>(cell)));
                        memory.write<int32_t>(cell, 0);
                        const int32_t tight = static_cast<int32_t>(call("_getdirentries", {fd, buf, 8, base}));
                        say("...with no room for a record, EINVAL (22)",
                            std::to_string(tight) + " " + std::to_string(memory.read<int32_t>(cell)));
                        call("_close", {fd});
                        for (const char* leaf : {"a.rms", "bb", "ccc"}) unlink((in + "/" + leaf).c_str());
                        rmdir((in + "/sub").c_str());
                        rmdir(dir);
                    }
                }
                // <fenv.h> on the guest's FPSCR: the rounding mode round-trips,
                // fegetenv saves it, a zero environment (what _FE_DFL_ENV is)
                // puts round-to-nearest back, and a raised flag is seen and
                // cleared.
                {
                    const uint32_t env = scratch + 0x1200;
                    num("fesetround(FE_UPWARD) answers", call("_fesetround", {0x00400000}));
                    num("fegetround after it", call("_fegetround", {}));
                    call("_fegetenv", {env});
                    num("fegetenv saved the mode", memory.read<uint32_t>(env) & 0x00C00000);
                    for (uint32_t k = 0; k < 16; k += 4) memory.write<uint32_t>(env + 0x20 + k, 0);
                    call("_fesetenv", {env + 0x20});
                    num("fesetenv of the default puts round-to-nearest back", call("_fegetround", {}));
                    call("_fesetenv", {env});
                    num("fesetenv of the saved one restores upward", call("_fegetround", {}));
                    call("_fesetenv", {env + 0x20});
                    call("_feraiseexcept", {0x10});
                    num("fetestexcept sees a raised FE_INEXACT", call("_fetestexcept", {0x9F}));
                    call("_feclearexcept", {0x9F});
                    num("and feclearexcept clears it", call("_fetestexcept", {0x9F}));
                }
                // The wide stdio, over UTF-8: a Japanese format survives a round
                // trip through a file, swscanf reads two numbers, aio_read
                // reads the file back at once, and hstrerror names an error.
                {
                    auto putw = [&](uint32_t at, const char32_t* w) {
                        uint32_t k = 0;
                        for (; w[k]; ++k) memory.write<uint32_t>(at + 4 * k, static_cast<uint32_t>(w[k]));
                        memory.write<uint32_t>(at + 4 * k, 0);
                        return at;
                    };
                    const uint32_t wbuf = scratch + 0x1400;
                    call("_swprintf", {wbuf, 16, putw(scratch + 0x1500, U"%d\u5186"), 5});
                    num("swprintf keeps the yen sign", memory.read<uint32_t>(wbuf + 4) == 0x5186 &&
                                                           memory.read<uint32_t>(wbuf) == '5');
                    // wcsftime: strftime's answer as four-byte characters,
                    // counted in characters, and nothing into too little room.
                    {
                        const uint32_t tmw = scratch + 0x1800;
                        for (uint32_t k = 0; k < 11; ++k) memory.write<uint32_t>(tmw + 4 * k, 0);
                        memory.write<uint32_t>(tmw + 12, 13);   // the 13th
                        memory.write<uint32_t>(tmw + 16, 1);    // of February
                        memory.write<uint32_t>(tmw + 20, 109);  // 2009
                        num("wcsftime of %Y-%m-%d",
                            call("_wcsftime", {wbuf, 16, putw(scratch + 0x1500, U"%Y-%m-%d"), tmw}));
                        num("...as wide characters", memory.read<uint32_t>(wbuf) == '2' &&
                                                         memory.read<uint32_t>(wbuf + 16) == '-' &&
                                                         memory.read<uint32_t>(wbuf + 36) == '3' &&
                                                         memory.read<uint32_t>(wbuf + 40) == 0);
                        num("...and none into too little room",
                            call("_wcsftime", {wbuf, 4, putw(scratch + 0x1500, U"%Y-%m-%d"), tmw}));
                    }
                    const char* tmp = getenv("TMPDIR");
                    const std::string wpath = std::string(tmp && *tmp ? tmp : "/tmp") + "/ios32-wide-probe.txt";
                    const uint32_t f = call("_fopen", {put(scratch + 0x1600, wpath.c_str()),
                                                       put(scratch + 0x1700, "w")});
                    num("fwprintf writes six characters",
                        call("_fwprintf", {f, putw(scratch + 0x1500, U"x=%d \u3042\n"), 3}));
                    call("_fclose", {f});
                    const uint32_t g = call("_fopen", {put(scratch + 0x1600, wpath.c_str()),
                                                       put(scratch + 0x1700, "r")});
                    call("_fgetws", {wbuf, 16, g});
                    num("fgetws reads it back as characters", memory.read<uint32_t>(wbuf + 16) == 0x3042 &&
                                                                  memory.read<uint32_t>(wbuf + 20) == '\n' &&
                                                                  memory.read<uint32_t>(wbuf + 24) == 0);
                    call("_fclose", {g});
                    // And one character at a time: "x=3 " then the hiragana,
                    // three UTF-8 bytes read back as one character.
                    const uint32_t g2 = call("_fopen", {put(scratch + 0x1600, wpath.c_str()),
                                                        put(scratch + 0x1700, "r")});
                    uint32_t fifth = 0;
                    for (int k = 0; k < 5; ++k) fifth = call("_fgetwc", {g2});
                    num("fgetwc reads the fifth character whole", fifth == 0x3042);
                    call("_fgetwc", {g2});  // the newline
                    num("...and WEOF at the end", call("_fgetwc", {g2}) == 0xFFFFFFFFu);
                    call("_fclose", {g2});
                    // And written the same way: one character, as its UTF-8 --
                    // into a file of its own, the one above being read again
                    // further down.
                    const std::string wpath2 = wpath + ".putwc";
                    const uint32_t g3 = call("_fopen", {put(scratch + 0x1600, wpath2.c_str()),
                                                        put(scratch + 0x1700, "w")});
                    num("fputwc answers the character it wrote", call("_fputwc", {0x3042, g3}) == 0x3042);
                    call("_fclose", {g3});
                    const uint32_t g4 = call("_fopen", {put(scratch + 0x1600, wpath2.c_str()),
                                                        put(scratch + 0x1700, "r")});
                    num("...and fgetwc reads it back", call("_fgetwc", {g4}) == 0x3042);
                    call("_fclose", {g4});
                    ::unlink(wpath2.c_str());
                    const uint32_t nums = scratch + 0x1800;
                    num("swscanf reads two numbers",
                        call("_swscanf", {putw(scratch + 0x1500, U"12 34"), putw(scratch + 0x1580, U"%d %d"),
                                          nums, nums + 4}) == 2 &&
                            memory.read<uint32_t>(nums) == 12 && memory.read<uint32_t>(nums + 4) == 34);
                    const uint32_t fd = call("_open", {put(scratch + 0x1600, wpath.c_str()), 0});
                    const uint32_t cb = scratch + 0x1900, into = scratch + 0x1A00;
                    for (uint32_t k = 0; k < 48; k += 4) memory.write<uint32_t>(cb + k, 0);
                    memory.write<uint32_t>(cb, fd);
                    memory.write<uint32_t>(cb + 12, into);
                    memory.write<uint32_t>(cb + 16, 4);
                    call("_aio_read", {cb});
                    num("aio_read is done when it returns", call("_aio_error", {cb}));
                    num("aio_return says how much it read", call("_aio_return", {cb}));
                    num("...and it read the file", memcmp(memory.host(into), "x=3 ", 4) == 0);
                    call("_close", {fd});
                    printf("  hstrerror(HOST_NOT_FOUND) = \"%s\"\n",
                           (const char*)memory.host(call("_hstrerror", {1})));
                }
                // DNS-SD's browse on the Mac's own daemon, and the TXT record
                // accessors on a record of two items read where it lies.
                {
                    const uint32_t ref = scratch + 0x1B00;
                    memory.write<uint32_t>(ref, 0);
                    num("DNSServiceBrowse answers", call("_DNSServiceBrowse",
                        {ref, 0, 0, put(scratch + 0x1B10, "_http._tcp"), 0, 0x1001, 0}));
                    const uint32_t h = memory.read<uint32_t>(ref);
                    num("...with a socket to select on", static_cast<int32_t>(call("_DNSServiceRefSockFD", {h})) >= 0);
                    call("_DNSServiceRefDeallocate", {h});
                    const uint32_t txt = scratch + 0x1C00;
                    memcpy(memory.host(txt), "\x05" "a=bcd" "\x03" "x=1", 10);
                    num("TXTRecordGetCount", call("_TXTRecordGetCount", {10, txt}));
                    const uint32_t vl = scratch + 0x1C20, vp = scratch + 0x1C24, key = scratch + 0x1C40;
                    call("_TXTRecordGetItemAtIndex", {10, txt, 1, 16, key, vl, vp});
                    num("TXTRecordGetItemAtIndex(1) is x, one byte, in the record",
                        strcmp((const char*)memory.host(key), "x") == 0 && memory.read<uint8_t>(vl) == 1 &&
                            memory.read<uint32_t>(vp) == txt + 9);
                    num("TXTRecordGetValuePtr(a) points at bcd",
                        call("_TXTRecordGetValuePtr", {10, txt, put(scratch + 0x1C60, "a"), vl}) == txt + 3 &&
                            memory.read<uint8_t>(vl) == 3);
                }
                // CFNetService's copy, its TXT record both ways, and a stream
                // pair to it, through the CoreGraphics bridge's network half.
                {
                    auto cgcall = [&](const char* sym, std::initializer_list<uint32_t> regs) -> uint32_t {
                        for (uint32_t& r : probe.cpu().r) r = 0;
                        probe.cpu().sp() = scratch + 0xF000;
                        uint32_t i = 0;
                        for (uint32_t v : regs) {
                            if (i < 4) probe.cpu().r[i] = v;
                            else memory.write<uint32_t>(probe.cpu().sp() + (i - 4) * 4, v);
                            ++i;
                        }
                        std::string serr;
                        bridge.cg().call(sym, probe, memory, bridge, &serr);
                        return probe.cpu().r[0];
                    };
                    auto h = [&](CFTypeRef o) { return bridge.handleFor((void*)o); };
                    const uint32_t svc = cgcall("_CFNetServiceCreate",
                        {0, h(CFSTR("local.")), h(CFSTR("_http._tcp")), h(CFSTR("ios32probe")), 8080});
                    const uint32_t copy = svc ? cgcall("_CFNetServiceCreateCopy", {0, svc}) : 0;
                    const uint32_t name = copy ? cgcall("_CFNetServiceGetName", {copy}) : 0;
                    num("CFNetServiceCreateCopy keeps the name",
                        name && CFEqual((CFTypeRef)bridge.objectFor(name), CFSTR("ios32probe")));
                    CFStringRef k = CFSTR("k");
                    CFDataRef v = CFDataCreate(nullptr, (const UInt8*)"v1", 2);
                    CFDictionaryRef d = CFDictionaryCreate(nullptr, (const void**)&k, (const void**)&v, 1,
                                                           &kCFTypeDictionaryKeyCallBacks,
                                                           &kCFTypeDictionaryValueCallBacks);
                    const uint32_t data = cgcall("_CFNetServiceCreateTXTDataWithDictionary", {0, h(d)});
                    const uint32_t back = data ? cgcall("_CFNetServiceCreateDictionaryWithTXTData", {0, data}) : 0;
                    CFTypeRef got = back ? CFDictionaryGetValue((CFDictionaryRef)bridge.objectFor(back), k) : nullptr;
                    num("a TXT dictionary comes back from its data", got && CFEqual(got, v));
                    const uint32_t rs = scratch + 0x1D00, ws = scratch + 0x1D04;
                    memory.write<uint32_t>(rs, 0);
                    memory.write<uint32_t>(ws, 0);
                    cgcall("_CFStreamCreatePairWithSocketToNetService", {0, svc, rs, ws});
                    num("CFStreamCreatePairWithSocketToNetService hands out both streams",
                        memory.read<uint32_t>(rs) != 0 && memory.read<uint32_t>(ws) != 0);
                    // A monitor over the same service: made, of its own type,
                    // started on the TXT record and invalidated.
                    {
                        const uint32_t cb = loader.trapForSymbol("_getpid");
                        const uint32_t mon = cgcall("_CFNetServiceMonitorCreate", {0, svc, cb, 0});
                        const uint32_t type_id = cgcall("_CFNetServiceMonitorGetTypeID", {});
                        num("CFNetServiceMonitorCreate makes a monitor",
                            mon && CFGetTypeID((CFTypeRef)bridge.objectFor(mon)) == type_id);
                        if (mon) {
                            // Unscheduled, a start would wait for ever: refused.
                            num("CFNetServiceMonitorStart off any run loop",
                                cgcall("_CFNetServiceMonitorStart", {mon, 1 /* TXT */, 0}));
                            cgcall("_CFNetServiceMonitorScheduleWithRunLoop",
                                   {mon, h(CFRunLoopGetCurrent()), h(kCFRunLoopDefaultMode)});
                            num("...and on one",
                                cgcall("_CFNetServiceMonitorStart", {mon, 1 /* TXT */, 0}));
                            cgcall("_CFNetServiceMonitorStop", {mon, 0});
                            cgcall("_CFNetServiceMonitorUnscheduleFromRunLoop",
                                   {mon, h(CFRunLoopGetCurrent()), h(kCFRunLoopDefaultMode)});
                            cgcall("_CFNetServiceMonitorInvalidate", {mon});
                        }
                    }
                    CFRelease(d);
                    CFRelease(v);
                }
                // The dynamic store, reached through dlsym by a guest: there
                // is none for a guest, and every call over one says so.
                {
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().r[0] = 0xdead;
                    std::string serr;
                    const bool made = bridge.cg().call("_SCDynamicStoreCreate", probe, memory,
                                                       bridge, &serr);
                    num("SCDynamicStoreCreate answers with no store",
                        made && probe.cpu().r[0] == 0);
                    probe.cpu().r[0] = 0;
                    probe.cpu().r[1] = 0xdead;
                    const bool read = bridge.cg().call("_SCDynamicStoreCopyValue", probe, memory,
                                                       bridge, &serr);
                    num("...and a value read from none is NULL", read && probe.cpu().r[0] == 0);
                }
                // CoreFoundation's no-copy constructors over guest bytes with the
                // default deallocator: lent, so the last release does not hand a
                // guest block to the host's free (which aborts the process).
                {
                    auto cgcall2 = [&](const char* sym, std::initializer_list<uint32_t> regs) -> uint32_t {
                        for (uint32_t& r : probe.cpu().r) r = 0;
                        probe.cpu().sp() = scratch + 0xF000;
                        uint32_t i = 0;
                        for (uint32_t v : regs) {
                            if (i < 4) probe.cpu().r[i] = v;
                            else memory.write<uint32_t>(probe.cpu().sp() + (i - 4) * 4, v);
                            ++i;
                        }
                        std::string serr;
                        bridge.cg().call(sym, probe, memory, bridge, &serr);
                        return probe.cpu().r[0];
                    };
                    const uint32_t bytes = put(scratch + 0x1D40, "lent bytes");
                    const uint32_t data = cgcall2("_CFDataCreateWithBytesNoCopy", {0, bytes, 10, 0});
                    num("CFDataCreateWithBytesNoCopy over guest bytes",
                        data && CFDataGetLength((CFDataRef)bridge.objectFor(data)) == 10 &&
                            CFDataGetBytePtr((CFDataRef)bridge.objectFor(data)) == memory.host(bytes));
                    const uint32_t str = cgcall2("_CFStringCreateWithCStringNoCopy", {0, bytes, kCFStringEncodingUTF8, 0});
                    num("CFStringCreateWithCStringNoCopy over guest bytes",
                        str && CFStringGetLength((CFStringRef)bridge.objectFor(str)) == 10);
                    // The guest's own release, then the handles given back:
                    // either would abort if the bytes had been given away.
                    CFRelease((CFTypeRef)bridge.objectFor(data));
                    CFRelease((CFTypeRef)bridge.objectFor(str));
                    num("...and released without the host freeing them", 1);

                    // A dictionary's two sides, decided apart by its two
                    // callbacks arguments. String keys over plain-pointer
                    // values: the value is a struct whose first word is a
                    // double, which a retain would have read as a class.
                    const uint32_t record = scratch + 0x1D80;
                    const double half = 0.5;
                    memcpy(memory.host(record), &half, 8);
                    // Callbacks of the guest's own: one whose retain is a
                    // framework function (CFRetain, through its import trap)
                    // is objects; one whose retain is the guest's own code,
                    // or none, is plain pointers. (Its own code is run, which
                    // is the case below.)
                    const uint32_t cbs = scratch + 0x1DA0, none = scratch + 0x1DC0;
                    memset(memory.host(cbs), 0, 0x40);
                    memory.write<uint32_t>(cbs + 4, loader.trapForSymbol("_CFRetain"));  // {version, retain, ...}
                    const uint32_t key = bridge.handleFor((void*)CFSTR("label"));
                    const uint32_t mixed = cgcall2("_CFDictionaryCreateMutable", {0, 0, cbs, none});
                    cgcall2("_CFDictionarySetValue", {mixed, key, record});
                    num("a dictionary of plain values keeps the guest's word",
                        cgcall2("_CFDictionaryGetValue", {mixed, key}) == record &&
                            cgcall2("_CFDictionaryContainsValue", {mixed, record}) == 1);
                    // Both sides plain, and a key that is no object at all.
                    const uint32_t plain = cgcall2("_CFDictionaryCreateMutable", {0, 0, 0, 0});
                    cgcall2("_CFDictionarySetValue", {plain, 0x1234, record});
                    num("...and one of plain keys too",
                        cgcall2("_CFDictionaryGetValue", {plain, 0x1234}) == record &&
                            cgcall2("_CFDictionaryContainsKey", {plain, 0x1234}) == 1);
                    // And the CFType one still holds objects, handed back as handles.
                    const uint32_t objects = cgcall2("_CFDictionaryCreateMutable", {0, 0, cbs, cbs});
                    cgcall2("_CFDictionarySetValue", {objects, key, key});
                    const uint32_t back = cgcall2("_CFDictionaryGetValue", {objects, key});
                    num("...and the CFType one still holds objects",
                        ObjCBridge::isHandle(back) && bridge.objectFor(back) == (void*)CFSTR("label"));
                    // A retain and release that are the guest's own code are run
                    // where CoreFoundation runs them, and what the retain
                    // answers is what is kept. A guest's provider map can keep
                    // its scopes alive that way; unrun, each scope died the
                    // moment the code that made it let go. The image's first
                    // `bx lr` stands for both: it answers its first argument,
                    // the allocator, which is null -- so a value that comes
                    // back null is one the retain was asked about.
                    {
                        uint32_t bxlr = 0;
                        for (uint32_t i = 0; i < img.header().n_code && !bxlr; ++i) {
                            const Record& in = img.code()[i];
                            if (in.op == OP_BX && in.rm == 14 && (in.cond & 0xF) == 0xE)
                                for (uint32_t s = 0; s < img.header().n_pcmap; ++s)
                                    if (img.pcmap()[s] == i) {
                                        bxlr = img.header().pcmap_base + s * 2 +
                                               ((in.flags & IF_THUMB) ? 1 : 0);
                                        break;
                                    }
                        }
                        const uint32_t own = scratch + 0x1DF0;
                        memset(memory.host(own), 0, 0x14);
                        memory.write<uint32_t>(own + 4, bxlr);  // retain
                        memory.write<uint32_t>(own + 8, bxlr);  // release
                        const uint32_t kept = cgcall2("_CFDictionaryCreateMutable", {0, 0, cbs, own});
                        cgcall2("_CFDictionarySetValue", {kept, key, record});
                        const bool retained = bxlr && cgcall2("_CFDictionaryContainsKey", {kept, key}) == 1 &&
                                              cgcall2("_CFDictionaryGetValue", {kept, key}) == 0;
                        cgcall2("_CFDictionaryRemoveValue", {kept, key});
                        num("a guest's own value retain is run and its answer kept",
                            retained && cgcall2("_CFDictionaryContainsKey", {kept, key}) == 0);
                        // An array's values cross the same way, one array's
                        // onto another's included. A guest can append a
                        // plist's dictionaries onto an array whose callbacks
                        // are its own; handed to CoreFoundation whole, the
                        // destination kept host addresses and the guest read
                        // back their low halves.
                        const uint32_t two[2] = {key, bridge.handleFor((void*)CFSTR("other"))};
                        const uint32_t words = scratch + 0x1E10;
                        memcpy(memory.host(words), two, sizeof two);
                        const uint32_t source = cgcall2("_CFArrayCreate", {0, words, 2, cbs});
                        const uint32_t bare = cgcall2("_CFArrayCreateMutable", {0, 0, 0});
                        cgcall2("_CFArrayAppendArray", {bare, source, 0, 2});
                        num("an object array appended to a plain one arrives as the guest's handles",
                            cgcall2("_CFArrayGetCount", {bare}) == 2 &&
                                cgcall2("_CFArrayGetValueAtIndex", {bare, 0}) == two[0] &&
                                cgcall2("_CFArrayGetValueAtIndex", {bare, 1}) == two[1]);
                        const uint32_t owned = cgcall2("_CFArrayCreateMutable", {0, 0, own});
                        cgcall2("_CFArrayAppendArray", {owned, source, 0, 2});
                        cgcall2("_CFArrayAppendValue", {owned, record});
                        const bool all_retained = cgcall2("_CFArrayGetCount", {owned}) == 3 &&
                                                  cgcall2("_CFArrayGetValueAtIndex", {owned, 0}) == 0 &&
                                                  cgcall2("_CFArrayGetValueAtIndex", {owned, 2}) == 0;
                        cgcall2("_CFArrayRemoveValueAtIndex", {owned, 1});
                        num("...and into one with a guest's own retain, through it",
                            bxlr && all_retained && cgcall2("_CFArrayGetCount", {owned}) == 2);
                        // A set's too: what the retain answers is what is held
                        // -- null, from this `bx lr`, in the place the word it
                        // was given has -- and a removal and an emptying go
                        // through its release.
                        const uint32_t set = cgcall2("_CFSetCreateMutable", {0, 0, own});
                        cgcall2("_CFSetAddValue", {set, record});
                        auto host_set = static_cast<CFSetRef>(bridge.objectFor(set));
                        const void* member = host_set;
                        const bool one = host_set && CFSetGetCount(host_set) == 1;
                        if (one) CFSetGetValues(host_set, &member);
                        const bool held_answer = one && !member;
                        cgcall2("_CFSetRemoveAllValues", {set});
                        num("a set with a guest's own retain holds what it answers, and empties",
                            bxlr && held_answer && CFSetGetCount(host_set) == 0);
                        // A character past a string's end is U+0000, as 32-bit
                        // CF's release build read on without raising (a guest's
                        // text layout reads it); a tagged-pointer string here raises.
                        const uint32_t abc = bridge.handleFor((void*)CFSTR("abc"));
                        const uint32_t chars = scratch + 0x1E20;
                        memset(memory.host(chars), 0xEE, 8);
                        cgcall2("_CFStringGetCharacters", {abc, 1, 4, chars});
                        num("a character past a string's end is nothing, and a run past it ends in nothing",
                            cgcall2("_CFStringGetCharacterAtIndex", {abc, 1}) == 'b' &&
                                cgcall2("_CFStringGetCharacterAtIndex", {abc, 9}) == 0 &&
                                memory.read<uint16_t>(chars) == 'b' && memory.read<uint16_t>(chars + 2) == 'c' &&
                                memory.read<uint16_t>(chars + 4) == 0 && memory.read<uint16_t>(chars + 6) == 0);
                        // A null string compares as the empty one, where
                        // CoreFoundation read its isa and took the process
                        // down; and a range past the first string's end is
                        // held to it rather than raised over.
                        const auto cmp = [&](const char* sym, std::initializer_list<uint32_t> regs) {
                            return static_cast<int32_t>(cgcall2(sym, regs));
                        };
                        num("a null string compares as the empty one",
                            cmp("_CFStringCompare", {abc, 0, 0}) == 1 &&
                                cmp("_CFStringCompare", {0, abc, 0}) == -1 &&
                                cmp("_CFStringCompare", {0, 0, 0}) == 0 &&
                                cmp("_CFStringCompare", {abc, abc, 0}) == 0 &&
                                cmp("_CFStringCompareWithOptions", {abc, 0, 0, 9, 0}) == 1 &&
                                cmp("_CFStringCompareWithOptions", {abc, abc, 1, 9, 0}) == 1 &&
                                cmp("_CFStringCompareWithOptionsAndLocale", {0, abc, 0, 0, 0, 0}) == -1);
                        // A copy is the kind of container its source was:
                        // CoreFoundation copies a plain array's null
                        // callbacks, and the copy has to read back the same
                        // words rather than handles to whatever they name.
                        const uint32_t plain_copy = cgcall2("_CFArrayCreateMutableCopy", {0, 0, bare});
                        num("a copy of a plain array is plain too",
                            cgcall2("_CFArrayGetCount", {plain_copy}) == 2 &&
                                cgcall2("_CFArrayGetValueAtIndex", {plain_copy, 1}) == two[1]);
                        // And a copy of nothing is refused, where the source
                        // is the word after the allocator: a guest handed
                        // CFArrayCreateMutableCopy the null array the address
                        // book answers, and CoreFoundation dereferenced it.
                        num("a copy of nothing is refused, and an object array still copied",
                            cgcall2("_CFArrayCreateMutableCopy", {0, 0, 0}) == 0 &&
                                cgcall2("_CFArrayGetCount", {cgcall2("_CFArrayCreateCopy", {0, source})}) == 2);
                        // Ownership handed over: no retain, a release of the
                        // guest's own, and CFCopyDescription and CFEqual from
                        // the framework -- RegexKitLite's capture arrays. Its
                        // values are objects, so the host array holds the
                        // objects the handles name, and a framework copying it
                        // retains objects rather than guest words.
                        const uint32_t handed = scratch + 0x1E30;
                        memset(memory.host(handed), 0, 0x14);
                        memory.write<uint32_t>(handed + 8, bxlr);  // release
                        memory.write<uint32_t>(handed + 12, loader.trapForSymbol("_CFCopyDescription"));
                        memory.write<uint32_t>(handed + 16, loader.trapForSymbol("_CFEqual"));
                        const uint32_t captures = cgcall2("_CFArrayCreate", {0, words, 2, handed});
                        auto host_captures = static_cast<CFArrayRef>(bridge.objectFor(captures));
                        num("an array handed its values' ownership holds them as objects",
                            bxlr && host_captures && CFArrayGetCount(host_captures) == 2 &&
                                CFArrayGetValueAtIndex(host_captures, 0) == (const void*)CFSTR("label") &&
                                CFArrayGetValueAtIndex(host_captures, 1) == (const void*)CFSTR("other") &&
                                !bridge.holdsPlainPointers(host_captures) &&
                                bridge.objectFor(cgcall2("_CFArrayGetValueAtIndex", {captures, 1})) ==
                                    (void*)CFSTR("other"));
                    }
                    // And what is known about one goes with it: the allocator
                    // hands the address to the next object, which is not one.
                    {
                        CFMutableDictionaryRef gone =
                            CFDictionaryCreateMutable(nullptr, 0, nullptr, nullptr);
                        bridge.noteHoldsPlainPointers(gone, true, true);
                        const bool before = bridge.holdsPlainKeys(gone);
                        const void* at = gone;
                        CFRelease(gone);
                        num("...and a plain container is forgotten when it goes",
                            before && !bridge.holdsPlainKeys(at) && !bridge.holdsPlainPointers(at));
                    }
                    // A null-callbacks array of handles, as a framework reads
                    // it: the objects they name, in a stand-in -- and one that
                    // holds anything else is handed over as it is.
                    {
                        const uint32_t cell = scratch + 0x1DE0;
                        memory.write<uint32_t>(cell, key);
                        const uint32_t handles = cgcall2("_CFArrayCreate", {0, cell, 1, 0});
                        const void* host = bridge.objectFor(handles);
                        const void* seen = bridge.plainArrayAsObjects(host);
                        num("a plain array of handles reaches a framework as its objects",
                            seen != host && CFArrayGetCount((CFArrayRef)seen) == 1 &&
                                CFArrayGetValueAtIndex((CFArrayRef)seen, 0) == (void*)CFSTR("label"));
                        memory.write<uint32_t>(cell, record);
                        const uint32_t words = cgcall2("_CFArrayCreate", {0, cell, 1, 0});
                        const void* raw = bridge.objectFor(words);
                        num("...and one of anything else as it is",
                            bridge.plainArrayAsObjects(raw) == raw);
                    }
                }
                // The small ones: integer powers, MD2 and MD4, the key manager,
                // the C-locale multibyte calls, ecvt and fcvt, isfinitef, and
                // the 64-bit counter's step.
                {
                    auto fbits = [](float f) { uint32_t b; memcpy(&b, &f, 4); return b; };
                    auto bitsf = [](uint32_t b) { float f; memcpy(&f, &b, 4); return f; };
                    num("__powisf2(2, -2) is a quarter", bitsf(call("___powisf2", {fbits(2.0f), static_cast<uint32_t>(-2)})) == 0.25f);
                    const double three = 3.0;
                    uint64_t tb;
                    memcpy(&tb, &three, 8);
                    call("___powidf2", {static_cast<uint32_t>(tb), static_cast<uint32_t>(tb >> 32), 3});
                    const uint64_t rb = probe.cpu().r[0] | static_cast<uint64_t>(probe.cpu().r[1]) << 32;
                    double r;
                    memcpy(&r, &rb, 8);
                    num("__powidf2(3, 3) is 27", r == 27.0);
                    auto digest = [&](const char* algo, uint32_t len) {
                        const uint32_t ctx = scratch + 0x1E00, out = scratch + 0x1F00;
                        std::string a1 = std::string("_CC_") + algo;
                        call((a1 + "_Init").c_str(), {ctx});
                        call((a1 + "_Update").c_str(), {ctx, put(scratch + 0x1F80, "abc"), 3});
                        call((a1 + "_Final").c_str(), {out, ctx});
                        std::string hex;
                        char b[3];
                        for (uint32_t k = 0; k < len; ++k) {
                            snprintf(b, sizeof b, "%02x", memory.read<uint8_t>(out + k));
                            hex += b;
                        }
                        return hex;
                    };
                    printf("  CC_MD2(abc) = %s\n", digest("MD2", 16).c_str());
                    printf("  CC_MD4(abc) = %s\n", digest("MD4", 16).c_str());
                    call("__keymgr_set_and_unlock_processwide_ptr", {7, 0x1234});
                    num("keymgr keeps a pointer by key", call("__keymgr_get_and_lock_processwide_ptr", {7}) == 0x1234);
                    const uint32_t mb = scratch + 0x1F40;
                    num("wctomb(A) is one byte, wctomb(a hiragana) is refused",
                        call("_wctomb", {mb, 'A'}) == 1 && memory.read<uint8_t>(mb) == 'A' &&
                            call("_wctomb", {mb, 0x3042}) == UINT32_MAX);
                    const uint32_t wsrc = scratch + 0x1F50, srcp = scratch + 0x1F60;
                    memory.write<uint32_t>(wsrc, 'h');
                    memory.write<uint32_t>(wsrc + 4, 'i');
                    memory.write<uint32_t>(wsrc + 8, 0);
                    memory.write<uint32_t>(srcp, wsrc);
                    num("wcsrtombs converts two and leaves src null",
                        call("_wcsrtombs", {mb, srcp, 8, 0}) == 2 && memory.read<uint32_t>(srcp) == 0 &&
                            memcmp(memory.host(mb), "hi", 3) == 0);
                    const double pi = 3.14159;
                    uint64_t pb;
                    memcpy(&pb, &pi, 8);
                    const uint32_t dp = scratch + 0x1F70, sg = scratch + 0x1F74;
                    const uint32_t e = call("_ecvt", {static_cast<uint32_t>(pb), static_cast<uint32_t>(pb >> 32), 3, dp});
                    // The fourth argument is on the stack.
                    printf("  ecvt(3.14159, 3) = \"%s\" decpt %d\n", e ? (const char*)memory.host(e) : "(null)",
                           memory.read<int32_t>(dp));
                    (void)sg;
                    num("__isfinitef(inf) is 0", call("___isfinitef", {fbits(INFINITY)}));
                    const uint32_t ctr = scratch + 0x1F78;
                    memory.write<uint64_t>(ctr, 0xFFFFFFFFull);
                    call("_OSAtomicIncrement64", {ctr});
                    num("OSAtomicIncrement64 carries into the high word", memory.read<uint64_t>(ctr) == 0x100000000ull &&
                                                                              probe.cpu().r[1] == 1);
                }
            }

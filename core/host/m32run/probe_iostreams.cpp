// Part of core/host/m32run.cpp: main's probe --iostreams.
        if (do_iostreams) {
            hdr("libstdc++ iostreams");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50031000u;
            std::string perr;
            if (!memory.mapRange(scratch, 8192, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 8192);
            probe.cpu().sp() = scratch + 8192 - 256;

            auto shim = [&](const char* sym,
                            std::initializer_list<uint32_t> args) -> bool {
                unsigned i = 0;
                for (uint32_t v : args) probe.cpu().r[i++] = v;
                probe.cpu().lr() = 0;
                std::string serr;
                if (bridge.libc().call(sym, probe, bridge, &serr)) return true;
                printf("  %s: \033[33m%s\033[0m\n", sym,
                       serr.empty() ? "no shim" : serr.c_str());
                return false;
            };
            // A std::string as the guest's own inlined half reads one: the
            // field holds the characters and the length is three words in
            // front of them.
            auto gstring = [&](uint32_t at) -> std::string {
                const uint32_t data = memory.read<uint32_t>(at);
                if (data < 12) return "<null>";
                const uint32_t n = memory.read<uint32_t>(data - 12);
                if (n > 4096) return "<wild>";
                return std::string((const char*)memory.host(data), n);
            };
            // The virtual base, found the way a guest's own constructor and
            // destructor find it.
            auto vbase = [&](uint32_t self) -> int32_t {
                const uint32_t vptr = memory.read<uint32_t>(self);
                return vptr < 12 ? 0 : (int32_t)memory.read<uint32_t>(vptr - 12);
            };

            // The standard streams, laid out the way the data bind lays them
            // out. What is under test is the arithmetic `std::endl` inlines --
            // load the vptr, take the word three in front of it -- because a
            // cell of zeroes makes that a read at -12, and a guest that ends a
            // line on an unbound std::cerr dies there.
            {
                const uint32_t cell = scratch + 4096;
                const uint32_t vt = scratch + 4096 + 256;
                bridge.libc().layOutStandardStream(cell, vt, 1 /* cerr */);
                const uint32_t vptr = memory.read<uint32_t>(cell);
                printf("  cerr: vbase %u, flags %#x, streambuf %u\n",
                       vptr >= 12 ? memory.read<uint32_t>(vptr - 12) : 0,
                       memory.read<uint32_t>(cell + 8 + 12),
                       memory.read<uint32_t>(cell + 8 + 120));
                const char* line = "a line from the guest";
                memcpy(memory.host(scratch + 5000), line, strlen(line) + 1);
                shim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostrea"
                     "mIT_T0_ES6_PKS3_i",
                     {cell, scratch + 5000, (uint32_t)strlen(line)});
                // std::endl: put the newline, then flush. The line goes to the
                // host's log, which is where the test reads it back.
                shim("__ZNSo3putEc", {cell, '\n'});
                shim("__ZNSo5flushEv", {cell});
            }

            // The same call, reported the other way round. The libstdc++
            // block above prints a line when a symbol has no shim and carries
            // on; the libc++ block below is testing symbols that were written
            // last and never run, so a missing one is the finding and has to
            // say the name loudly enough to be read in a diff.
            auto lshim = [&](const char* sym,
                             std::initializer_list<uint32_t> args) -> bool {
                unsigned i = 0;
                for (uint32_t v : args) probe.cpu().r[i++] = v;
                probe.cpu().lr() = 0;
                std::string serr;
                if (bridge.libc().call(sym, probe, bridge, &serr)) return true;
                printf("  NOT ANSWERED %s%s%s\n", sym, serr.empty() ? "" : ": ",
                       serr.c_str());
                return false;
            };

            const uint32_t text = scratch + 0x40;
            memcpy(memory.host(text), "shader v", 8);
            const uint32_t slot = scratch + 0x80;

            // An ostringstream, which is what Unity builds every one of its
            // shaders in: literals and numbers streamed in, the whole thing
            // asked for once at the end.
            const uint32_t oss = scratch + 0x100;
            shim("__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEEC1E"
                 "St13_Ios_Openmode", {oss, 0x10});
            printf("  ostringstream: vbase %d, ios vptr %s, buf vptr %s\n",
                   vbase(oss), memory.read<uint32_t>(oss + 44) ? "set" : "null",
                   memory.read<uint32_t>(oss + 4) ? "set" : "null");
            shim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostream"
                 "IT_T0_ES6_PKS3_i", {oss, text, 8});
            shim("__ZNSolsEi", {oss, (uint32_t)-42});
            memory.write<uint32_t>(slot, 0);
            shim("__ZNKSt15basic_stringbufIcSt11char_traitsIcESaIcEE3strEv",
                 {slot, oss + 4});
            printf("  ostringstream str = \"%s\"\n", gstring(slot).c_str());
            // The formatting state the stream carries, set the way a guest's
            // own inlined setf() and width() would: hex is 8 and left is 0x20
            // in _M_flags, and width and fill live beside it. The point is
            // that the shim reads them at all -- an insertion that ignored
            // them would answer "2a" for both of these.
            memory.write<uint32_t>(oss + 44 + 12, memory.read<uint32_t>(oss + 44 + 12) | 8);
            memory.write<uint32_t>(oss + 44 + 8, 6);      // width
            memory.write<uint8_t>(oss + 44 + 117, 1);     // fill_init
            memory.write<uint8_t>(oss + 44 + 116, '.');   // fill
            shim("__ZNSolsEj", {oss, 42});
            memory.write<uint32_t>(slot, 0);
            shim("__ZNKSt15basic_stringbufIcSt11char_traitsIcESaIcEE3strEv",
                 {slot, oss + 4});
            printf("  after hex and width(6): \"%s\", width now %u\n",
                   gstring(slot).c_str(), memory.read<uint32_t>(oss + 44 + 8));
            // What a guest that inlined its own destructor reads at obj+40:
            // the stringbuf's _M_string, which has to be a representation it
            // can take the reference count off and destroy -- and, for one
            // that inlined str(), the text itself.
            const uint32_t rep = memory.read<uint32_t>(oss + 40);
            printf("  ostringstream _M_string: %s\n",
                   (rep >= 12 && (int32_t)memory.read<uint32_t>(rep - 4) == 0)
                       ? ("\"" + gstring(oss + 40) + "\", unshared").c_str() : "MISSING");
            shim("__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED1Ev", {oss});
            {
                std::string serr;
                probe.cpu().r[0] = slot;
                probe.cpu().r[1] = oss + 4;
                printf("  after the destructor, str() %s\n",
                       bridge.libc().call(
                           "__ZNKSt15basic_stringbufIcSt11char_traitsIcESaIcEE3strEv",
                           probe, bridge, &serr) ? "STILL ANSWERS" : "is refused");
            }

            // A stringstream, which is the one a guest dies on. Its
            // ostream is eight bytes in and its stringbuf twelve, so an
            // insertion arrives on a *secondary* vptr and has to reach
            // basic_ios through that one's own virtual-base offset.
            const uint32_t ss = scratch + 0x400;
            shim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC1E"
                 "St13_Ios_Openmode", {ss, 0x18});
            printf("  stringstream: vbase from the ostream %d, from the whole %d\n",
                   vbase(ss + 8), vbase(ss));
            shim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostream"
                 "IT_T0_ES6_PKS3_i", {ss + 8, text, 6});
            memory.write<uint32_t>(slot, 0);
            shim("__ZNKSt15basic_stringbufIcSt11char_traitsIcESaIcEE3strEv",
                 {slot, ss + 12});
            printf("  stringstream str = \"%s\"\n", gstring(slot).c_str());
            // And back out through the istream half, which falls through to
            // uflow because the get area is empty by construction.
            std::string read_back;
            for (int i = 0; i < 3; ++i) {
                shim("__ZNSi3getEv", {ss});
                read_back.push_back((char)(probe.cpu().r[0] & 0xFF));
            }
            shim("__ZNSi5seekgExSt12_Ios_Seekdir", {ss, 0, 0, 0});
            shim("__ZNSi3getEv", {ss});
            printf("  stringstream get x3 = \"%s\", after seekg '%c'\n",
                   read_back.c_str(), (char)(probe.cpu().r[0] & 0xFF));
            shim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev", {ss});
            // ignore(INT_MAX, '\n'): the rest of a line dropped, the newline
            // taken with it and counted, the next line where get() starts.
            {
                // The text well clear of the stream: a stringstream is more
                // than 0x80 bytes, and constructing it over the text zeroed it.
                const uint32_t ss2 = scratch + 0x1300, line = scratch + 0x1600;
                memcpy(memory.host(line), "ab\ncd", 6);
                shim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC1E"
                     "St13_Ios_Openmode", {ss2, 0x18});
                shim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostream"
                     "IT_T0_ES6_PKS3_i", {ss2 + 8, line, 5});
                shim("__ZNSi6ignoreEii", {ss2, 0x7FFFFFFF, '\n'});
                shim("__ZNSi6gcountEv", {ss2});
                const uint32_t dropped = probe.cpu().r[0];
                shim("__ZNSi3getEv", {ss2});
                printf("  ignore(max, '\\n') dropped %u, then get '%c'\n", dropped,
                       (char)(probe.cpu().r[0] & 0xFF));
                shim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev", {ss2});
            }
            // get(buf, n): the first line without its newline, which stays to
            // be read next -- getline's twin with the one difference.
            {
                const uint32_t ss4 = scratch + 0x1300, line = scratch + 0x1600,
                               buf = scratch + 0x1680;
                memcpy(memory.host(line), "ab\ncd", 6);
                shim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC1E"
                     "St13_Ios_Openmode", {ss4, 0x18});
                shim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostream"
                     "IT_T0_ES6_PKS3_i", {ss4 + 8, line, 5});
                shim("__ZNSi3getEPci", {ss4, buf, 16});
                shim("__ZNSi6gcountEv", {ss4});
                const uint32_t got = probe.cpu().r[0];
                shim("__ZNSi3getEv", {ss4});
                printf("  get(buf, 16) read \"%s\" (%u), then get '%s'\n",
                       (const char*)memory.host(buf), got,
                       (probe.cpu().r[0] & 0xFF) == '\n' ? "\\n" : "?");
                shim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev", {ss4});
            }
            // putback and unget over the same kind of stream: a character read
            // and handed back is read again, one that is not the character
            // behind the get pointer is refused with badbit, and sync answers
            // 0 for a stream that is good. A guest's tokenizer does this.
            {
                const uint32_t ss3 = scratch + 0x1700, word = scratch + 0x1A00;
                memcpy(memory.host(word), "xy", 3);
                shim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC1E"
                     "St13_Ios_Openmode", {ss3, 0x18});
                shim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostream"
                     "IT_T0_ES6_PKS3_i", {ss3 + 8, word, 2});
                shim("__ZNSi3getEv", {ss3});
                const char first = (char)(probe.cpu().r[0] & 0xFF);
                shim("__ZNSi7putbackEc", {ss3, (uint32_t)first});
                shim("__ZNSi3getEv", {ss3});
                const char again = (char)(probe.cpu().r[0] & 0xFF);
                shim("__ZNSi5ungetEv", {ss3});
                shim("__ZNSi3getEv", {ss3});
                const char unget = (char)(probe.cpu().r[0] & 0xFF);
                shim("__ZNSi4syncEv", {ss3});
                const int32_t synced = (int32_t)probe.cpu().r[0];
                shim("__ZNSi7putbackEc", {ss3, 'q'});
                const uint32_t ios = ss3 + (uint32_t)vbase(ss3);
                const uint32_t state = memory.read<uint32_t>(ios + 20);
                printf("  putback '%c' then get '%c', unget then get '%c', sync %d, "
                       "a stranger put back sets badbit %s\n", first, again, unget, synced,
                       (state & 1) ? "yes" : "no");
                shim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev", {ss3});
            }
            // The same two asked of the buffer and not the stream, where the
            // characters are kept on this side: sungetc answers the character
            // it stepped back over, and the next get reads it again.
            // Then the two sentries' operator bool, out of line: yes on a
            // good stream and no on one with badbit, the byte each
            // constructor left.
            {
                const uint32_t ss5 = scratch + 0x1700, word = scratch + 0x1A00,
                               guard = scratch + 0x1A40;
                const char* sungetc = "__ZNSt15basic_streambufIcSt11char_traitsIcEE7sungetcEv";
                const char* sputbackc = "__ZNSt15basic_streambufIcSt11char_traitsIcEE9sputbackcEc";
                memcpy(memory.host(word), "xy", 3);
                shim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC1E"
                     "St13_Ios_Openmode", {ss5, 0x18});
                shim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostream"
                     "IT_T0_ES6_PKS3_i", {ss5 + 8, word, 2});
                const uint32_t ios = ss5 + (uint32_t)vbase(ss5);
                const uint32_t buf = memory.read<uint32_t>(ios + 120);
                shim("__ZNSi3getEv", {ss5});
                shim(sungetc, {buf});
                const char back = (char)probe.cpu().r[0];
                shim("__ZNSi3getEv", {ss5});
                const char again = (char)(probe.cpu().r[0] & 0xFF);
                shim("__ZNSi3getEv", {ss5});
                shim(sputbackc, {buf, 'y'});
                const char named = (char)probe.cpu().r[0];
                shim(sputbackc, {buf, 'q'});
                const int32_t stranger = (int32_t)probe.cpu().r[0];
                shim(sungetc, {buf});
                shim(sungetc, {buf});
                printf("  a string stream's buffer: sungetc '%c' then get '%c', sputbackc '%c', "
                       "a stranger %d, at the start %d\n", back, again, named, stranger,
                       (int32_t)probe.cpu().r[0]);
                auto asked = [&](const char* ctor, const char* op, uint32_t at, uint32_t stream) {
                    memset(memory.host(at), 0xEE, 8);
                    shim(ctor, {at, stream, 0});
                    probe.cpu().r[0] = 0xDEADBEEF;
                    shim(op, {at});
                    return probe.cpu().r[0];
                };
                const uint32_t out_ok = asked("__ZNSo6sentryC1ERSo", "__ZNKSo6sentrycvbEv", guard, ss5 + 8);
                const uint32_t in_ok = asked("__ZNSi6sentryC1ERSib", "__ZNKSi6sentrycvbEv", guard + 8, ss5);
                memory.write<uint32_t>(ios + 20, 1);
                const uint32_t out_bad = asked("__ZNSo6sentryC1ERSo", "__ZNKSo6sentrycvbEv", guard, ss5 + 8);
                const uint32_t in_bad = asked("__ZNSi6sentryC1ERSib", "__ZNKSi6sentrycvbEv", guard + 8, ss5);
                printf("  sentry operator bool: ostream %u, istream %u, on a bad stream %u and %u\n",
                       out_ok, in_ok, out_bad, in_bad);
                memory.write<uint32_t>(ios + 20, 0);
                shim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev", {ss5});
            }
            // An istrstream over the caller's own characters.
            {
                const uint32_t is = scratch + 0x1700, text = scratch + 0x1A00, v = scratch + 0x1A40;
                memcpy(memory.host(text), "12 ab", 6);
                shim("__ZNSt10istrstreamC1EPKc", {is, text});
                memory.write<uint32_t>(v, 0);
                shim("__ZNSirsERi", {is, v});
                const uint32_t first = memory.read<uint32_t>(v);
                shim("__ZNSirsERi", {is, v});
                const uint32_t ios = is + memory.read<uint32_t>(memory.read<uint32_t>(is) - 12);
                printf("  istrstream: %u, then state %u\n", first, memory.read<uint32_t>(ios + 20));
                shim("__ZNSt10istrstreamD1Ev", {is});
            }
            // std::list's reverse, over a ring of a header and three nodes:
            // each node's two links exchanged, once round.
            {
                const uint32_t h = scratch + 0x1A40, n1 = h + 8, n2 = h + 16, n3 = h + 24;
                const uint32_t ring[4] = {h, n1, n2, n3};
                for (int i = 0; i < 4; ++i) {
                    memory.write<uint32_t>(ring[i], ring[(i + 1) % 4]);
                    memory.write<uint32_t>(ring[i] + 4, ring[(i + 3) % 4]);
                }
                shim("__ZNSt15_List_node_base7reverseEv", {h});
                printf("  list reverse: %s\n",
                       memory.read<uint32_t>(h) == n3 && memory.read<uint32_t>(n3) == n2 &&
                               memory.read<uint32_t>(n2) == n1 && memory.read<uint32_t>(n1) == h &&
                               memory.read<uint32_t>(h + 4) == n1 && memory.read<uint32_t>(n1 + 4) == n2
                           ? "n3 n2 n1"
                           : "WRONG");
            }
            // A locale by name: "C" is the classic one, the same word the
            // default constructor leaves.
            {
                const uint32_t l1 = scratch + 0x1A80, l2 = scratch + 0x1A84, cname = scratch + 0x1A88;
                memcpy(memory.host(cname), "C", 2);
                shim("__ZNSt6localeC1Ev", {l1});
                shim("__ZNSt6localeC1EPKc", {l2, cname});
                printf("  locale(\"C\") is the classic locale: %s\n",
                       memory.read<uint32_t>(l1) == memory.read<uint32_t>(l2) && memory.read<uint32_t>(l2)
                           ? "yes" : "no");
            }

            // The file streams, which are shadowed by a host FILE* rather than
            // laid out. Written and read back through the same shims a guest
            // reaches, so the openmode translation is under test too.
            const char* tmp = getenv("TMPDIR");
            std::string path = std::string(tmp && *tmp ? tmp : "/tmp") +
                               "/ios32-iostreams-probe.txt";
            const uint32_t gpath = scratch + 0x600;
            memcpy(memory.host(gpath), path.c_str(), path.size() + 1);
            // A file stream is 664 bytes -- the filebuf at 8, basic_ios at 528
            // under clang or 524 under gcc -- so each one gets the top of the
            // scratch page, one at a time. Where basic_ios is, is read the way
            // a guest reads it through a pointer: the virtual-base offset
            // three words in front of the vptr. IOS32_STREAM_LAYOUT picks the
            // layout, and the suite runs this both ways.
            const uint32_t ofs = scratch + 0x1C00, ifs = scratch + 0x1C00;
            auto iosOf = [&](uint32_t obj) {
                const uint32_t vptr = memory.read<uint32_t>(obj);
                return obj + memory.read<uint32_t>(vptr - 12);
            };
            shim("__ZNSt14basic_ofstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode",
                 {ofs, gpath, 0x10});
            shim("__ZNSo5writeEPKci", {ofs, text, 8});
            shim("__ZNSt14basic_ofstreamIcSt11char_traitsIcEED1Ev", {ofs});
            shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode",
                 {ifs, gpath, 0x08});
            const uint32_t into = scratch + 0xA00;
            memset(memory.host(into), 0, 32);
            shim("__ZNSi4readEPci", {ifs, into, 8});
            // gcount() with it: read() returns the stream, so the count is the
            // only way a caller learns how much arrived, and CryptoPP's
            // FileStore is built on the pair.
            shim("__ZNSi6gcountEv", {ifs});
            const uint32_t got8 = probe.cpu().r[0];
            const uint32_t state8 = memory.read<uint32_t>(iosOf(ifs) + 20);
            // And again past the end, which is the case that says the count is
            // kept rather than guessed: the same call, a shorter answer.
            shim("__ZNSi4readEPci", {ifs, into + 16, 8});
            shim("__ZNSi6gcountEv", {ifs});
            printf("  fstream round trip = \"%.8s\", state %u, gcount %u then %u\n",
                   (const char*)memory.host(into), state8, got8, probe.cpu().r[0]);
            shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev", {ifs});
            // And opened the way an inlined ifstream::open opens it: the
            // stream made with no name, then its filebuf -- eight bytes in --
            // opened directly, then read through the stream. Ogre's
            // FileSystemArchive does exactly this, and a read that looks for
            // the state under the filebuf's address finds none when the open
            // has put it under the stream's.
            shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1Ev", {ifs});
            shim("__ZNSt13basic_filebufIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode",
                 {ifs + 8, gpath, 0x0C});
            memset(memory.host(into), 0, 32);
            shim("__ZNSi4readEPci", {ifs, into, 8});
            printf("  filebuf opened, stream read = \"%.8s\"\n", (const char*)memory.host(into));
            shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev", {ifs});
            // sgetc and sbumpc on such a stream's filebuf, which is what an
            // istreambuf_iterator over rdbuf() calls: a look that does not
            // move, then two takes, then a look at what is next. Its six
            // pointers are null and its underflow is ours.
            {
                shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode",
                     {ifs, gpath, 0x08});
                std::string seen;
                for (const char* s : {"5sgetcEv", "5sgetcEv", "6sbumpcEv", "6sbumpcEv", "5sgetcEv"}) {
                    shim((std::string("__ZNSt15basic_streambufIcSt11char_traitsIcEE") + s).c_str(),
                         {ifs + 8});
                    const int32_t c = (int32_t)probe.cpu().r[0];
                    if (!seen.empty()) seen += ' ';
                    seen += c < 0 ? std::string("EOF") : std::string(1, (char)c);
                }
                printf("  filebuf sgetc and sbumpc: %s\n", seen.c_str());
                shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev", {ifs});
            }
            // getcwd(NULL, 0), which allocates the answer for the caller. Torque's
            // current directory is asked that way.
            {
                shim("_getcwd", {0, 0});
                const uint32_t got = probe.cpu().r[0];
                char host_cwd[1024] = {0};
                ::getcwd(host_cwd, sizeof host_cwd);
                printf("  getcwd(NULL, 0) %s\n",
                       got && strcmp((const char*)memory.host(got), host_cwd) == 0
                           ? "allocates the path"
                           : "answers nothing");
            }
            // memchr(s, 0, -1), Free Pascal's strlen for a PChar: a length past
            // the end of the memory means "until you find it".
            {
                const uint32_t s = scratch + 0xC00;
                memcpy(memory.host(s), "pascal", 7);
                shim("_memchr", {s, 0, 0xFFFFFFFFu});
                printf("  memchr(s, 0, -1) %d past the start\n",
                       probe.cpu().r[0] ? (int)(probe.cpu().r[0] - s) : -1);
            }
            // The wide printf's own conversions: %S and %ls a wchar_t string,
            // %lc a wide character, %s still a narrow one. A guest's
            // archive names came back as their own format.
            {
                const uint32_t wbuf = scratch + 0xD00, wfmt = scratch + 0xE00,
                               wstr = scratch + 0xE80, nstr = scratch + 0xEC0,
                               ap = scratch + 0xEE0;
                auto putw = [&](uint32_t at, const char32_t* text) {
                    for (;; at += 4, ++text) {
                        memory.write<uint32_t>(at, (uint32_t)*text);
                        if (!*text) break;
                    }
                };
                putw(wfmt, U"%S_%lc|%s");
                putw(wstr, U"ab");
                memcpy(memory.host(nstr), "n", 2);
                memory.write<uint32_t>(ap, wstr);
                memory.write<uint32_t>(ap + 4, 0x65E5);  // a character outside ASCII
                memory.write<uint32_t>(ap + 8, nstr);
                shim("_vswprintf", {wbuf, 32, wfmt, ap});
                std::string got;
                for (uint32_t at = wbuf;; at += 4) {
                    const uint32_t c = memory.read<uint32_t>(at);
                    if (!c) break;
                    got += c < 0x80 ? (char)c : c == 0x65E5 ? 'J' : '?';
                }
                printf("  vswprintf %%S %%lc %%s = \"%s\", %d characters\n", got.c_str(),
                       (int)probe.cpu().r[0]);
            }
            // getopt over a guest argv: grouped flags, an argument that
            // follows its option, and the end at the first operand. A guest
            // can call it at launch.
            {
                const uint32_t argv = scratch + 0xF00, strs = scratch + 0xF40;
                const char* words[] = {"prog", "-ab", "-c", "val", "rest"};
                uint32_t at = strs;
                for (int i = 0; i < 5; ++i) {
                    const size_t n = strlen(words[i]) + 1;
                    memcpy(memory.host(at), words[i], n);
                    memory.write<uint32_t>(argv + i * 4, at);
                    at += (uint32_t)n;
                }
                const uint32_t spec = at;
                memcpy(memory.host(spec), "abc:", 5);
                std::string seen;
                for (int i = 0; i < 6; ++i) {
                    shim("_getopt", {5, argv, spec});
                    const int32_t c = (int32_t)probe.cpu().r[0];
                    if (c == -1) break;
                    seen += (char)c;
                }
                printf("  getopt over -ab -c val rest = \"%s\"\n", seen.c_str());
            }
            // sbrk, as a dlmalloc with MORECORE = sbrk uses it: the break
            // first, then growth that starts where the break was, then a
            // shrink, then a request past what the break may reach.
            // A guest's static initialiser can ask for it.
            {
                shim("_sbrk", {0});
                const uint32_t first = probe.cpu().r[0];
                shim("_sbrk", {0x10000});
                const uint32_t grown = probe.cpu().r[0];
                shim("_sbrk", {0});
                const uint32_t after = probe.cpu().r[0];
                const bool writable = first != 0xFFFFFFFFu && memory.isWritable(first);
                shim("_sbrk", {(uint32_t)-0x8000});
                shim("_sbrk", {0});
                const uint32_t shrunk = probe.cpu().r[0];
                shim("_sbrk", {0x7FFF0000u});
                const uint32_t refused = probe.cpu().r[0];
                printf("  sbrk: grows from the break %s, by what was asked %s, "
                       "shrinks %s, refuses past its end %s, writable %s\n",
                       grown == first ? "yes" : "no", after - first == 0x10000 ? "yes" : "no",
                       shrunk - first == 0x8000 ? "yes" : "no",
                       refused == 0xFFFFFFFFu ? "yes" : "no", writable ? "yes" : "no");
            }
            // What readIsa may copy straight out of the window: a readable
            // region, but not the null page under the image, not a hole, and
            // not a word that runs off the end of what is mapped.
            {
                const uint32_t heap_at = 0x40000000u;  // kGuestHeapBase
                // Between the main stack and the object heap, which nothing
                // maps. 0x20000000 was the hole once, and is where malloc's
                // low arena begins now; see kLowMallocBase.
                const uint32_t hole = 0x38000000u;
                printf("  window readable: heap %s, null page %s, hole %s, past the end %s\n",
                       memory.readable(heap_at, 8) ? "yes" : "no",
                       memory.readable(0x10, 8) ? "yes" : "no",
                       memory.isMapped(hole) ? "mapped?" : memory.readable(hole, 8) ? "yes" : "no",
                       memory.readable(memory.regionEnd(heap_at) - 4, 8) ? "yes" : "no");
            }

            // "Does this file exist?" as a guest asks it: construct an
            // ifstream on the name and read the state word straight back.
            // A camera-tracking SDK asks exactly this way, and the name it asks
            // about is the empty string whenever the bundle has no such
            // resource -- pathForResource: answered nil. So the three cases
            // have to be told apart: a stream nobody has named yet is good, a
            // name that cannot be opened fails, and the empty name is a name
            // that cannot be opened rather than a stream nobody named.
            const uint32_t probe_ifs = scratch + 0x1C00;
            const uint32_t gmissing = scratch + 0x1000, gempty = scratch + 0x1100;
            const std::string missing = path + ".not-here";
            memcpy(memory.host(gmissing), missing.c_str(), missing.size() + 1);
            memory.write<uint8_t>(gempty, 0);
            auto state_after = [&](std::initializer_list<uint32_t> ctor) {
                shim(ctor.size() == 1
                         ? "__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1Ev"
                         : "__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1EPKc"
                           "St13_Ios_Openmode",
                     ctor);
                const uint32_t st = memory.read<uint32_t>(iosOf(probe_ifs) + 20);
                shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev",
                     {probe_ifs});
                return st;
            };
            printf("  ifstream state: unnamed %u, missing %u, empty name %u\n",
                   state_after({probe_ifs}),
                   state_after({probe_ifs, gmissing, 0x0C}),
                   state_after({probe_ifs, gempty, 0x0C}));
            // And the stand-in vtable those objects carry. basic_istream
            // declares one virtual -- its destructor -- and basic_ifstream adds
            // none, so two slots are the whole table; a guest that holds its
            // stream by pointer and deletes it goes through the second, and
            // through zero before this. The offset in front is where basic_ios
            // really is, and the filebuf at 8 is a filebuf with its own vptr.
            shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_"
                 "Openmode", {probe_ifs, gpath, 0x08});
            {
                const uint32_t vptr = memory.read<uint32_t>(probe_ifs);
                printf("  ifstream vtable: vbase %d, dtor slots %s\n",
                       (int32_t)memory.read<uint32_t>(vptr - 12),
                       memory.read<uint32_t>(vptr) && memory.read<uint32_t>(vptr + 4)
                           ? "both set"
                           : "MISSING");
                // The filebuf's own table, which rdbuf()->pubsetbuf() calls
                // through at slot 3 -- a guest's first act on its log can be
                // that -- and the stream's buffer as basic_ios names it.
                const uint32_t fbuf = probe_ifs + 8;
                const uint32_t fvptr = memory.read<uint32_t>(fbuf);
                printf("  ifstream filebuf: vptr %s, setbuf slot %s, rdbuf %s\n",
                       fvptr ? "set" : "MISSING",
                       fvptr && memory.read<uint32_t>(fvptr + 12) ? "set" : "MISSING",
                       memory.read<uint32_t>(iosOf(probe_ifs) + 120) == fbuf ? "the filebuf"
                                                                           : "elsewhere");
                // And rdbuf() asked of the ifstream itself, out of line: the
                // same filebuf, not a word read out of the stream.
                probe.cpu().r[0] = 0;
                shim("__ZNKSt14basic_ifstreamIcSt11char_traitsIcEE5rdbufEv", {probe_ifs});
                printf("  ifstream::rdbuf(): %s\n",
                       probe.cpu().r[0] == fbuf ? "the filebuf" : "elsewhere");
                // sungetc on that filebuf: the file steps back one character,
                // which is the answer and what the next get reads.
                {
                    shim("__ZNSi3getEv", {probe_ifs});
                    shim("__ZNSi3getEv", {probe_ifs});
                    const uint32_t second = probe.cpu().r[0];
                    shim("__ZNSt15basic_streambufIcSt11char_traitsIcEE7sungetcEv", {fbuf});
                    const uint32_t back = probe.cpu().r[0];
                    shim("__ZNSi3getEv", {probe_ifs});
                    printf("  a filebuf's sungetc: %s, and the next get %s\n",
                           second != 0xFFFFFFFFu && back == second ? "the character behind"
                                                                   : "something else",
                           probe.cpu().r[0] == second ? "reads it again" : "reads another");
                }
                shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev",
                     {probe_ifs});
            }
            // The same question asked of a std::fstream, the way a guest
            // can ask it: construct on the name with in|out, and
            // test the state word at +548 with no call in between.
            {
                auto fstream_state = [&](uint32_t name) {
                    shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1EPKcSt13_"
                         "Ios_Openmode", {probe_ifs, name, 0x18});
                    const uint32_t st = memory.read<uint32_t>(iosOf(probe_ifs) + 20);
                    shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev", {probe_ifs});
                    return st;
                };
                const uint32_t missing_st = fstream_state(gmissing);
                printf("  fstream state: missing %u, present %u\n", missing_st,
                       fstream_state(gpath));
                // Its texture index is read `while (!(state & eofbit))`, so a
                // read that runs off the end has to say so at the same word.
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1EPKcSt13_"
                     "Ios_Openmode", {probe_ifs, gpath, 0x0C});
                shim("__ZNSi4readEPci", {probe_ifs, into, 100});
                const uint32_t short_st = memory.read<uint32_t>(iosOf(probe_ifs) + 20);
                // And a stream that has failed stays put: tellg answers -1
                // and seekg does nothing. A guest may walk its own load
                // commands until tellg passes their end.
                shim("__ZNSi5tellgEv", {scratch + 0x1480, probe_ifs});
                const int32_t failed_at = memory.read<int32_t>(scratch + 0x1480);
                shim("__ZNSi5seekgExSt12_Ios_Seekdir", {probe_ifs, 0, 0, 0});
                shim("__ZNSi5tellgEv", {scratch + 0x1480, probe_ifs});
                printf("  a failed fstream's tellg %d, and after seekg(0) %d\n", failed_at,
                       memory.read<int32_t>(scratch + 0x1480));
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev", {probe_ifs});
                // And the ostream half, which an inserter is handed at +8 and
                // which finds the same stream through its own table.
                const std::string path2 = path + ".fstream";
                const uint32_t gpath2 = scratch + 0x1200;
                memcpy(memory.host(gpath2), path2.c_str(), path2.size() + 1);
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1EPKcSt13_"
                     "Ios_Openmode", {probe_ifs, gpath2, 0x30});
                shim("__ZNSo5writeEPKci", {probe_ifs + 8, text, 8});
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev", {probe_ifs});
                char back[16] = {0};
                if (FILE* f = ::fopen(path2.c_str(), "rb")) {
                    (void)::fread(back, 1, 8, f);
                    ::fclose(f);
                }
                ::remove(path2.c_str());
                printf("  fstream short read state %u; written through +8 \"%.8s\"\n",
                       short_st, back);
                // ios::ate, which is how a guest sizes a file: open at the
                // end and ask tellg(). A guest can open its config with
                // in|ate|binary.
                const uint32_t pos = scratch + 0x1480;
                auto size_by_ate = [&](const char* ctor) {
                    shim(ctor, {probe_ifs, gpath, 0x0E});
                    shim("__ZNSi5tellgEv", {pos, probe_ifs});
                    return memory.read<uint32_t>(pos);
                };
                const uint32_t by_ifstream = size_by_ate(
                    "__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode");
                shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev", {probe_ifs});
                const uint32_t by_fstream = size_by_ate(
                    "__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode");
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev", {probe_ifs});
                printf("  opened with ate, tellg says ifstream %u, fstream %u\n",
                       by_ifstream, by_fstream);
                // Made with the default constructor and opened afterwards, as
                // a guest can do: is_open, the state word, and a read.
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1Ev", {probe_ifs});
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEE7is_openEv", {probe_ifs});
                const uint32_t before_open = probe.cpu().r[0];
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode",
                     {probe_ifs, gpath, 0x0C});
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEE7is_openEv", {probe_ifs});
                const uint32_t after_open = probe.cpu().r[0];
                memset(memory.host(into), 0, 16);
                shim("__ZNSi4readEPci", {probe_ifs, into, 6});
                printf("  fstream basic_ios at +%u\n", iosOf(probe_ifs) - probe_ifs);
                printf("  fstream opened late: is_open %u then %u, state %u, read \"%.6s\"\n",
                       before_open, after_open, memory.read<uint32_t>(iosOf(probe_ifs) + 20),
                       (const char*)memory.host(into));
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev", {probe_ifs});
                // The base-object constructor, with a VTT second, which a
                // guest that inlined the complete one calls between building
                // the virtual base and storing its own vptrs -- here a word
                // that is no table at all -- and then open().
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEEC2Ev",
                     {probe_ifs, scratch + 0x1500});
                memory.write<uint32_t>(probe_ifs, scratch + 0x1500);
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode",
                     {probe_ifs, gpath, 0x08});
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEE7is_openEv", {probe_ifs});
                const uint32_t c2_open = probe.cpu().r[0];
                memset(memory.host(into), 0, 16);
                shim("__ZNSi4readEPci", {probe_ifs, into, 6});
                printf("  fstream from its base-object constructor: is_open %u, state %u, "
                       "read \"%.6s\"\n", c2_open, memory.read<uint32_t>(iosOf(probe_ifs) + 20),
                       (const char*)memory.host(into));
                shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev", {probe_ifs});
            }
            // _M_tie and _M_exception, which basic_ios::init zeroes and a file
            // stream made here has to zero too: the object is the guest's own
            // stack, and left alone they are whatever the frame before left
            // there. A getline's sentry flushes the tie, and a word that is not
            // a stream has no buffer, so the flush "failed" and set badbit in
            // it. The decoy is the shape that was hit -- an object whose first
            // word is an empty std::string, so the virtual-base offset in front
            // of that is zero and the state word it is read as is its own
            // fifth -- and every word of the stream's slot points at it before
            // the stream is made. After a getline the decoy's fifth word is
            // what it was, and the stream's tie and exception mask read zero.
            // Then the tie is set to the decoy outright, as a guest may set
            // one, and the next read leaves it alone as well: only a stream
            // this side built or registered is flushed through a tie.
            {
                const uint32_t decoy = scratch + 0x1300, rep = scratch + 0x1400,
                               linestr = scratch + 0x1410;
                const uint32_t kept = 0x515d8900u;
                const char* getline_sym =
                    "__ZSt7getlineIcSt11char_traitsIcESaIcEERSt13basic_istreamIT_T0_ES7_"
                    "RSbIS4_S5_T1_E";
                auto stale_tie = [&](bool fstream) {
                    memset(memory.host(rep), 0, 16);
                    memset(memory.host(decoy), 0, 256);
                    memory.write<uint32_t>(decoy, rep + 12);
                    memory.write<uint32_t>(decoy + 20, kept);
                    for (uint32_t w = 0; w < 664; w += 4)
                        memory.write<uint32_t>(probe_ifs + w, decoy);
                    if (fstream) {
                        shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1Ev", {probe_ifs});
                        shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEE4openEPKcSt13_"
                             "Ios_Openmode", {probe_ifs, gpath, 0x08});
                    } else {
                        shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1EPKcSt13_"
                             "Ios_Openmode", {probe_ifs, gpath, 0x08});
                    }
                    const uint32_t ios = iosOf(probe_ifs);
                    const uint32_t tie = memory.read<uint32_t>(ios + 112);
                    const uint32_t mask = memory.read<uint32_t>(ios + 16);
                    memory.write<uint32_t>(linestr, 0);
                    shim(getline_sym, {probe_ifs, linestr});
                    const uint32_t after = memory.read<uint32_t>(decoy + 20);
                    const std::string line = gstring(linestr);
                    // Good again, so that the next sentry looks at the tie.
                    memory.write<uint32_t>(ios + 112, decoy);
                    memory.write<uint32_t>(ios + 20, 0);
                    shim(getline_sym, {probe_ifs, linestr});
                    const uint32_t after_set = memory.read<uint32_t>(decoy + 20);
                    shim(fstream ? "__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev"
                                 : "__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev",
                         {probe_ifs});
                    printf("  a stale tie under an %s: tie %#x, exception %#x, decoy %#x, "
                           "line \"%s\"; a tie set to it: decoy %#x\n",
                           fstream ? "fstream" : "ifstream", tie, mask, after,
                           line.c_str(), after_set);
                };
                stale_tie(true);
                stale_tie(false);
            }
            // _M_ios_locale, which basic_ios::init sets to the global locale
            // and every constructor here has to set too, for the same reason
            // as the tie: left alone it is a word of the frame before. A
            // locale is copied by counting one more owner in the _Impl its
            // word names, so a stale word had its target incremented -- and a
            // stale stack word is as likely as not a saved frame pointer,
            // which names another saved frame pointer.
            //
            // The canary is that target. Every word of the stream's slot
            // points at it before the stream is made; then the stream's
            // locale is handled the way a text archive handles it -- copied
            // to be kept, replaced by one with a facet of the archive's own,
            // put back at the end, each temporary destroyed where the
            // compiler destroys it. The canary reads what it read, the
            // stream's word is the classic _Impl before and after, the locale
            // that was made is left with its one owner, and a file stream's
            // filebuf has the locale in its own word and nothing in the put
            // pointer in front of it.
            {
                const uint32_t canary = scratch + 0x1300, cells = scratch + 0x1400;
                const uint32_t loose_sb = scratch + 0x1440;
                const uint32_t kept = 0x515d8a00u;
                const char* copy_sym = "__ZNSt6localeC1ERKS_";
                const char* dtor_sym = "__ZNSt6localeD1Ev";
                shim("__ZNSt6locale7classicEv", {});
                const uint32_t classic = memory.read<uint32_t>(probe.cpu().r[0]);
                auto named = [&](uint32_t impl) -> std::string {
                    char text[32];
                    if (impl == classic) return "classic";
                    if (impl == canary) return "the canary";
                    snprintf(text, sizeof text, "%#x", impl);
                    return text;
                };
                // kind: 0 ifstream, 1 ofstream, 2 fstream, 3 basic_ios::init
                // over a streambuf, 4 basic_istream(streambuf*).
                auto stale_locale = [&](int kind) {
                    static const char* const kNames[] = {
                        "an ifstream", "an ofstream", "an fstream", "basic_ios::init",
                        "an istream on a streambuf"};
                    memset(memory.host(canary), 0, 256);
                    memory.write<uint32_t>(canary, kept);
                    memset(memory.host(cells), 0, 64);
                    memset(memory.host(loose_sb), 0, 64);
                    for (uint32_t w = 0; w < 680; w += 4)
                        memory.write<uint32_t>(probe_ifs + w, canary);
                    uint32_t ios = probe_ifs, filebuf = 0;
                    const char* dtor = nullptr;
                    if (kind == 0) {
                        shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1EPKcSt13_"
                             "Ios_Openmode", {probe_ifs, gpath, 0x08});
                        dtor = "__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev";
                    } else if (kind == 1) {
                        shim("__ZNSt14basic_ofstreamIcSt11char_traitsIcEEC1EPKcSt13_"
                             "Ios_Openmode", {probe_ifs, gpath, 0x11});  // out | app
                        dtor = "__ZNSt14basic_ofstreamIcSt11char_traitsIcEED1Ev";
                    } else if (kind == 2) {
                        shim("__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1EPKcSt13_"
                             "Ios_Openmode", {probe_ifs, gpath, 0x0C});
                        dtor = "__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev";
                    } else if (kind == 3) {
                        shim("__ZNSt9basic_iosIcSt11char_traitsIcEE4initEPSt15basic_"
                             "streambufIcS1_E", {probe_ifs, loose_sb});
                    } else {
                        shim("__ZNSiC1EPSt15basic_streambufIcSt11char_traitsIcEE",
                             {probe_ifs, loose_sb});
                    }
                    if (kind != 3) ios = iosOf(probe_ifs);
                    // The virtual base's destructor is all that is left of a
                    // stream made of a basic_ios and somebody else's buffer.
                    if (!dtor) dtor = "__ZNSt9basic_iosIcSt11char_traitsIcEED2Ev";
                    if (kind <= 2) filebuf = memory.read<uint32_t>(ios + 120);
                    const uint32_t made_with = memory.read<uint32_t>(ios + 108);
                    // The archive's locale: an _Impl copied from the classic
                    // one with one owner, in room from operator new, as the
                    // inlined locale(const locale&, Facet*) makes one.
                    const uint32_t saved = cells, mine = cells + 4, old1 = cells + 8,
                                   old2 = cells + 12;
                    shim("__Znwm", {20});
                    const uint32_t impl = probe.cpu().r[0];
                    shim("__ZNSt6locale5_ImplC1ERKS0_m", {impl, classic, 1});
                    memory.write<uint32_t>(mine, impl);
                    shim(copy_sym, {saved, ios + 108});
                    const char* imbue = "__ZNSt9basic_iosIcSt11char_traitsIcEE5imbueERKSt6locale";
                    shim(imbue, {old1, ios, mine});
                    shim(dtor_sym, {old1});
                    const uint32_t imbued = memory.read<uint32_t>(ios + 108);
                    const uint32_t buf_imbued = filebuf ? memory.read<uint32_t>(filebuf + 28) : 0;
                    shim(imbue, {old2, ios, saved});
                    shim(dtor_sym, {old2});
                    shim(dtor_sym, {saved});
                    printf("  a stale locale word under %s: locale %s, canary %#x, imbued %s, "
                           "put back %s, the made locale's owners %u",
                           kNames[kind], named(made_with).c_str(), memory.read<uint32_t>(canary),
                           imbued == impl ? "the made one" : named(imbued).c_str(),
                           named(memory.read<uint32_t>(ios + 108)).c_str(),
                           memory.read<uint32_t>(impl));
                    if (filebuf) {
                        printf("; its filebuf at +%u: imbued %s, put back %s, put pointer %#x",
                               filebuf - probe_ifs,
                               buf_imbued == impl ? "the made one" : named(buf_imbued).c_str(),
                               named(memory.read<uint32_t>(filebuf + 28)).c_str(),
                               memory.read<uint32_t>(filebuf + 20));
                    }
                    printf("\n");
                    shim(dtor_sym, {mine});
                    shim(dtor, {kind >= 3 ? ios : probe_ifs});
                };
                for (int kind = 0; kind < 5; ++kind) stale_locale(kind);
                // And the guard behind it, for a locale word nothing here
                // constructed at all: one that names a word of the guest's
                // stack is copied as it is and destroyed as it is, and the
                // word it names is not counted in. An _Impl made here still
                // is, by the same two calls.
                {
                    const uint32_t frame = ios32::kGuestStackTop - 0x4000;
                    const uint32_t was = memory.read<uint32_t>(frame);
                    const uint32_t from = cells + 16, to = cells + 20;
                    memory.write<uint32_t>(frame, kept);
                    memory.write<uint32_t>(from, frame);
                    shim(copy_sym, {to, from});
                    const uint32_t copied = memory.read<uint32_t>(to);
                    const uint32_t after_copy = memory.read<uint32_t>(frame);
                    shim(dtor_sym, {to});
                    const uint32_t after_dtor = memory.read<uint32_t>(frame);
                    memory.write<uint32_t>(frame, was);
                    shim("__Znwm", {20});
                    const uint32_t impl = probe.cpu().r[0];
                    shim("__ZNSt6locale5_ImplC1ERKS0_m", {impl, classic, 1});
                    memory.write<uint32_t>(from, impl);
                    shim(copy_sym, {to, from});
                    const uint32_t two = memory.read<uint32_t>(impl);
                    shim(dtor_sym, {to});
                    const uint32_t one = memory.read<uint32_t>(impl);
                    shim(dtor_sym, {from});
                    printf("  a locale word naming a stack word: copied %s, the word %#x then %#x; "
                           "one naming an _Impl made here: owners %u then %u\n",
                           copied == frame ? "as it is" : "CHANGED", after_copy, after_dtor,
                           two, one);
                }
                // And where all of that is written. A file stream is a member
                // or a local, and what the compiler put behind it is the
                // guest's next variable -- a file reader keeps the path it is
                // opening, a std::string, in the very next word. Where
                // basic_ios sits in the stream is the session's guess at the
                // compiler, and the guess can be four or eight bytes late:
                // the stream is then that much shorter than it is taken for,
                // and a field written near the end of basic_ios is written
                // into the string.
                //
                // So each kind of stream is made in a box as small as that
                // kind can be -- an ifstream in 660 bytes, an ofstream in
                // 656, an fstream in 664 -- over stale words, with four
                // canary words and a std::string behind it; made with a name
                // and made empty and opened; its locale handled as above;
                // closed and destroyed. The canaries and the string read
                // what they read, the string is still its own text when it
                // is destroyed, and the highest word of the box that changed
                // is said, which is basic_ios's cached ctype where that is
                // inside the box and never a word past it.
                {
                    const uint32_t box = probe_ifs, text_at = scratch + 0x1B00;
                    const uint32_t stale = 0xA5A5A5A4u;
                    static const uint32_t kCanaries[4] = {0x515d8b01u, 0x515d8b02u, 0x515d8b03u,
                                                          0x515d8b04u};
                    static const char* const kText = "Content/Script/a path kept behind";
                    static const char* const kBoxed[] = {"ifstream", "ofstream", "fstream"};
                    static const uint32_t kLeast[] = {660, 656, 664};
                    static const char* const kCtorNamed[] = {
                        "__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode",
                        "__ZNSt14basic_ofstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode",
                        "__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode"};
                    static const char* const kCtorEmpty[] = {
                        "__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1Ev",
                        "__ZNSt14basic_ofstreamIcSt11char_traitsIcEEC1Ev",
                        "__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1Ev"};
                    static const char* const kOpen[] = {
                        "__ZNSt14basic_ifstreamIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode",
                        "__ZNSt14basic_ofstreamIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode",
                        "__ZNSt13basic_fstreamIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode"};
                    static const char* const kClose[] = {
                        "__ZNSt14basic_ifstreamIcSt11char_traitsIcEE5closeEv",
                        "__ZNSt14basic_ofstreamIcSt11char_traitsIcEE5closeEv",
                        "__ZNSt13basic_fstreamIcSt11char_traitsIcEE5closeEv"};
                    static const char* const kDtor[] = {
                        "__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev",
                        "__ZNSt14basic_ofstreamIcSt11char_traitsIcEED1Ev",
                        "__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev"};
                    // in, out | app, in | binary: none of them truncates the
                    // file the reads above and below are of.
                    static const uint32_t kMode[] = {0x08, 0x11, 0x0C};
                    memcpy(memory.host(text_at), kText, strlen(kText) + 1);
                    auto boxed = [&](int kind, bool with_name) {
                        const uint32_t least = kLeast[kind];
                        const uint32_t behind = box + least, str = behind + 16;
                        for (uint32_t w = 0; w < least; w += 4)
                            memory.write<uint32_t>(box + w, stale);
                        for (uint32_t i = 0; i < 4; ++i)
                            memory.write<uint32_t>(behind + 4 * i, kCanaries[i]);
                        shim("__ZNSsC1EPKcRKSaIcE", {str, text_at, 0});
                        const uint32_t chars = memory.read<uint32_t>(str);
                        if (with_name) {
                            shim(kCtorNamed[kind], {box, gpath, kMode[kind]});
                        } else {
                            shim(kCtorEmpty[kind], {box});
                            shim(kOpen[kind], {box, gpath, kMode[kind]});
                        }
                        const uint32_t ios = iosOf(box);
                        const uint32_t made_with = memory.read<uint32_t>(ios + 108);
                        // The archive's handling of the locale, as above.
                        const uint32_t saved = cells, mine = cells + 4, old1 = cells + 8,
                                       old2 = cells + 12;
                        shim("__Znwm", {20});
                        const uint32_t impl = probe.cpu().r[0];
                        shim("__ZNSt6locale5_ImplC1ERKS0_m", {impl, classic, 1});
                        memory.write<uint32_t>(mine, impl);
                        shim(copy_sym, {saved, ios + 108});
                        const char* imbue =
                            "__ZNSt9basic_iosIcSt11char_traitsIcEE5imbueERKSt6locale";
                        shim(imbue, {old1, ios, mine});
                        shim(dtor_sym, {old1});
                        shim(imbue, {old2, ios, saved});
                        shim(dtor_sym, {old2});
                        shim(dtor_sym, {saved});
                        shim(dtor_sym, {mine});
                        shim(kClose[kind], {box});
                        // The highest word that is not what the box was
                        // filled with, before the destructor has its turn.
                        uint32_t top = 0;
                        for (uint32_t w = 0; w < least; w += 4)
                            if (memory.read<uint32_t>(box + w) != stale) top = w;
                        shim(kDtor[kind], {box});
                        bool kept_all = true;
                        for (uint32_t i = 0; i < 4; ++i)
                            kept_all = kept_all && memory.read<uint32_t>(behind + 4 * i) == kCanaries[i];
                        const bool same_chars = memory.read<uint32_t>(str) == chars;
                        const std::string now = same_chars ? gstring(str) : "<moved>";
                        printf("  an %s %s in a box of %u: locale %s, basic_ios at +%u, last word "
                               "written +%u, canaries %s, the string behind %s\n",
                               kBoxed[kind], with_name ? "made with a name" : "made empty and opened",
                               least, named(made_with).c_str(), ios - box, top,
                               kept_all ? "kept" : "CHANGED",
                               now == kText ? "kept" : now.c_str());
                        // Destroyed only as itself: a string whose pointer
                        // was written over is disposed at whatever that says.
                        if (same_chars) shim("__ZNSsD1Ev", {str});
                    };
                    for (int kind = 0; kind < 3; ++kind) {
                        boxed(kind, true);
                        boxed(kind, false);
                    }
                }
            }
            ::remove(path.c_str());

            // std::wstringstream, driven the way an SDK can drive it:
            // construct, insert the characters of a configuration value, and
            // extract a number. The SDK's own converters to int and to float are
            // the only users there are, and between them they convert every
            // numeric setting its engine reads.
            const uint32_t wss = scratch + 0x1200;
            const uint32_t wlit = scratch + 0x1400, wout = scratch + 0x1500;
            auto convert = [&](const char* text, bool real) {
                uint32_t n = 0;
                for (const char* p = text; *p; ++p, ++n)
                    memory.write<uint32_t>(wlit + n * 4, (uint32_t)(unsigned char)*p);
                memory.write<uint32_t>(wout, 0);
                shim("__ZNSt18basic_stringstreamIwSt11char_traitsIwESaIwEEC1E"
                     "St13_Ios_Openmode", {wss, 0x18});
                shim("__ZSt16__ostream_insertIwSt11char_traitsIwEERSt13basic_"
                     "ostreamIT_T0_ES6_PKS3_i", {wss + 8, wlit, n});
                shim(real ? "__ZNSt13basic_istreamIwSt11char_traitsIwEE10_M_"
                            "extractIfEERS2_RT_"
                          : "__ZNSt13basic_istreamIwSt11char_traitsIwEErsERi",
                     {wss, wout});
                const uint32_t bits = memory.read<uint32_t>(wout);
                const uint32_t st = memory.read<uint32_t>(wss + 52 + 20);
                shim("__ZNSt18basic_stringstreamIwSt11char_traitsIwESaIwEED1Ev",
                     {wss});
                if (!real) return std::to_string((int32_t)bits) + "/" +
                                  std::to_string(st);
                float f;
                memcpy(&f, &bits, 4);
                char b[32];
                snprintf(b, sizeof b, "%g/%u", f, st);
                return std::string(b);
            };
            // Value and state together: a conversion that answered the right
            // number with failbit set is one the guest throws away.
            printf("  wstringstream: \"30\" -> %s, \"0.6\" -> %s, \"x\" -> %s\n",
                   convert("30", false).c_str(), convert("0.6", true).c_str(),
                   convert("x", false).c_str());

            // The rest of the wide family, which lives in guest memory as
            // libstdc++'s does. A wide string as the guest holds one: a
            // pointer to its characters with length, capacity and count in
            // front of them.
            auto wput = [&](uint32_t obj, uint32_t rep, const char32_t* text) {
                uint32_t n = 0;
                while (text[n]) ++n;
                memory.write<uint32_t>(rep, n);
                memory.write<uint32_t>(rep + 4, n);
                memory.write<uint32_t>(rep + 8, 0);
                for (uint32_t i = 0; i <= n; ++i) memory.write<uint32_t>(rep + 12 + 4 * i, text[i]);
                memory.write<uint32_t>(obj, rep + 12);
            };
            auto wget = [&](uint32_t obj) {
                const uint32_t data = memory.read<uint32_t>(obj);
                std::string out;
                const uint32_t n = data >= 12 ? memory.read<uint32_t>(data - 12) : 0;
                for (uint32_t i = 0; i < n && i < 2048; ++i) {
                    const uint32_t c = memory.read<uint32_t>(data + 4 * i);
                    if (c < 0x80) out.push_back(static_cast<char>(c));
                    else {
                        char hex[12];
                        snprintf(hex, sizeof hex, "<%x>", c);
                        out += hex;
                    }
                }
                return out;
            };
            const char* kWide = "IwSt11char_traitsIwE";
            (void)kWide;
            {
                // A wostringstream's insertions: a wide C string, a long, a
                // width and fill, a double and a bool.
                const uint32_t os = scratch + 0x1200, text = scratch + 0x1500, out = scratch + 0x1580;
                const char32_t ab[] = U"ab";
                memcpy(memory.host(text), ab, sizeof ab);
                shim("__ZNSt19basic_ostringstreamIwSt11char_traitsIwESaIwEEC1ESt13_Ios_Openmode", {os, 0x10});
                shim("__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_PKS3_", {os, text});
                shim("__ZNSt13basic_ostreamIwSt11char_traitsIwEE9_M_insertIlEERS2_T_", {os, (uint32_t)-42});
                const uint32_t ios = os + 44;
                memory.write<uint32_t>(ios + 8, 6);       // width
                memory.write<uint32_t>(ios + 116, '*');   // fill
                memory.write<uint8_t>(ios + 120, 1);
                shim("__ZNSt13basic_ostreamIwSt11char_traitsIwEElsEi", {os, 7});
                double d = 3.5;
                uint64_t db;
                memcpy(&db, &d, 8);
                shim("__ZNSt13basic_ostreamIwSt11char_traitsIwEE9_M_insertIdEERS2_T_",
                     {os, (uint32_t)db, (uint32_t)(db >> 32)});
                shim("__ZNSt13basic_ostreamIwSt11char_traitsIwEE9_M_insertIbEERS2_T_", {os, 1});
                shim("__ZNKSt19basic_ostringstreamIwSt11char_traitsIwESaIwEE3strEv", {out, os});
                printf("  wostringstream str = \"%s\"\n", wget(out).c_str());
                // Past the first 512 characters, which is where overflow grows
                // the string under the put area.
                const uint32_t run = scratch + 0x1600;
                for (uint32_t i = 0; i < 64; ++i) memory.write<uint32_t>(run + 4 * i, 'a' + (i % 26));
                for (int k = 0; k < 10; ++k)
                    shim("__ZSt16__ostream_insertIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_PKS3_i",
                         {os, run, 64});
                shim("__ZNKSt19basic_ostringstreamIwSt11char_traitsIwESaIwEE3strEv", {out, os});
                const uint32_t data = memory.read<uint32_t>(out);
                printf("  wostringstream after 640 more: %u characters\n", memory.read<uint32_t>(data - 12));
                shim("__ZNSt19basic_ostringstreamIwSt11char_traitsIwESaIwEED1Ev", {os});
            }
            {
                // A wistringstream over a wide string: a decimal, a hex, a
                // negative, and what is left failing.
                const uint32_t is = scratch + 0x1200, ws = scratch + 0x1500, v = scratch + 0x1580;
                wput(ws, scratch + 0x1700, U"12 1f -7 x");
                shim("__ZNSt19basic_istringstreamIwSt11char_traitsIwESaIwEEC1ERKSbIwS1_S2_ESt13_Ios_Openmode",
                     {is, ws, 8});
                const uint32_t ios = is + 48;
                std::string got;
                auto take = [&] {
                    memory.write<uint32_t>(v, 0xDEAD);
                    shim("__ZNSt13basic_istreamIwSt11char_traitsIwEE10_M_extractIlEERS2_RT_", {is, v});
                    got += std::to_string((int32_t)memory.read<uint32_t>(v)) + "/" +
                           std::to_string(memory.read<uint32_t>(ios + 20)) + " ";
                };
                take();
                // The base by the manipulator, as a guest can set it.
                shim("__ZStrsIwSt11char_traitsIwEERSt13basic_istreamIT_T0_ES6_St8_Setbase", {is, 16});
                take();
                shim("__ZStrsIwSt11char_traitsIwEERSt13basic_istreamIT_T0_ES6_St8_Setbase", {is, 10});
                take();
                take();
                printf("  wistringstream: %s\n", got.c_str());
                shim("__ZNSt19basic_istringstreamIwSt11char_traitsIwESaIwEED1Ev", {is});
            }
            {
                // A wide streambuf of the guest's own, its get area three
                // characters: sungetc from the third, sputbackc of the first,
                // and at the start the base's pbackfail, which answers WEOF.
                const uint32_t wsb = scratch + 0x1200, area = scratch + 0x1500;
                const char* B = "__ZNSt15basic_streambufIwSt11char_traitsIwEE";
                auto wshim = [&](const char* rest, std::initializer_list<uint32_t> args) {
                    probe.cpu().r[0] = 0xDEADBEEF;
                    shim((std::string(B) + rest).c_str(), args);
                    return probe.cpu().r[0];
                };
                for (uint32_t i = 0; i < 3; ++i) memory.write<uint32_t>(area + i * 4, U"abc"[i]);
                wshim("C1Ev", {wsb});
                wshim("4setgEPwS3_S3_", {wsb, area, area + 8, area + 12});
                const uint32_t back = wshim("7sungetcEv", {wsb});
                const uint32_t named = wshim("9sputbackcEw", {wsb, 'a'});
                const uint32_t at = (memory.read<uint32_t>(wsb + 8) - area) / 4;
                const int32_t start = (int32_t)wshim("7sungetcEv", {wsb});
                printf("  a wide streambuf: sungetc '%c', sputbackc '%c' (gptr +%u), at the start %d\n",
                       (char)back, (char)named, at, start);
            }
            {
                // A wstringstream built the way a guest can build one inline:
                // ios_base's constructor, the vptrs out of the VTT, the base
                // streambuf, the stringbuf's own fields, _M_stringbuf_init and
                // basic_ios::init -- and then used through the shims.
                const uint32_t ss = scratch + 0x1200, v = scratch + 0x1580, out = scratch + 0x1590;
                std::string serr;
                const uint32_t vtt = bridge.libc().iostreamTable(
                    "__ZTTSt18basic_stringstreamIwSt11char_traitsIwESaIwEE", loader, bridge);
                const uint32_t sbvt = bridge.libc().iostreamTable(
                    "__ZTVSt15basic_stringbufIwSt11char_traitsIwESaIwEE", loader, bridge);
                memset(memory.host(ss), 0, 192);
                shim("__ZNSt8ios_baseC2Ev", {ss + 52});
                memory.write<uint32_t>(ss, memory.read<uint32_t>(vtt));
                memory.write<uint32_t>(ss + 52, memory.read<uint32_t>(vtt + 32));
                memory.write<uint32_t>(ss + 8, memory.read<uint32_t>(vtt + 36));
                shim("__ZNSt15basic_streambufIwSt11char_traitsIwEEC2Ev", {ss + 12});
                memory.write<uint32_t>(ss + 12, sbvt + 8);
                const uint32_t empty = scratch + 0x1700;
                memory.write<uint32_t>(empty, 0);
                memory.write<uint32_t>(empty + 4, 0);
                memory.write<uint32_t>(empty + 8, 0);
                memory.write<uint32_t>(empty + 12, 0);
                memory.write<uint32_t>(ss + 12 + 36, empty + 12);
                shim("__ZNSt15basic_stringbufIwSt11char_traitsIwESaIwEE17_M_stringbuf_initESt13_Ios_Openmode",
                     {ss + 12, 0x18});
                shim("__ZNSt9basic_iosIwSt11char_traitsIwEE4initEPSt15basic_streambufIwS1_E",
                     {ss + 52, ss + 12});
                const int32_t vb_os = (int32_t)memory.read<uint32_t>(memory.read<uint32_t>(ss + 8) - 12);
                shim("__ZNSt13basic_ostreamIwSt11char_traitsIwEE9_M_insertImEERS2_T_", {ss + 8, 1234});
                memory.write<uint32_t>(v, 0);
                shim("__ZNSt13basic_istreamIwSt11char_traitsIwEE10_M_extractImEERS2_RT_", {ss, v});
                shim("__ZNKSt15basic_stringbufIwSt11char_traitsIwESaIwEE3strEv", {out, ss + 12});
                printf("  inline-built wstringstream: ostream vbase %d, read back %u, state %u, str \"%s\"\n",
                       vb_os, memory.read<uint32_t>(v), memory.read<uint32_t>(ss + 52 + 20), wget(out).c_str());
                shim("__ZNSt18basic_stringstreamIwSt11char_traitsIwESaIwEED1Ev", {ss});
            }
            {
                // A wide file stream: written through a wofstream, read back
                // through a wifstream, a byte a character each way.
                const uint32_t fs = scratch + 0x1800, gp = scratch + 0x600;
                const char* tmpdir = getenv("TMPDIR");
                const std::string wpath = std::string(tmpdir && *tmpdir ? tmpdir : "/tmp") +
                                          "/ios32-wide-probe.txt";
                memcpy(memory.host(gp), wpath.c_str(), wpath.size() + 1);
                const uint32_t text = scratch + 0x1500;
                const char32_t body[] = U"h\u00e9llo ";
                memcpy(memory.host(text), body, sizeof body);
                shim("__ZNSt14basic_ofstreamIwSt11char_traitsIwEEC1EPKcSt13_Ios_Openmode", {fs, gp, 0x10});
                // is_open() as gcc inlines it for a wide file stream: the
                // narrow __basic_file's, asked of the filebuf's _M_file, 76
                // bytes into the filebuf and so 0x54 into the stream.
                auto file_open = [&](uint32_t stream) -> int {
                    probe.cpu().r[0] = 0xBAD;
                    if (!shim("__ZNKSt12__basic_fileIcE7is_openEv", {stream + 0x54})) return -1;
                    return static_cast<int>(probe.cpu().r[0]);
                };
                const int open_written = file_open(fs);
                shim("__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_PKS3_", {fs, text});
                shim("__ZNSt13basic_ostreamIwSt11char_traitsIwEElsEi", {fs, 42});
                shim("__ZSt4endlIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_", {fs});
                shim("__ZNSt14basic_ofstreamIwSt11char_traitsIwEE5closeEv", {fs});
                const int open_closed = file_open(fs);
                shim("__ZNSt14basic_ofstreamIwSt11char_traitsIwEED1Ev", {fs});
                std::string bytes;
                if (FILE* f = fopen(wpath.c_str(), "rb")) {
                    int ch;
                    while ((ch = fgetc(f)) != EOF) {
                        char b[8];
                        snprintf(b, sizeof b, ch < 0x20 || ch > 0x7E ? "<%02x>" : "%c", ch);
                        bytes += b;
                    }
                    fclose(f);
                }
                const uint32_t word = scratch + 0x1580, v = scratch + 0x1590;
                wput(word, scratch + 0x1700, U"");
                shim("__ZNSt14basic_ifstreamIwSt11char_traitsIwEEC1EPKcSt13_Ios_Openmode", {fs, gp, 0x8});
                const int open_read = file_open(fs);
                shim("__ZStrsIwSt11char_traitsIwESaIwEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_E",
                     {fs, word});
                memory.write<uint32_t>(v, 0);
                shim("__ZNSt13basic_istreamIwSt11char_traitsIwEErsERi", {fs, v});
                printf("  wofstream wrote \"%s\", wifstream read \"%s\" and %u\n", bytes.c_str(),
                       wget(word).c_str(), memory.read<uint32_t>(v));
                // ~__basic_file closes the file it holds, and the stream's
                // own destructor after it finds nothing left to close.
                shim("__ZNSt12__basic_fileIcED1Ev", {fs + 0x54});
                const int open_destroyed = file_open(fs);
                shim("__ZNSt14basic_ifstreamIwSt11char_traitsIwEED1Ev", {fs});
                // And a file that is not there.
                const uint32_t np = scratch + 0x700;
                const std::string none = wpath + ".not-there";
                memcpy(memory.host(np), none.c_str(), none.size() + 1);
                shim("__ZNSt14basic_ifstreamIwSt11char_traitsIwEEC1EPKcSt13_Ios_Openmode", {fs, np, 0x8});
                const int open_missing = file_open(fs);
                shim("__ZNSt14basic_ifstreamIwSt11char_traitsIwEED1Ev", {fs});
                printf("  a wide stream's __basic_file is open: written %d, closed %d, read %d, "
                       "destroyed %d, not there %d\n",
                       open_written, open_closed, open_read, open_destroyed, open_missing);
                // An fstream over the same file, in, out and truncated:
                // written, sought back to the start, and read.
                shim("__ZNSt13basic_fstreamIwSt11char_traitsIwEEC1EPKcSt13_Ios_Openmode",
                     {fs, gp, 0x8 | 0x10 | 0x20});
                const char32_t xyz[] = U"xyz";
                memcpy(memory.host(text), xyz, sizeof xyz);
                shim("__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_PKS3_", {fs + 8, text});
                shim("__ZNSt13basic_istreamIwSt11char_traitsIwEE5seekgExSt12_Ios_Seekdir", {fs, 0, 0, 0});
                wput(word, scratch + 0x1700, U"");
                shim("__ZStrsIwSt11char_traitsIwESaIwEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_E",
                     {fs, word});
                printf("  wfstream read back \"%s\"\n", wget(word).c_str());
                shim("__ZNSt13basic_fstreamIwSt11char_traitsIwEED1Ev", {fs});
                ::remove(wpath.c_str());
            }
            {
                // numpunct<wchar_t> out of the classic locale.
                const uint32_t loc = scratch + 0x1580;
                memory.write<uint32_t>(loc, 0);
                shim("__ZSt9use_facetISt8numpunctIwEERKT_RKSt6locale", {loc});
                const uint32_t np = probe.cpu().r[0];
                shim("__ZNKSt8numpunctIwE16do_decimal_pointEv", {np});
                printf("  numpunct<wchar_t>: facet %s, decimal point '%c'\n", np ? "found" : "MISSING",
                       (char)probe.cpu().r[0]);
                // The __numpunct_cache each of the two carries, which an inlined
                // num_put or num_get reads its characters out of: the last of
                // _M_atoms_in, and whether the block has the class's size, the
                // _M_allocated after them included. A block shorter than that
                // has its last characters in whatever lies behind it.
                {
                    const uint32_t wide = np ? memory.read<uint32_t>(np + 8) : 0;
                    shim("__ZSt9use_facetISt8numpunctIcEERKT_RKSt6locale", {loc});
                    const uint32_t nnp = probe.cpu().r[0];
                    const uint32_t narrow = nnp ? memory.read<uint32_t>(nnp + 8) : 0;
                    auto& heap = bridge.libc().heap();
                    printf("  numpunct's cache: char ends in '%c', %s; wchar_t ends in '%c', %s\n",
                           narrow ? (char)memory.read<uint8_t>(narrow + 99) : '?',
                           heap.blockSize(narrow) >= 104 ? "whole" : "SHORT",
                           wide ? (char)memory.read<uint32_t>(wide + 288) : '?',
                           heap.blockSize(wide) >= 296 ? "whole" : "SHORT");
                }
                // collate<char> out of the same locale: byte order and the hash.
                shim("__ZSt9use_facetISt7collateIcEERKT_RKSt6locale", {loc});
                const uint32_t co = probe.cpu().r[0];
                const uint32_t ab = scratch + 0x1590;
                memcpy(memory.host(ab), "abcabd", 6);
                // The fifth argument is on the stack, which shim does not put there.
                memory.write<uint32_t>(probe.cpu().sp(), ab + 6);
                shim("__ZNKSt7collateIcE10do_compareEPKcS2_S2_S2_", {co, ab, ab + 3, ab + 3});
                const int32_t order = (int32_t)probe.cpu().r[0];
                shim("__ZNKSt7collateIcE7do_hashEPKcS2_", {co, ab, ab + 3});
                printf("  collate<char>: facet %s, abc vs abd %d, hash of abc %u\n", co ? "found" : "MISSING",
                       order, probe.cpu().r[0]);
                // hash(), the public half, which goes through the facet's
                // do_hash: the same number, and a char past 0x7f added as the
                // signed char it is. (A facet with a do_hash of the guest's
                // own is in --survey, where a guest function can be called.)
                {
                    const char* hash = "__ZNKSt7collateIcE4hashEPKcS2_";
                    shim(hash, {co, ab, ab + 3});
                    const uint32_t plain = probe.cpu().r[0];
                    memory.write<uint8_t>(ab + 8, 0xE3);
                    memory.write<uint8_t>(ab + 9, 0x81);
                    shim(hash, {co, ab + 8, ab + 10});
                    printf("  collate<char>::hash: abc %u, past 0x7f %u\n", plain, probe.cpu().r[0]);
                }
                // transform() and compare(), the other two public halves:
                // the bytes as they are into a string at the room given
                // first, and byte order with the last end on the stack.
                {
                    const uint32_t room = scratch + 0x15c0;
                    shim("__ZNKSt7collateIcE9transformEPKcS2_", {room, co, ab, ab + 3});
                    const bool same_room = probe.cpu().r[0] == room;
                    memory.write<uint32_t>(probe.cpu().sp(), ab + 6);
                    shim("__ZNKSt7collateIcE7compareEPKcS2_S2_S2_", {co, ab, ab + 3, ab + 3});
                    printf("  collate<char>::transform: \"%s\"%s, compare %d\n",
                           gstring(room).c_str(), same_room ? "" : " (not the room)",
                           (int32_t)probe.cpu().r[0]);
                }
                // messages<char>, which Boost.Regex takes out of the same
                // locale with no has_facet first and reads the way its inlined
                // use_facet does: the classic _Impl's slot for the id.
                shim("__ZSt9use_facetISt8messagesIcEERKT_RKSt6locale", {loc});
                const uint32_t ms = probe.cpu().r[0];
                // A zero word is the classic locale; its _Impl is what
                // locale::classic() hands out.
                uint32_t impl = memory.read<uint32_t>(loc);
                if (!impl) {
                    shim("__ZNSt6locale7classicEv", {});
                    impl = memory.read<uint32_t>(probe.cpu().r[0]);
                }
                shim("__ZNKSt6locale2id5_M_idEv",
                     {bridge.libc().iostreamTable("__ZNSt8messagesIcE2idE", loader, bridge)});
                const uint32_t slot = probe.cpu().r[0];
                const bool inline_found = impl && slot < memory.read<uint32_t>(impl + 8) &&
                                          memory.read<uint32_t>(memory.read<uint32_t>(impl + 4) + 4 * slot) == ms;
                shim("__ZNKSt8messagesIcE7do_openERKSsRKSt6locale", {ms, 0, loc});
                const int32_t cat = (int32_t)probe.cpu().r[0];
                const uint32_t dflt = scratch + 0x15a0, got = scratch + 0x15a4;
                memcpy(memory.host(scratch + 0x15b0), "dflt", 5);
                shim("__ZNSsC1EPKcRKSaIcE", {dflt, scratch + 0x15b0, 0});
                // The message and the default are on the stack.
                memory.write<uint32_t>(probe.cpu().sp(), 7);
                memory.write<uint32_t>(probe.cpu().sp() + 4, dflt);
                shim("__ZNKSt8messagesIcE6do_getEiiiRKSs", {got, ms, (uint32_t)cat, 1});
                printf("  messages<char>: facet %s, %s inline, open %d, get \"%s\"\n",
                       ms ? "found" : "MISSING", inline_found ? "found" : "not found", cat,
                       gstring(got).c_str());
            }

            // A streambuf the guest owns: no record on this side, real buffer
            // pointers it set with setg and setp, and the base class's own
            // xsputn and xsgetn walking them. This is the path three
            // apps take -- each carries its own basic_stringbuf over
            // its own allocator -- and it is the half that cannot be reached
            // through the string streams above, because those keep their
            // characters here and leave all six pointers zero.
            const uint32_t sb = scratch + 0xD00;
            const uint32_t put = scratch + 0xD40, get = scratch + 0xD80;
            memset(memory.host(put), '_', 16);
            memcpy(memory.host(get), "abcde", 5);
            shim("__ZNSt15basic_streambufIcSt11char_traitsIcEEC1Ev", {sb});
            shim("__ZNSt15basic_streambufIcSt11char_traitsIcEE4setpEPcS3_",
                 {sb, put, put + 4});
            shim("__ZNSt15basic_streambufIcSt11char_traitsIcEE4setgEPcS3_S3_",
                 {sb, get, get, get + 5});
            // Six characters into a four-character put area. The first four go
            // in; the rest fall to overflow(), which for a streambuf with no
            // derived class of its own is the base's -- and the base's is
            // "nothing doing", so the count comes back short.
            shim("__ZNSt15basic_streambufIcSt11char_traitsIcEE6xsputnEPKci",
                 {sb, text, 6});
            const uint32_t wrote = probe.cpu().r[0];
            shim("__ZNKSt15basic_streambufIcSt11char_traitsIcEE4pptrEv", {sb});
            const uint32_t pptr = probe.cpu().r[0];
            const uint32_t into2 = scratch + 0xDC0;
            memset(memory.host(into2), 0, 16);
            shim("__ZNSt15basic_streambufIcSt11char_traitsIcEE6xsgetnEPci",
                 {sb, into2, 3});
            const uint32_t got = probe.cpu().r[0];
            shim("__ZNKSt15basic_streambufIcSt11char_traitsIcEE4gptrEv", {sb});
            printf("  a guest's own streambuf: put %u of 6 into \"%.4s\" "
                   "(pptr +%u), got %u \"%s\" (gptr +%u)\n",
                   wrote, (const char*)memory.host(put), pptr - put, got,
                   (const char*)memory.host(into2), probe.cpu().r[0] - get);
            // sgetc on the same buffer: the character at gptr, twice, because
            // looking does not move it; and at the end of the get area the
            // base's underflow, which has nothing.
            {
                const char* sgetc = "__ZNSt15basic_streambufIcSt11char_traitsIcEE5sgetcEv";
                shim(sgetc, {sb});
                const char first = (char)probe.cpu().r[0];
                shim(sgetc, {sb});
                const char again = (char)probe.cpu().r[0];
                shim("__ZNKSt15basic_streambufIcSt11char_traitsIcEE4gptrEv", {sb});
                const uint32_t stayed = probe.cpu().r[0] - get;
                shim("__ZNSt15basic_streambufIcSt11char_traitsIcEE5gbumpEi", {sb, 2});
                shim(sgetc, {sb});
                printf("  sgetc: '%c' then '%c' (gptr +%u), at the end %d\n", first, again, stayed,
                       (int32_t)probe.cpu().r[0]);
            }
            // sungetc and sputbackc on it, from the end of the get area: the
            // character behind the head whichever it is, then the one named,
            // then one that is not there -- the base's pbackfail, which has
            // nowhere to put it -- and the same at the start of the area.
            {
                const char* sungetc = "__ZNSt15basic_streambufIcSt11char_traitsIcEE7sungetcEv";
                const char* sputbackc = "__ZNSt15basic_streambufIcSt11char_traitsIcEE9sputbackcEc";
                const char* gptr = "__ZNKSt15basic_streambufIcSt11char_traitsIcEE4gptrEv";
                shim(sungetc, {sb});
                const char back = (char)probe.cpu().r[0];
                shim(sputbackc, {sb, 'd'});
                const char named = (char)probe.cpu().r[0];
                shim(gptr, {sb});
                const uint32_t at = probe.cpu().r[0] - get;
                shim(sputbackc, {sb, 'x'});
                const int32_t stranger = (int32_t)probe.cpu().r[0];
                shim(gptr, {sb});
                const uint32_t stayed = probe.cpu().r[0] - get;
                shim("__ZNSt15basic_streambufIcSt11char_traitsIcEE5gbumpEi", {sb, (uint32_t)-3});
                shim(sungetc, {sb});
                printf("  sungetc: '%c', sputbackc '%c' (gptr +%u), a stranger %d (gptr +%u), "
                       "at the start %d\n", back, named, at, stranger, stayed,
                       (int32_t)probe.cpu().r[0]);
            }

            // A stream the guest never constructed. The whole family used to
            // be refused with the name of the entry point that was wanted, and
            // that is still what an unregistered stream gets rather than a
            // guess at where its characters might be.
            {
                std::string serr;
                probe.cpu().r[0] = slot;
                probe.cpu().r[1] = scratch + 0xC00;
                bridge.libc().call(
                    "__ZNKSt15basic_stringbufIcSt11char_traitsIcESaIcEE3strEv",
                    probe, bridge, &serr);
                printf("  a stream nobody built: %s\n",
                       serr.empty() ? "ANSWERED ANYWAY" : serr.c_str());
            }

            // ---- and libc++'s, which is a different library with the same
            //      names one namespace along
            //
            // The block above drives libstdc++, where this side owns the
            // stringbuf and builds the object. libc++ is the other shape: the
            // app derives its own streambuf and what is answered here is the
            // *base* class -- the constructor, the fourteen virtuals'
            // defaults, ios_base's state, the sentry, and the insertions. So
            // there is no constructor here that produces a usable stream, and
            // the probe has to stand where the app's own inlined code stands:
            // it lays an object out and then asks the shims to work over it.
            //
            // Which makes the division of labour worth saying plainly. The
            // *offsets* below are not tested here -- they are checked in
            // run_tests against a staged app's own armv7 slice, out of
            // its inlined __put_character_sequence and basic_stringbuf::
            // underflow. What is tested here is that the shims *do the thing*
            // given that layout: that write moves bytes into the put area,
            // that an insertion pads to width() with fill() and then clears
            // the width, that the get side takes them back, and that a stream
            // whose badbit is set stops writing. Static agreement about a
            // layout and a run that produces the right characters are two
            // different claims and neither implies the other.
            hdr("libc++ iostreams");
            {
                // Read from the shim's own body rather than spelled again, so
                // that the two cannot drift apart silently: run_tests reads
                // the same constants out of the same function.
                constexpr uint32_t kSbPptr = 24, kSbEpptr = 28;
                constexpr uint32_t kSbEback = 8, kSbGptr = 12, kSbEgptr = 16;
                constexpr uint32_t kIosFlags = 4, kIosWidth = 12;
                constexpr uint32_t kIosState = 16, kIosFill = 76;
                constexpr uint32_t kFmtLeft = 0x20;

                const uint32_t base = scratch + 0x1000;
                memset(memory.host(base), 0, 0x800);
                // The vtable an app's own stream carries. Only the word in
                // front of the address point is read here -- the virtual-base
                // offset -- and it is what iosOf follows to get from an
                // ostream to its basic_ios. Laid out the way the compiler
                // lays it out so that the shim's own arithmetic is exercised
                // rather than bypassed.
                const uint32_t vt = base;            // vtable storage
                const uint32_t os = base + 0x100;    // the ostream
                const uint32_t ios = os + 8;         // its basic_ios
                const uint32_t sb = base + 0x300;    // its streambuf
                const uint32_t put = base + 0x400;   // the put area
                const uint32_t get = base + 0x500;   // the get area
                memory.write<uint32_t>(vt + 0, 8);      // vbase offset, at vptr-12
                memory.write<uint32_t>(vt + 4, 0);      // the type_info slot
                memory.write<uint32_t>(os, vt + 12);    // the address point

                lshim("__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEEC1Ev",
                      {sb});
                // setp/setg are inlined in every app that has them, so the
                // areas are laid out here exactly as that inlined code would.
                memory.write<uint32_t>(sb + kSbPptr, put);
                memory.write<uint32_t>(sb + kSbEpptr, put + 32);
                lshim("__ZNSt3__18ios_base4initEPv", {ios, sb});
                printf("  after init: state %u, rdbuf %s\n",
                       memory.read<uint32_t>(ios + kIosState),
                       memory.read<uint32_t>(ios + 24) == sb ? "the streambuf"
                                                          : "NOT the streambuf");

                lshim("__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE5writeEPKci",
                      {os, text, 8});
                printf("  write(8): \"%.8s\", pptr +%u\n",
                       (const char*)memory.host(put),
                       memory.read<uint32_t>(sb + kSbPptr) - put);

                // A formatted insertion, which owes the padding write() does
                // not: pad to width() with fill(), then put width back to
                // zero. An insertion that ignored them would answer "-42".
                memory.write<uint32_t>(ios + kIosWidth, 6);
                memory.write<uint8_t>(ios + kIosFill, '.');
                lshim("__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEi",
                      {os, (uint32_t)-42});
                const uint32_t after_right = memory.read<uint32_t>(sb + kSbPptr);
                printf("  << -42 with width(6) fill('.'): \"%.6s\", width now %u\n",
                       (const char*)memory.host(after_right - 6),
                       memory.read<uint32_t>(ios + kIosWidth));
                // And the same number left-adjusted, which is the one bit of
                // fmtflags an insertion here honours.
                memory.write<uint32_t>(ios + kIosWidth, 6);
                memory.write<uint32_t>(ios + kIosFlags,
                                    memory.read<uint32_t>(ios + kIosFlags) | kFmtLeft);
                lshim("__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEi",
                      {os, (uint32_t)-42});
                printf("  ...and with left: \"%.6s\"\n",
                       (const char*)memory.host(memory.read<uint32_t>(sb + kSbPptr) - 6));

                // The get side, over the characters just written.
                memory.write<uint32_t>(sb + kSbEback, put);
                memory.write<uint32_t>(sb + kSbGptr, put);
                memory.write<uint32_t>(sb + kSbEgptr, put + 8);
                const uint32_t into3 = base + 0x600;
                memset(memory.host(into3), 0, 16);
                lshim("__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE6xsgetnEPci",
                      {sb, into3, 5});
                printf("  xsgetn(5) = %u \"%s\", gptr +%u\n", probe.cpu().r[0],
                       (const char*)memory.host(into3),
                       memory.read<uint32_t>(sb + kSbGptr) - put);

                // A stream that is not good stops writing, which is what the
                // sentry is for. badbit is 1.
                const uint32_t before = memory.read<uint32_t>(sb + kSbPptr);
                lshim("__ZNSt3__18ios_base5clearEj", {ios, 1});
                lshim("__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE5writeEPKci",
                      {os, text, 8});
                printf("  after clear(badbit): state %u, write moved pptr by %u\n",
                       memory.read<uint32_t>(ios + kIosState),
                       memory.read<uint32_t>(sb + kSbPptr) - before);

                // The default virtuals, which are what a derived class that
                // does not override one inherits. Every one of them has to
                // fail rather than guess: overflow and underflow answer eof,
                // sync answers 0, showmanyc answers 0.
                (void)get;
                lshim("__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE8overflowEi",
                      {sb, 'x'});
                const uint32_t ov = probe.cpu().r[0];
                lshim("__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE9underflowEv",
                      {sb});
                const uint32_t un = probe.cpu().r[0];
                lshim("__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE4syncEv",
                      {sb});
                const uint32_t sy = probe.cpu().r[0];
                lshim("__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE9showmanycEv",
                      {sb});
                printf("  base virtuals: overflow %d, underflow %d, sync %d, "
                       "showmanyc %d\n", (int32_t)ov, (int32_t)un, (int32_t)sy,
                       (int32_t)probe.cpu().r[0]);
            }

            // ---- the rest of libstdc++'s streams, which the 191-app survey
            //      found imported
            //
            // Each of these stands where an app's own inlined code stands: the
            // stringstream is built the way GCC 4.2 inlines its constructor --
            // the virtual base, iostream's C2 with a slice of the VTT, the
            // stringbuf laid out by hand around an empty string and handed to
            // _M_stringbuf_init, then the final vptrs out of the VTT -- and
            // everything after that goes through the shims.
            {
                const uint32_t base = 0x50040000u;
                std::string merr;
                if (!memory.mapRange(base, 0x4000, kProtRead | kProtWrite, &merr) ||
                    !memory.commit(&merr)) {
                    fprintf(stderr, "error: %s\n", merr.c_str());
                    return 1;
                }
                memset(memory.host(base), 0, 0x4000);
                LibcBridge& lc = bridge.libc();
                auto table = [&](const char* name) { return lc.iostreamTable(name, loader, bridge); };
                auto at = [&](uint32_t a) { return memory.read<uint32_t>(a); };
                auto vb = [&](uint32_t vptr) { return (int32_t)memory.read<uint32_t>(vptr - 12); };

                // The VTT's shape: the virtual-base offset each entry's table
                // carries, in the Itanium order -- the complete object's 52,
                // the iostream-in-stringstream's 52, the istream-in's 52 and
                // -52, the ostream-in's 44 and -44, the iostream-in's -52 and
                // 44 again, and the complete object's -52 and 44.
                const uint32_t vtt = table("__ZTTSt18basic_stringstreamIcSt11char_traitsIcESaIcEE");
                std::string shape;
                for (int i = 0; i < 10; ++i)
                    shape += (i ? " " : "") + std::to_string(vtt ? vb(at(vtt + 4 * i)) : 0);
                printf("  stringstream VTT offsets: %s\n", shape.c_str());

                // The stringstream, built inline.
                const uint32_t ss = base;
                const uint32_t empty = base + 0x300;  // an _S_empty_rep_storage
                lshim("__ZNSt8ios_baseC2Ev", {ss + 52});
                lshim("__ZNSdC2EPSt15basic_streambufIcSt11char_traitsIcEE", {ss, vtt + 4, 0});
                lshim("__ZNSt15basic_streambufIcSt11char_traitsIcEEC2Ev", {ss + 12});
                memory.write<uint32_t>(ss + 12,
                                    table("__ZTVSt15basic_stringbufIcSt11char_traitsIcESaIcEE") + 8);
                memory.write<uint32_t>(ss + 12 + 32, 0);
                memory.write<uint32_t>(ss + 12 + 36, empty + 12);
                lshim("__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE17_M_stringbuf_initESt"
                      "13_Ios_Openmode", {ss + 12, 0x18});
                memory.write<uint32_t>(ss, at(vtt));
                memory.write<uint32_t>(ss + 52, at(vtt + 32));
                memory.write<uint32_t>(ss + 8, at(vtt + 36));
                lshim("__ZNSt9basic_iosIcSt11char_traitsIcEE4initEPSt15basic_streambufIcS1_E",
                      {ss + 52, ss + 12});
                printf("  inline stringstream: ostream half finds basic_ios at +%d\n",
                       8 + vb(at(ss + 8)));
                const char* words = " words 7\nnext line";
                memcpy(memory.host(base + 0x400), words, strlen(words) + 1);
                lshim("__ZNSolsEi", {ss + 8, 12345});
                lshim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_PKS3_i",
                      {ss + 8, base + 0x400, (uint32_t)strlen(words)});
                const uint32_t out = base + 0x500, n = base + 0x510, pos = base + 0x520;
                lshim("__ZNKSt18basic_stringstreamIcSt11char_traitsIcESaIcEE3strEv", {out, ss});
                std::string whole = gstring(out);
                for (char& ch : whole) if (ch == '\n') ch = '|';
                printf("  inline stringstream str = \"%s\"\n", whole.c_str());
                lshim("__ZNSo5tellpEv", {pos, ss + 8});
                printf("  tellp = %u:%u\n", at(pos), at(pos + 4));
                lshim("__ZNSirsERi", {ss, n});
                const uint32_t first = at(n);
                memory.write<uint32_t>(out, 0);
                lshim("__ZStrsIcSt11char_traitsIcESaIcEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_E",
                      {ss, out});
                const std::string word = gstring(out);
                lshim("__ZNSirsERi", {ss, n});
                const uint32_t second = at(n);
                lshim("__ZSt7getlineIcSt11char_traitsIcESaIcEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_ES4_",
                      {ss, out, '\n'});
                const std::string rest = gstring(out);
                lshim("__ZSt7getlineIcSt11char_traitsIcESaIcEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_ES4_",
                      {ss, out, '\n'});
                printf("  extracted: %u, \"%s\", %u, \"%s\", \"%s\", state %u\n", first,
                       word.c_str(), second, rest.c_str(), gstring(out).c_str(),
                       at(ss + 52 + 20));

                // iostream's protected default constructor, as some gcc 4.2
                // builds inline a stringstream around it: basic_ios's on the
                // virtual base, iostream's C2 with &VTT[1] and no buffer, the
                // stream's own vptrs, the stringbuf laid out by hand (mode
                // in|out, an empty _M_string), init(&stringbuf), and characters
                // put through the ostream half. Over memory that was not zero, so a gcount
                // left alone shows. After the C2 the three vptrs are the
                // iostream-in-stringstream's -- [0] at this, [5] at the virtual
                // base, [6] at +8 -- and the stream is init(0)'s: badbit and no
                // buffer, until the guest's own init.
                {
                    const uint32_t ss3 = base + 0x3a00, empty3 = base + 0x3b00,
                                   out3 = base + 0x3b20;
                    memset(memory.host(ss3), 0xA5, 188);
                    memset(memory.host(empty3), 0, 16);
                    lshim("__ZNSt9basic_iosIcSt11char_traitsIcEEC2Ev", {ss3 + 52});
                    lshim("__ZNSdC2Ev", {ss3, vtt + 4});
                    const bool vptrs = at(ss3) == at(vtt + 4) && at(ss3 + 52) == at(vtt + 24) &&
                                       at(ss3 + 8) == at(vtt + 28);
                    const uint32_t gcount = at(ss3 + 4), state = at(ss3 + 52 + 20),
                                   rdbuf = at(ss3 + 52 + 120);
                    memory.write<uint32_t>(ss3, at(vtt));
                    memory.write<uint32_t>(ss3 + 52, at(vtt + 32));
                    memory.write<uint32_t>(ss3 + 8, at(vtt + 36));
                    lshim("__ZNSt15basic_streambufIcSt11char_traitsIcEEC2Ev", {ss3 + 12});
                    memory.write<uint32_t>(ss3 + 12,
                                        table("__ZTVSt15basic_stringbufIcSt11char_traitsIcESaIcEE") + 8);
                    memory.write<uint32_t>(ss3 + 12 + 32, 0x18);
                    memory.write<uint32_t>(ss3 + 12 + 36, empty3 + 12);
                    lshim("__ZNSt9basic_iosIcSt11char_traitsIcEE4initEPSt15basic_streambufIcS1_E",
                          {ss3 + 52, ss3 + 12});
                    lshim("__ZStlsISt11char_traitsIcEERSt13basic_ostreamIcT_ES5_c", {ss3 + 8, 'q'});
                    lshim("__ZStlsISt11char_traitsIcEERSt13basic_ostreamIcT_ES5_c", {ss3 + 8, 'z'});
                    memory.write<uint32_t>(out3, 0);
                    lshim("__ZNKSt18basic_stringstreamIcSt11char_traitsIcESaIcEE3strEv",
                          {out3, ss3});
                    printf("  iostream() over no buffer: vptrs %s, gcount %u, state %u, rdbuf %u; "
                           "then init and << 'q' << 'z': \"%s\", state %u\n",
                           vptrs ? "from the VTT" : "wrong", gcount, state, rdbuf,
                           gstring(out3).c_str(), at(ss3 + 52 + 20));
                    // And its own destructor, which the guest calls as inlined:
                    // the stringbuf's base, then iostream's D2 with the same
                    // slice of the VTT.
                    lshim("__ZNSt15basic_streambufIcSt11char_traitsIcEED2Ev", {ss3 + 12});
                    lshim("__ZNSdD2Ev", {ss3, vtt + 4});
                }

                // A string stream as the base of a guest's own class, which is
                // where the base-object constructors are called from: the
                // derived constructor runs basic_ios's on the virtual base,
                // which its own layout put past its members, and then the
                // stream's C2 with a slice of its VTT second -- after `this`
                // and before the string. The tables here are a derived class's
                // in the only part read: the virtual-base offset three words
                // in front of each address point. An istringstream with
                // basic_ios at +52 rather than the complete object's +48, over
                // "0", read as a bool into a byte that holds 1; and a
                // stringstream with it at +60 rather than +52, a number put in
                // through the ostream half and read back.
                {
                    auto fake = [&](uint32_t where, int32_t vbase) -> uint32_t {
                        memory.write<uint32_t>(where, static_cast<uint32_t>(vbase));
                        memory.write<uint32_t>(where + 4, 0);
                        memory.write<uint32_t>(where + 8, 0);
                        memory.write<uint32_t>(where + 12, 0);
                        return where + 12;
                    };
                    const uint32_t d = base + 0x1400, dvtt = base + 0x15c0, dstr = base + 0x15e0,
                                   dchars = base + 0x15f0, flag = base + 0x15f8;
                    const uint32_t in_d = fake(base + 0x1500, 52),
                                   ios_in_d = fake(base + 0x1510, -52),
                                   istream_in_d = fake(base + 0x1520, 52),
                                   ios_in_istream = fake(base + 0x1530, -52),
                                   whole = fake(base + 0x1540, 52),
                                   whole_ios = fake(base + 0x1550, -52);
                    const uint32_t slice[4] = {in_d, istream_in_d, ios_in_istream, ios_in_d};
                    for (int i = 0; i < 4; ++i) memory.write<uint32_t>(dvtt + 4 * i, slice[i]);
                    memset(memory.host(d), 0xA5, 52 + 136);
                    memcpy(memory.host(dchars), "0", 2);
                    lshim("__ZNSsC1EPKcRKSaIcE", {dstr, dchars, 0});
                    lshim("__ZNSt9basic_iosIcSt11char_traitsIcEEC2Ev", {d + 52});
                    lshim("__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEEC2ERKSsSt13_Ios_"
                          "Openmode", {d, dvtt, dstr, 0x08});
                    const bool vptrs = at(d) == in_d && at(d + 52) == ios_in_d;
                    const bool kept = at(d + 48) == 0xA5A5A5A5u;
                    memory.write<uint32_t>(d, whole);
                    memory.write<uint32_t>(d + 52, whole_ios);
                    memory.write<uint8_t>(flag, 1);
                    lshim("__ZNSi10_M_extractIbEERSiRT_", {d, flag});
                    printf("  istringstream as a base, basic_ios at +52: vptrs %s, the member "
                           "between %s; \"0\" as a bool: read %u, state %u\n",
                           vptrs ? "from the VTT" : "wrong", kept ? "kept" : "written over",
                           memory.read<uint8_t>(flag), at(d + 52 + 20));
                    lshim("__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEED2Ev", {d, dvtt});
                    lshim("__ZNSt9basic_iosIcSt11char_traitsIcEED2Ev", {d + 52});

                    // The stringstream's slice is ten long: its own, the
                    // iostream's seven, then the virtual base's and the
                    // ostream half's, which is eight in and so 52 from it.
                    const uint32_t d2 = base + 0x1600, d2vtt = base + 0x1700, n2 = base + 0x1730;
                    const uint32_t ss_in_d = fake(base + 0x16d0, 60),
                                   ss_ios = fake(base + 0x16e0, -60),
                                   ss_out = fake(base + 0x16f0, 52);
                    for (int i = 0; i < 10; ++i)
                        memory.write<uint32_t>(d2vtt + 4 * i, i == 8 ? ss_ios : i == 9 ? ss_out : ss_in_d);
                    memset(memory.host(d2), 0xA5, 60 + 136);
                    lshim("__ZNSt9basic_iosIcSt11char_traitsIcEEC2Ev", {d2 + 60});
                    lshim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC2ESt13_Ios_"
                          "Openmode", {d2, d2vtt, 0x18});
                    const bool vptrs2 = at(d2) == ss_in_d && at(d2 + 60) == ss_ios &&
                                        at(d2 + 8) == ss_out;
                    const bool kept2 = at(d2 + 52) == 0xA5A5A5A5u && at(d2 + 56) == 0xA5A5A5A5u;
                    memory.write<uint32_t>(n2, 0);
                    lshim("__ZNSolsEi", {d2 + 8, 77});
                    lshim("__ZNSirsERi", {d2, n2});
                    printf("  stringstream as a base, basic_ios at +60: vptrs %s, the members "
                           "between %s; << 77 then >>: %u, state %u\n",
                           vptrs2 ? "from the VTT" : "wrong", kept2 ? "kept" : "written over",
                           at(n2), at(d2 + 60 + 20));
                    lshim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED2Ev", {d2, d2vtt});
                    lshim("__ZNSt9basic_iosIcSt11char_traitsIcEED2Ev", {d2 + 60});
                }

                // A host-built stringbuf, read through a standalone istream
                // constructed over it.
                const uint32_t sb = base + 0x600, is = base + 0x680, str = base + 0x7f0;
                memcpy(memory.host(base + 0x7c0), "17 abc", 7);
                lshim("__ZNSsC1EPKcRKSaIcE", {str, base + 0x7c0, 0});
                lshim("__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEEC1ERKSsSt13_Ios_Openmode",
                      {sb, str, 0x08});
                lshim("__ZNSiC1EPSt15basic_streambufIcSt11char_traitsIcEE", {is, sb});
                lshim("__ZNSirsERs", {is, n});
                const uint16_t sv = memory.read<uint16_t>(n);
                const uint32_t ch = base + 0x530;
                lshim("__ZStrsIcSt11char_traitsIcEERSt13basic_istreamIT_T0_ES6_RS3_", {is, ch});
                printf("  istream over a stringbuf: short %u, char '%c', vbase %d\n", sv,
                       memory.read<uint8_t>(ch), vb(at(is)));

                // Doubles, by operator>> and by _M_extract<double>, and a long
                // read in the stream's own base, which is dec.
                {
                    const uint32_t sb2 = base + 0x2000, is2 = base + 0x2080,
                                   str2 = base + 0x21f0, d = base + 0x2200,
                                   l = base + 0x2210;
                    memcpy(memory.host(base + 0x21c0), "2.5 3.25 010", 13);
                    lshim("__ZNSsC1EPKcRKSaIcE", {str2, base + 0x21c0, 0});
                    lshim("__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEEC1ERKSsSt13_Ios_Openmode",
                          {sb2, str2, 0x08});
                    lshim("__ZNSiC1EPSt15basic_streambufIcSt11char_traitsIcEE", {is2, sb2});
                    double d1 = 0, d2 = 0;
                    lshim("__ZNSirsERd", {is2, d});
                    memcpy(&d1, memory.host(d), 8);
                    lshim("__ZNSi10_M_extractIdEERSiRT_", {is2, d});
                    memcpy(&d2, memory.host(d), 8);
                    lshim("__ZNSirsERl", {is2, l});
                    printf("  doubles and a long: %g %g %u\n", d1, d2, at(l));
                }

                // num_get's ends: eofbit whenever the characters ran out (one
                // guest's parser counts anything else a failure), the
                // stream left on the first character the grammar refused, and
                // failbit where gcc 4.2's has it -- an unsigned type takes no
                // minus sign, a number too big for its type, a bool other than
                // 0 or 1, a stream that is only whitespace. void* is hex.
                {
                    std::string seen;
                    auto one = [&](uint32_t at_, const char* text, const char* sym,
                                   unsigned bytes) {
                        const uint32_t sbx = at_, isx = at_ + 0x80, strx = at_ + 0x1f0,
                                       txt = at_ + 0x1c0, val = at_ + 0x1a0,
                                       ch = at_ + 0x1b0;
                        memcpy(memory.host(txt), text, strlen(text) + 1);
                        lshim("__ZNSsC1EPKcRKSaIcE", {strx, txt, 0});
                        lshim("__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEEC1ERKSsSt13_Ios_Openmode",
                              {sbx, strx, 0x08});
                        lshim("__ZNSiC1EPSt15basic_streambufIcSt11char_traitsIcEE", {isx, sbx});
                        memory.write<uint32_t>(val, 0xAAAAAAAAu);
                        memory.write<uint32_t>(val + 4, 0xAAAAAAAAu);
                        lshim(sym, {isx, val});
                        const uint32_t state = at(isx + vb(at(isx)) + 20);
                        uint64_t v = 0, untouched = 0;
                        memcpy(&v, memory.host(val), bytes);
                        memset(&untouched, 0xAA, bytes);
                        char buf[64];
                        if (v == untouched) snprintf(buf, sizeof buf, "?");
                        else if (bytes == 8 && strstr(sym, "IdE")) {
                            double d;
                            memcpy(&d, &v, 8);
                            snprintf(buf, sizeof buf, "%g", d);
                        } else snprintf(buf, sizeof buf, "%llu", (unsigned long long)v);
                        seen += buf;
                        seen += "/" + std::to_string(state);
                        if (state == 0) {
                            lshim("__ZStrsIcSt11char_traitsIcEERSt13basic_istreamIT_T0_ES6_RS3_",
                                  {isx, ch});
                            seen += std::string(" ") + (char)memory.read<uint8_t>(ch);
                        }
                        seen += ", ";
                    };
                    one(base + 0x2400, "6000", "__ZNSi10_M_extractIyEERSiRT_", 8);
                    one(base + 0x2600, "6000x", "__ZNSi10_M_extractIyEERSiRT_", 8);
                    one(base + 0x2800, "12abc", "__ZNSirsERi", 4);
                    one(base + 0x2a00, "-5", "__ZNSi10_M_extractImEERSiRT_", 4);
                    one(base + 0x2c00, "70000", "__ZNSirsERs", 2);
                    one(base + 0x2e00, "1f", "__ZNSi10_M_extractIPvEERSiRT_", 4);
                    one(base + 0x3000, "1", "__ZNSi10_M_extractIbEERSiRT_", 1);
                    one(base + 0x3200, "2", "__ZNSi10_M_extractIbEERSiRT_", 1);
                    one(base + 0x3400, "   ", "__ZNSi10_M_extractIlEERSiRT_", 4);
                    one(base + 0x3600, "4294967296", "__ZNSi10_M_extractImEERSiRT_", 4);
                    one(base + 0x3800, " -2.5e1", "__ZNSi10_M_extractIdEERSiRT_", 8);
                    printf("  num_get ends: %s\n", seen.c_str());
                }

                // setfill, setw and fill() on an ostringstream.
                const uint32_t oss = base + 0x800;
                lshim("__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEEC1ESt13_Ios_Openmode",
                      {oss, 0x10});
                lshim("__ZStlsIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_St8_SetfillIS3_E",
                      {oss, '*'});
                lshim("__ZStlsIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_St5_Setw", {oss, 5});
                lshim("__ZNSolsEi", {oss, 42});
                lshim("__ZStlsISt11char_traitsIcEERSt13basic_ostreamIcT_ES5_c", {oss, '!'});
                lshim("__ZNSolsEx", {oss, 0xFFFFFFFFu, 0xFFFFFFFFu});
                lshim("__ZNKSt9basic_iosIcSt11char_traitsIcEE4fillEv", {oss + 44});
                const char fill = (char)probe.cpu().r[0];
                memory.write<uint32_t>(out, 0);
                lshim("__ZNKSt15basic_stringbufIcSt11char_traitsIcESaIcEE3strEv", {out, oss + 4});
                printf("  setfill/setw: \"%s\", fill '%c'\n", gstring(out).c_str(), fill);
                // And str("") on the same stream, the way <sstream> inlines it:
                // the buffer's own _M_string assigned, then _M_stringbuf_init.
                // A record that kept its text went on appending after it --
                // Ogre's window handle read "10738625280".
                memcpy(memory.host(base + 0x7f0), "", 1);
                lshim("__ZNSs6assignEPKcm", {oss + 4 + 36, base + 0x7f0, 0});
                lshim("__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE17_M_stringbuf_initESt13_Ios_Openmode",
                      {oss + 4, 0x10});
                lshim("__ZNSolsEi", {oss, 7});
                memory.write<uint32_t>(out, 0);
                lshim("__ZNKSt15basic_stringbufIcSt11char_traitsIcESaIcEE3strEv", {out, oss + 4});
                printf("  str(\"\") then << 7: \"%s\"\n", gstring(out).c_str());
                // And what an inlined str() reads: string(pbase, max(pptr,
                // egptr)) when there is a put area and the buffer's own
                // _M_string when there is none. Either has to hold the text.
                // Ogre reads its window handle that way. `put` is the put
                // area as code that reads the three words itself sees it --
                // string(pbase, pptr - pbase) -- and how much room an inlined
                // sputc would find in it.
                auto put_area = [&](uint32_t sb) -> std::string {
                    const uint32_t pb = at(sb + 16), pp = at(sb + 20);
                    if (!pb || pp < pb || memory.regionEnd(pb) < uint64_t(pp)) return "";
                    return std::string(reinterpret_cast<const char*>(memory.host(pb)), pp - pb);
                };
                auto inline_str = [&](uint32_t sb) -> std::string {
                    const uint32_t pb = at(sb + 16), pp = at(sb + 20), eg = at(sb + 12);
                    if (!pp) return gstring(sb + 36);
                    const uint32_t hi = std::max(pp, eg);
                    if (!pb || hi < pb || memory.regionEnd(pb) < uint64_t(hi)) return "?";
                    return std::string(reinterpret_cast<const char*>(memory.host(pb)), hi - pb);
                };
                lshim("__ZNSolsEm", {oss, 1275068916u});
                printf("  inline str(): \"%s\", _M_string \"%s\"\n",
                       inline_str(oss + 4).c_str(), gstring(oss + 4 + 36).c_str());
                printf("  the put area, read without a call: \"%s\", room %u\n",
                       put_area(oss + 4).c_str(), at(oss + 4 + 24) - at(oss + 4 + 20));
                // A whole buffer inserted with operator<<(streambuf*), which
                // is how a file is poured into a string, and then read back
                // out of the three words.
                {
                    const uint32_t src = base + 0x3e00, dst = base + 0x3f00,
                                   lit = base + 0x3d80;
                    const char* body = "events: [1, 2, 3]";
                    memcpy(memory.host(lit), body, strlen(body) + 1);
                    lshim("__ZNSsC1EPKcRKSaIcE", {base + 0x3df0, lit, 0});
                    lshim("__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEEC1ERKSsSt13_Ios_Openmode",
                          {src, base + 0x3df0, 0x08});
                    lshim("__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEEC1ESt13_Ios_Openmode",
                          {dst, 0x10});
                    printf("  a new ostringstream's put area: \"%s\", inline str() \"%s\"\n",
                           put_area(dst + 4).c_str(), inline_str(dst + 4).c_str());
                    lshim("__ZNSolsEPSt15basic_streambufIcSt11char_traitsIcEE", {dst, src + 8});
                    printf("  << streambuf*, the put area: \"%s\", room %u\n",
                           put_area(dst + 4).c_str(), at(dst + 4 + 24) - at(dst + 4 + 20));
                    // An inlined sputc finds no room and calls overflow().
                    lshim("__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE8overflowEi",
                          {dst + 4, '!'});
                    printf("  ...and after overflow('!'): \"%s\", inline str() \"%s\"\n",
                           put_area(dst + 4).c_str(), inline_str(dst + 4).c_str());
                    lshim("__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED1Ev", {dst});
                    lshim("__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEED1Ev", {src});
                }
                // And str("") the way some gcc 4.2 builds inline it, with
                // _M_stringbuf_init folded away: _M_string assigned, then
                // _M_sync(data, 0, 0) called directly. On a stream this side
                // built the text is in the record and the put area is the
                // record's, so the sync is the record's too: a sync that
                // wrote pbase == pptr into such a buffer sent every insertion
                // after it to the record while the guest's inlined str() --
                // string(pbase, max(pptr, egptr)) whenever pptr is set -- read
                // nothing at all.
                {
                    const uint32_t ss4 = base + 0x3c00, sb4 = ss4 + 12,
                                   lit = base + 0x3d00, blank = base + 0x3d40,
                                   out4 = base + 0x3d50;
                    lshim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC1ESt13_Ios_Openmode",
                          {ss4, 0x18});
                    memcpy(memory.host(lit), "old", 4);
                    lshim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_PKS3_i",
                          {ss4 + 8, lit, 3});
                    memcpy(memory.host(blank), "", 1);
                    lshim("__ZNSs6assignEPKcm", {sb4 + 36, blank, 0});
                    lshim("__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE7_M_syncEPcmm",
                          {sb4, at(sb4 + 36), 0, 0});
                    const char* src = "void main(){}";
                    memcpy(memory.host(lit), src, strlen(src) + 1);
                    lshim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_PKS3_i",
                          {ss4 + 8, lit, (uint32_t)strlen(src)});
                    memory.write<uint32_t>(out4, 0);
                    lshim("__ZNKSt15basic_stringbufIcSt11char_traitsIcESaIcEE3strEv", {out4, sb4});
                    printf("  str(\"\") as _M_sync, then <<: inline str() \"%s\", _M_string \"%s\", "
                           "str() \"%s\"\n",
                           inline_str(sb4).c_str(), gstring(sb4 + 36).c_str(),
                           gstring(out4).c_str());
                    // And with nothing called but the assign, as gcc 4.0 has
                    // it: the six words written by the guest. `sync` is
                    // _M_sync's own arithmetic.
                    auto sync = [&](uint32_t sb, uint32_t i, uint32_t o) {
                        const uint32_t mode = at(sb + 32), data = at(sb + 36);
                        const uint32_t endg = data + at(data - 12), endp = data + at(data - 8);
                        const bool in = mode & 0x08;
                        memory.write<uint32_t>(sb + 4, in ? data : endg);
                        memory.write<uint32_t>(sb + 8, in ? data + i : endg);
                        memory.write<uint32_t>(sb + 12, endg);
                        if (!(mode & 0x10)) return;
                        memory.write<uint32_t>(sb + 16, data);
                        memory.write<uint32_t>(sb + 20, data + o);
                        memory.write<uint32_t>(sb + 24, endp);
                    };
                    auto put = [&](const char* s) {
                        memcpy(memory.host(lit), s, strlen(s) + 1);
                        lshim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_PKS3_i",
                              {ss4 + 8, lit, (uint32_t)strlen(s)});
                    };
                    lshim("__ZNSs6assignEPKcm", {sb4 + 36, blank, 0});
                    sync(sb4, 0, 0);
                    put("new");
                    lshim("__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE9showmanycEv", {sb4});
                    const uint32_t many = probe.cpu().r[0];
                    printf("  str(\"\") inlined whole, then <<: inline str() \"%s\", _M_string \"%s\", "
                           "showmanyc %u\n",
                           inline_str(sb4).c_str(), gstring(sb4 + 36).c_str(), many);
                    // A text with one character taken by an inlined sbumpc
                    // and one put over its first by an inlined sputc.
                    memcpy(memory.host(lit), "abcd", 5);
                    lshim("__ZNSs6assignEPKcm", {sb4 + 36, lit, 4});
                    sync(sb4, 1, 0);
                    memory.write<uint8_t>(at(sb4 + 20), 'A');
                    memory.write<uint32_t>(sb4 + 20, at(sb4 + 20) + 1);
                    put("B");
                    lshim("__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE9underflowEv", {sb4});
                    printf("  ...with a text, read and written inline, then <<: inline str() \"%s\", "
                           "next '%c'\n",
                           inline_str(sb4).c_str(), (char)probe.cpu().r[0]);
                    // setw on the input side: the width a string extraction
                    // is bounded by, in the same word the output side uses.
                    lshim("__ZStrsIcSt11char_traitsIcEERSt13basic_istreamIT_T0_ES6_St5_Setw",
                          {ss4, 7});
                    printf("  istream >> setw(7): width %u, answers the stream %d\n",
                           at(ss4 + vbase(ss4) + 8), probe.cpu().r[0] == ss4);
                    lshim("__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev", {ss4});
                }

                // The locale: the classic one and its ctype<char>, then a copy
                // with a facet installed the way Boost.Filesystem does it.
                lshim("__ZNSt6locale7classicEv", {});
                const uint32_t classic = probe.cpu().r[0];
                const uint32_t impl = at(classic);
                lshim("__ZSt9use_facetISt5ctypeIcEERKT_RKSt6locale", {classic});
                const uint32_t ct = probe.cpu().r[0];
                printf("  classic: %u facets, name \"%s\"; ctype widen_ok %u, widen('A') '%c', "
                       "table %u\n",
                       at(impl + 8), (const char*)memory.host(at(at(impl + 16))), memory.read<uint8_t>(ct + 28),
                       memory.read<uint8_t>(ct + 29 + 'A'), at(ct + 24));
                lshim("__ZNKSt5ctypeIcE10do_toupperEc", {ct, 'q'});
                printf("  ctype do_toupper('q') = '%c', vtable slot 2 is %s\n",
                       (char)probe.cpu().r[0],
                       at(at(ct) + 8) == loader.trapForSymbol("__ZNKSt5ctypeIcE10do_toupperEc")
                           ? "do_toupper(char)"
                           : "something else");
                lshim("__Znwm", {20});
                const uint32_t impl2 = probe.cpu().r[0];
                lshim("__Znwm", {12});
                const uint32_t facet = probe.cpu().r[0];
                lshim("__ZNSt6locale5_ImplC1ERKS0_m", {impl2, impl, 1});
                lshim("__ZNSt7codecvtIwc11__mbstate_tEC2Em", {facet, 0});
                lshim("__ZNSt6locale5_Impl16_M_install_facetEPKNS_2idEPKNS_5facetE",
                      {impl2, table("__ZNSt7codecvtIwc11__mbstate_tE2idE"), facet});
                // And what the template constructor does last, inline: the
                // new locale has no name.
                const uint32_t names2 = at(impl2 + 16);
                lshim("__ZdaPv", {at(names2)});
                memory.write<uint32_t>(names2, 0);
                const uint32_t loc2 = base + 0x900, loc3 = base + 0x904;
                memory.write<uint32_t>(loc2, impl2);
                lshim("__ZSt9use_facetISt7codecvtIwc11__mbstate_tEERKT_RKSt6locale", {loc2});
                const bool found = probe.cpu().r[0] == facet;
                lshim("__ZNKSt6localeeqERKS_", {loc2, classic});
                const uint32_t eq_classic = probe.cpu().r[0];
                lshim("__ZNSt6localeC1ERKS_", {loc3, loc2});
                lshim("__ZNKSt6localeeqERKS_", {loc3, loc2});
                const uint32_t eq_copy = probe.cpu().r[0];
                printf("  installed facet found %s, refs %u, impl refs %u; == classic %u, == "
                       "its copy %u\n",
                       found ? "yes" : "no", at(facet + 4), at(impl2), eq_classic, eq_copy);

                // codecvt<wchar_t>: UTF-8 out and back in.
                const uint32_t wide = base + 0xa00, bytes = base + 0xa40, wback = base + 0xa80;
                const uint32_t fnext = base + 0xac0, tnext = base + 0xac4, state = base + 0xb00;
                memory.write<uint32_t>(wide, 'a');
                memory.write<uint32_t>(wide + 4, 0xE9);
                memory.write<uint32_t>(wide + 8, 0x65E5);
                {
                    unsigned i = 0;
                    for (uint32_t v : {facet, state, wide, wide + 12})
                        probe.cpu().r[i++] = v;
                    const uint32_t sp = probe.cpu().sp();
                    memory.write<uint32_t>(sp, fnext);
                    memory.write<uint32_t>(sp + 4, bytes);
                    memory.write<uint32_t>(sp + 8, bytes + 16);
                    memory.write<uint32_t>(sp + 12, tnext);
                    std::string serr;
                    lc.call("__ZNKSt7codecvtIwc11__mbstate_tE6do_outERS0_PKwS4_RS4_PcS6_RS6_", probe,
                            bridge, &serr);
                    const uint32_t out_result = probe.cpu().r[0];
                    const uint32_t nbytes = at(tnext) - bytes;
                    i = 0;
                    for (uint32_t v : {facet, state, bytes, bytes + nbytes})
                        probe.cpu().r[i++] = v;
                    memory.write<uint32_t>(sp, fnext);
                    memory.write<uint32_t>(sp + 4, wback);
                    memory.write<uint32_t>(sp + 8, wback + 64);
                    memory.write<uint32_t>(sp + 12, tnext);
                    lc.call("__ZNKSt7codecvtIwc11__mbstate_tE5do_inERS0_PKcS4_RS4_PwS6_RS6_", probe,
                            bridge, &serr);
                    printf("  codecvt<wchar_t>: out %u, %u bytes; in %u, %u chars: %x %x %x\n",
                           out_result, nbytes, probe.cpu().r[0], (at(tnext) - wback) / 4,
                           at(wback), at(wback + 4), at(wback + 8));
                }
                lshim("__ZNSt6localeD1Ev", {loc3});
                lshim("__ZNSt6localeD1Ev", {loc2});
                printf("  after both locales go: impl facets %u\n", at(impl2 + 4));

                // A filebuf on its own: a name that does not exist, then one
                // that does.
                const uint32_t fb = base + 0xc00;
                memcpy(memory.host(base + 0xf00), "/nonexistent/ios32", 19);
                memcpy(memory.host(base + 0xf40), "/dev/null", 10);
                lshim("__ZNSt13basic_filebufIcSt11char_traitsIcEEC1Ev", {fb});
                lshim("__ZNSt13basic_filebufIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode",
                      {fb, base + 0xf00, 0x08});
                const uint32_t bad_open = probe.cpu().r[0];
                lshim("__ZNSt13basic_filebufIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode",
                      {fb, base + 0xf40, 0x10});
                const uint32_t good_open = probe.cpu().r[0];
                lshim("__ZNKSt13basic_filebufIcSt11char_traitsIcEE7is_openEv", {fb});
                const uint32_t open_now = probe.cpu().r[0];
                lshim("__ZNSt13basic_filebufIcSt11char_traitsIcEE5closeEv", {fb});
                lshim("__ZNKSt13basic_filebufIcSt11char_traitsIcEE7is_openEv", {fb});
                printf("  filebuf: missing %s, /dev/null %s, open %u, after close %u\n",
                       bad_open ? "opened" : "refused", good_open == fb ? "opened" : "refused",
                       open_now, probe.cpu().r[0]);
                lshim("__ZNSt13basic_filebufIcSt11char_traitsIcEED1Ev", {fb});

                // <strstream>: an ostrstream over a sixteen-byte array, and a
                // strstream that has to grow.
                const uint32_t os = base + 0x1000, arr = base + 0x1100, sst = base + 0x1200;
                lshim("__ZNSt10ostrstreamC1EPciSt13_Ios_Openmode", {os, arr, 16, 0x10});
                memcpy(memory.host(base + 0x1180), "abc", 4);
                lshim("__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_PKS3_i",
                      {os, base + 0x1180, 3});
                lshim("__ZNSolsEi", {os, 42});
                lshim("__ZNKSt10ostrstream6pcountEv", {os});
                printf("  ostrstream: \"%.*s\", pcount %u\n", (int)probe.cpu().r[0],
                       (const char*)memory.host(arr), probe.cpu().r[0]);
                lshim("__ZNSt9strstreamC1Ev", {sst});
                for (int i = 0; i < 40; ++i) lshim("__ZNSolsEi", {sst + 8, (uint32_t)i % 10});
                lshim("__ZNKSt9strstream6pcountEv", {sst});
                const uint32_t pc = probe.cpu().r[0];
                lshim("__ZNSt9strstream3strEv", {sst});
                printf("  strstream: pcount %u, str \"%.*s\"\n", pc, (int)pc,
                       (const char*)memory.host(probe.cpu().r[0]));
                lshim("__ZNSt9strstreamD1Ev", {sst});
                // And the default ostrstream, which grows a buffer of its own.
                const uint32_t dos = base + 0x1300;
                lshim("__ZNSt10ostrstreamC1Ev", {dos});
                for (int i = 0; i < 30; ++i) lshim("__ZNSolsEi", {dos, (uint32_t)i % 10});
                lshim("__ZNKSt10ostrstream6pcountEv", {dos});
                const uint32_t dpc = probe.cpu().r[0];
                lshim("__ZNSt10ostrstream3strEv", {dos});
                printf("  default ostrstream: pcount %u, str \"%.*s\"\n", dpc, (int)dpc,
                       (const char*)memory.host(probe.cpu().r[0]));
                lshim("__ZNSt10ostrstreamD1Ev", {dos});

                // ios_base::_M_init over a stream whose formatting state is
                // anything, the state read back through rdstate(), whether
                // the standard streams follow stdio, and the reference count
                // __atomic_add moves without answering.
                const uint32_t ib = base + 0x1800;
                lshim("__ZNSt8ios_baseC2Ev", {ib});
                memory.write<uint32_t>(ib + 4, 17);      // _M_precision
                memory.write<uint32_t>(ib + 8, 9);       // _M_width
                memory.write<uint32_t>(ib + 12, 0x8);    // _M_flags: hex
                lshim("__ZNSt8ios_base7_M_initEv", {ib});
                printf("  _M_init: precision %u, width %u, flags 0x%x, locale %s\n",
                       memory.read<uint32_t>(ib + 4), memory.read<uint32_t>(ib + 8),
                       memory.read<uint32_t>(ib + 12), memory.read<uint32_t>(ib + 108) ? "set" : "none");
                memory.write<uint32_t>(ib + 20, 6);      // _M_streambuf_state: eof | fail
                lshim("__ZNKSt9basic_iosIcSt11char_traitsIcEE7rdstateEv", {ib});
                printf("  rdstate: %u\n", probe.cpu().r[0]);
                // exceptions() reads the mask back, and narrow() in the
                // classic locale is the character it was given.
                memory.write<uint32_t>(ib + 16, 5);      // _M_exception: bad | fail
                lshim("__ZNKSt9basic_iosIcSt11char_traitsIcEE10exceptionsEv", {ib});
                const uint32_t mask = probe.cpu().r[0];
                memory.write<uint32_t>(ib + 16, 0);
                lshim("__ZNKSt9basic_iosIcSt11char_traitsIcEE6narrowEcc", {ib, 'q', '?'});
                printf("  exceptions(): %u, narrow('q', '?'): '%c'\n", mask, (char)probe.cpu().r[0]);
                lshim("__ZNSt8ios_base15sync_with_stdioEb", {0});
                const uint32_t was_synced = probe.cpu().r[0];
                lshim("__ZNSt8ios_base15sync_with_stdioEb", {1});
                printf("  sync_with_stdio: %u then %u\n", was_synced, probe.cpu().r[0]);
                const uint32_t count = base + 0x1900;
                memory.write<uint32_t>(count, 5);
                probe.cpu().r[0] = 0xdddd;
                lshim("__ZN9__gnu_cxx12__atomic_addEPVii", {count, (uint32_t)-2});
                printf("  __atomic_add(5, -2): %u\n", memory.read<uint32_t>(count));

                // ---- and libc++'s locale, facets and the rest of its streams
                //
                // A stream laid out the way an app's inlined constructor lays
                // one out -- this side's standalone istream table, basic_ios
                // at +8, ios_base::init over a streambuf with a get area and a
                // put area -- and everything after that through the shims.
                const uint32_t cb = base + 0x2000;
                const uint32_t cis = cb, cios = cb + 8, csb = cb + 0x100;
                const uint32_t cget = cb + 0x200, cput = cb + 0x300;
                const uint32_t ivt = table("__ZTVNSt3__113basic_istreamIcNS_11char_traitsIcEEEE");
                memory.write<uint32_t>(cis, ivt + 12);
                memory.write<uint32_t>(cios, ivt + 32);
                lshim("__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEEC1Ev", {csb});
                const char* in_text = "  -42 3.5e2 1 rest of it\nline two";
                memcpy(memory.host(cget), in_text, strlen(in_text));
                memory.write<uint32_t>(csb + 8, cget);
                memory.write<uint32_t>(csb + 12, cget);
                memory.write<uint32_t>(csb + 16, cget + (uint32_t)strlen(in_text));
                memory.write<uint32_t>(csb + 24, cput);
                memory.write<uint32_t>(csb + 28, cput + 64);
                lshim("__ZNSt3__18ios_base4initEPv", {cios, csb});
                const uint32_t v = cb + 0x400;
                lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERi", {cis, v});
                const int32_t iv = (int32_t)at(v);
                lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERd", {cis, v});
                double dv;
                memcpy(&dv, memory.host(v), 8);
                lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERb", {cis, v});
                const uint8_t bv = memory.read<uint8_t>(v);
                const uint32_t line = cb + 0x480;
                lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE7getlineEPcic",
                      {cis, line, 64, '\n'});
                const uint32_t gc = at(cis + 4);
                const std::string first_line((const char*)memory.host(line));
                lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE4readEPci", {cis, line, 20});
                printf("  libc++ extractions: %d, %g, %u, \"%s\" (gcount %u), read %u, state %u\n",
                       iv, dv, bv, first_line.c_str(), gc, at(cis + 4), at(cios + 16));

                // putback and unget over the same buffer, read again from "-42":
                // the character handed back is the next one got, and a
                // putback of one that is not there goes to pbackfail, which
                // the standalone buffer answers with EOF -- badbit.
                {
                    lshim("__ZNSt3__18ios_base5clearEj", {cios, 0});
                    memory.write<uint32_t>(csb + 12, cget + 2);
                    lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE3getEv", {cis});
                    const char first = (char)probe.cpu().r[0];
                    lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE7putbackEc", {cis, '-'});
                    const uint32_t after_back = at(cios + 16);
                    lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE3getEv", {cis});
                    const char again = (char)probe.cpu().r[0];
                    lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE5ungetEv", {cis});
                    lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE3getEv", {cis});
                    const char third = (char)probe.cpu().r[0];
                    lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE7putbackEc", {cis, 'x'});
                    printf("  libc++ putback: '%c', state %u, '%c', unget '%c', a wrong one state %u\n",
                           first, after_back, again, third, at(cios + 16));
                }
                // get(streambuf&, delim) from "-42 ...": up to the space, which
                // stays, into another buffer's put area.
                {
                    lshim("__ZNSt3__18ios_base5clearEj", {cios, 0});
                    memory.write<uint32_t>(csb + 12, cget + 2);
                    const uint32_t dsb = cb + 0x880, dput = cb + 0x8c0;
                    lshim("__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEEC1Ev", {dsb});
                    memory.write<uint32_t>(dsb + 20, dput);
                    memory.write<uint32_t>(dsb + 24, dput);
                    memory.write<uint32_t>(dsb + 28, dput + 32);
                    lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE3getERNS_15basic_streambufIcS2_EEc",
                          {cis, dsb, ' '});
                    const uint32_t moved = at(cis + 4);  // before peek, which zeroes it
                    lshim("__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE4peekEv", {cis});
                    printf("  libc++ get into a streambuf up to ' ': \"%.*s\", gcount %u, next '%c'\n",
                           (int)(at(dsb + 24) - dput), (const char*)memory.host(dput), moved,
                           (char)probe.cpu().r[0]);
                }

                // A formatted double, and the facets through the locale.
                lshim("__ZNSt3__18ios_base5clearEj", {cios, 0});
                memory.write<uint32_t>(cios + 12, 8);    // width
                memory.write<uint32_t>(cios + 76, '_');  // fill
                const uint32_t os_vt = table("__ZTVNSt3__113basic_ostreamIcNS_11char_traitsIcEEEE");
                const uint32_t cos = cb + 0x500;
                memory.write<uint32_t>(cos, os_vt + 12);
                memory.write<uint32_t>(cos + 4, os_vt + 32);
                lshim("__ZNSt3__18ios_base4initEPv", {cos + 4, csb});
                memory.write<uint32_t>(cos + 4 + 12, 8);
                memory.write<uint32_t>(cos + 4 + 76, '_');
                lshim("__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEd",
                      {cos, 0, 0x40091EB8u});  // 3.14 as two words, low first
                printf("  libc++ << 3.14 with width 8 and fill '_': \"%.*s\"\n",
                       (int)(at(csb + 24) - cput), (const char*)memory.host(cput));

                // __codecvt_utf8_utf16<char16_t>, the pair a guest's
                // wstring_convert drives: "a", "\u00e9" and U+1F600 as UTF-16
                // -- the last a surrogate pair -- out to UTF-8 and back. The
                // facet is the guest's: its largest code point at +8, its mode
                // at +12.
                {
                    const uint32_t f16 = cb + 0x700, u16 = cb + 0x720, u8 = cb + 0x740,
                                   back = cb + 0x760, fnx = cb + 0x780, tnx = cb + 0x784;
                    memory.write<uint32_t>(f16 + 8, 0x10FFFF);
                    memory.write<uint32_t>(f16 + 12, 0);
                    const uint16_t text[] = {'a', 0xE9, 0xD83D, 0xDE00};
                    for (int k = 0; k < 4; ++k) memory.write<uint16_t>(u16 + 2 * k, text[k]);
                    auto conv = [&](const char* name, uint32_t from, uint32_t from_end, uint32_t to,
                                    uint32_t to_end) {
                        unsigned i = 0;
                        for (uint32_t v : {f16, cb + 0x7a0, from, from_end}) probe.cpu().r[i++] = v;
                        const uint32_t sp = probe.cpu().sp();
                        memory.write<uint32_t>(sp, fnx);
                        memory.write<uint32_t>(sp + 4, to);
                        memory.write<uint32_t>(sp + 8, to_end);
                        memory.write<uint32_t>(sp + 12, tnx);
                        std::string serr;
                        lc.call(name, probe, bridge, &serr);
                        return probe.cpu().r[0];
                    };
                    const uint32_t r_out = conv(
                        "__ZNKSt3__120__codecvt_utf8_utf16IDsE6do_outER11__mbstate_tPKDsS5_RS5_PcS7_RS7_",
                        u16, u16 + 8, u8, u8 + 16);
                    const uint32_t n8 = at(tnx) - u8;
                    const uint32_t r_in = conv(
                        "__ZNKSt3__120__codecvt_utf8_utf16IDsE5do_inER11__mbstate_tPKcS5_RS5_PDsS7_RS7_",
                        u8, u8 + n8, back, back + 16);
                    const uint32_t n16 = (at(tnx) - back) / 2;
                    const uint32_t r_part = conv(
                        "__ZNKSt3__120__codecvt_utf8_utf16IDsE5do_inER11__mbstate_tPKcS5_RS5_PDsS7_RS7_",
                        u8, u8 + n8 - 1, back, back + 16);
                    printf("  codecvt_utf8_utf16<char16_t>: out %u, %u bytes; in %u, %u units: "
                           "%x %x %x %x; cut short %u\n",
                           r_out, n8, r_in, n16, memory.read<uint16_t>(back), memory.read<uint16_t>(back + 2),
                           memory.read<uint16_t>(back + 4), memory.read<uint16_t>(back + 6), r_part);
                }

                lshim("__ZNSt3__16locale7classicEv", {});
                const uint32_t cclassic = probe.cpu().r[0];
                lshim("__ZNKSt3__16locale9has_facetERNS0_2idE",
                      {cclassic, table("__ZNSt3__17codecvtIcc11__mbstate_tE2idE")});
                const uint32_t has_cvt = probe.cpu().r[0];
                lshim("__ZNKSt3__16locale9use_facetERNS0_2idE",
                      {cclassic, table("__ZNSt3__17codecvtIcc11__mbstate_tE2idE")});
                const uint32_t cvt = probe.cpu().r[0];
                lshim("__ZNKSt3__17codecvtIcc11__mbstate_tE16do_always_noconvEv", {cvt});
                const uint32_t noconv = probe.cpu().r[0];
                const uint32_t slot7 = at(at(cvt) + 28);
                // A numpunct of the guest's own, installed the way
                // locale(locale, Facet*) does it.
                lshim("__Znwm", {24});
                const uint32_t np = probe.cpu().r[0];
                lshim("__ZNSt3__18numpunctIcEC2Em", {np, 0});
                memory.write<uint8_t>(np + 8, ',');
                const uint32_t loc = cb + 0x600, cloc2 = cb + 0x604;
                lshim("__ZNSt3__16locale2id5__getEv", {table("__ZNSt3__18numpunctIcE2idE")});
                const uint32_t np_idx = probe.cpu().r[0];
                lshim("__ZNSt3__16locale14__install_ctorERKS0_PNS0_5facetEl",
                      {loc, cclassic, np, np_idx});
                lshim("__ZNKSt3__16locale9use_facetERNS0_2idE",
                      {loc, table("__ZNSt3__18numpunctIcE2idE")});
                const bool same = probe.cpu().r[0] == np;
                lshim("__ZNKSt3__18numpunctIcE16do_decimal_pointEv", {np});
                const char dp = (char)probe.cpu().r[0];
                lshim("__ZNKSt3__16localeeqERKS0_", {loc, cclassic});
                const uint32_t eq = probe.cpu().r[0];
                const uint32_t name = cb + 0x610;
                lshim("__ZNKSt3__16locale4nameEv", {name, loc});
                lshim("__ZNSt3__16localeC1ERKS0_", {cloc2, loc});
                printf("  libc++ locale: codecvt<char> %s, noconv %u, slot 7 is %s; installed numpunct "
                       "found %s, decimal '%c', == classic %u, name \"%c\", facet owners %d\n",
                       has_cvt ? "present" : "absent", noconv,
                       slot7 == loader.trapForSymbol("__ZNKSt3__17codecvtIcc11__mbstate_tE16do_always_noconvEv")
                           ? "do_always_noconv" : "something else",
                       same ? "yes" : "no", dp, eq, (char)(memory.read<uint8_t>(name) >> 1 == 1 ? memory.read<uint8_t>(name + 1) : '?'),
                       (int32_t)at(np + 4));
                lshim("__ZNSt3__16localeD1Ev", {cloc2});
                lshim("__ZNSt3__16localeD1Ev", {loc});

                // ctype<char>'s mask table, read the way libc++'s inlined is()
                // reads it: the word at +8, then four bytes per character.
                lshim("__ZNKSt3__16locale9use_facetERNS0_2idE",
                      {cclassic, table("__ZNSt3__15ctypeIcE2idE")});
                {
                    const uint32_t ct = probe.cpu().r[0];
                    const uint32_t tab = ct ? at(ct + 8) : 0;
                    auto mask = [&](char c) { return tab ? at(tab + 4 * (uint8_t)c) : 0u; };
                    printf("  libc++ ctype<char> table: %s, ' ' space %d, '[' punct %d, 'a' alpha %d\n",
                           tab ? "present" : "null", (mask(' ') & 0x4000) != 0,
                           (mask('[') & 0x2000) != 0, (mask('a') & 0x100) != 0);
                }

                // num_put and num_get, called through their facets the way an
                // inlined operator does: the streambuf iterator by value.
                lshim("__ZNKSt3__16locale9use_facetERNS0_2idE",
                      {cclassic, table("__ZNSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE")});
                const uint32_t nput = probe.cpu().r[0];
                memory.write<uint32_t>(csb + 24, cput);
                memory.write<uint32_t>(cos + 4 + 4, 0x1002 | 0x8 | 0x200);  // hex, showbase
                memory.write<uint32_t>(cos + 4 + 12, 0);
                {
                    unsigned i = 0;
                    for (uint32_t w : {nput, csb, cos + 4, (uint32_t)' '}) probe.cpu().r[i++] = w;
                    memory.write<uint32_t>(probe.cpu().sp(), 255);
                    std::string serr;
                    lc.call("__ZNKSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_putES4_RNS_8ios_baseEcl",
                            probe, bridge, &serr);
                }
                printf("  num_put<char>::do_put(255) under hex|showbase: \"%.*s\"\n",
                       (int)(at(csb + 24) - cput), (const char*)memory.host(cput));
                lshim("__ZNKSt3__16locale9use_facetERNS0_2idE",
                      {cclassic, table("__ZNSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE")});
                const uint32_t nget = probe.cpu().r[0];
                const char* num_text = "0x1fz";
                memcpy(memory.host(cget), num_text, 5);
                memory.write<uint32_t>(csb + 12, cget);
                memory.write<uint32_t>(csb + 16, cget + 5);
                memory.write<uint32_t>(cos + 4 + 4, 0x1000);  // basefield 0: the prefix decides
                const uint32_t err_cell = cb + 0x700, val_cell = cb + 0x704;
                memory.write<uint32_t>(err_cell, 0);
                {
                    unsigned i = 0;
                    for (uint32_t w : {nget, csb, 0u, cos + 4}) probe.cpu().r[i++] = w;
                    memory.write<uint32_t>(probe.cpu().sp(), err_cell);
                    memory.write<uint32_t>(probe.cpu().sp() + 4, val_cell);
                    std::string serr;
                    lc.call("__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRl",
                            probe, bridge, &serr);
                }
                printf("  num_get<char>::do_get(\"0x1fz\") = %d, err %u, left at '%c'\n",
                       (int32_t)at(val_cell), at(err_cell), memory.read<uint8_t>(at(csb + 12)));

                // std::cout, laid out the way the data bind lays it out.
                const uint32_t cout_cell = cb + 0x800;
                lc.layOutLibcxxStandardStream(cout_cell, 0, loader, bridge);
                lshim("__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEi", {cout_cell, 2026});
                memcpy(memory.host(cb + 0x900), " from libc++'s cout", 20);
                lshim("__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE5writeEPKci",
                      {cout_cell, cb + 0x900, 19});
                lshim("__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE3putEc", {cout_cell, '\n'});

                // <system_error>, <future> and <regex>'s pieces.
                auto lwhat = [&](uint32_t exc) -> std::string {
                    const uint32_t text = at(exc + 4);
                    return text ? std::string((const char*)memory.host(text)) : "<none>";
                };
                const uint32_t se = cb + 0xa00, fe = cb + 0xa20, re_e = cb + 0xa40;
                memcpy(memory.host(cb + 0xa80), "open", 5);
                lshim("__ZNSt3__115system_categoryEv", {});
                const uint32_t syscat = probe.cpu().r[0];
                lshim("__ZNSt3__112system_errorC1EiRKNS_14error_categoryEPKc", {se, 2, syscat, cb + 0xa80});
                lshim("__ZNSt3__115future_categoryEv", {});
                lshim("__ZNSt3__112future_errorC1ENS_10error_codeE", {fe, 2, probe.cpu().r[0]});
                lshim("__ZNSt3__111regex_errorC1ENS_15regex_constants10error_typeE", {re_e, 6});
                printf("  system_error: \"%s\", value %u\n", lwhat(se).c_str(), at(se + 8));
                printf("  future_error: \"%s\"\n", lwhat(fe).c_str());
                printf("  regex_error: \"%s\"\n", lwhat(re_e).c_str());
                lshim("__ZNSt3__112system_errorD1Ev", {se});
                memcpy(memory.host(cb + 0xa90), "digit", 6);
                lshim("__ZNSt3__115__get_classnameEPKcb", {cb + 0xa90, 0});
                const uint32_t cls = probe.cpu().r[0];
                memcpy(memory.host(cb + 0xaa0), "space", 6);
                const uint32_t coll = cb + 0xab0;
                lshim("__ZNSt3__120__get_collation_nameEPKc", {coll, cb + 0xaa0});
                // A __state over "a\n", and a node whose next is 0x1234.
                const uint32_t st = cb + 0xb00, node = cb + 0xb80, subject = cb + 0xbc0;
                memcpy(memory.host(subject), "a\n", 2);
                memory.write<uint32_t>(node + 4, 0x1234);
                memory.write<uint32_t>(st + 8, subject);
                memory.write<uint32_t>(st + 12, subject + 2);
                lshim("__ZNKSt3__123__match_any_but_newlineIcE6__execERNS_7__stateIcEE", {node, st});
                const int32_t first_do = (int32_t)at(st);
                const uint32_t first_node = at(st + 40);
                lshim("__ZNKSt3__123__match_any_but_newlineIcE6__execERNS_7__stateIcEE", {node, st});
                printf("  regex: classname(digit) %#x, collation(space) \"%c\", "
                       "any-but-newline: %d next %#x, then %d\n",
                       cls, memory.read<uint8_t>(coll + 1), first_do, first_node, (int32_t)at(st));
                const uint32_t pcell = cb + 0xc00, scell = cb + 0xc04;
                memory.write<uint32_t>(pcell, 0x1003);
                memory.write<uint32_t>(scell, 64);
                lshim("__ZNSt3__15alignEmmRPvRm", {16, 8, pcell, scell});
                printf("  align(16, 8) from 0x1003 in 64: %#x, space %u\n", probe.cpu().r[0], at(scell));

                // A wide insertion into a wide streambuf's put area.
                const uint32_t wos = cb + 0xd00, wsb = cb + 0xe00, wput = cb + 0xe80;
                memory.write<uint32_t>(wos, table("__ZTVNSt3__113basic_ostreamIwNS_11char_traitsIwEEEE") + 12);
                memory.write<uint32_t>(wos + 4,
                                    table("__ZTVNSt3__113basic_ostreamIwNS_11char_traitsIwEEEE") + 32);
                lshim("__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEEC2Ev", {wsb});
                memory.write<uint32_t>(wsb + 24, wput);
                memory.write<uint32_t>(wsb + 28, wput + 64);
                lshim("__ZNSt3__18ios_base4initEPv", {wos + 4, wsb});
                memory.write<uint32_t>(wos + 4 + 76, ' ');
                lshim("__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEi", {wos, (uint32_t)-7});
                std::string wtext;
                for (uint32_t p = wput; p < at(wsb + 24); p += 4) wtext.push_back((char)at(p));
                printf("  wostream << -7: \"%s\" (%u bytes)\n", wtext.c_str(), at(wsb + 24) - wput);
                // And a bool after it, as a digit and then under boolalpha.
                const uint32_t bmark = at(wsb + 24);
                lshim("__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEb", {wos, 1});
                memory.write<uint32_t>(wos + 4 + 4, at(wos + 4 + 4) | 0x1);  // boolalpha
                lshim("__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEb", {wos, 0});
                std::string btext;
                for (uint32_t p = bmark; p < at(wsb + 24); p += 4) btext.push_back((char)at(p));
                printf("  wostream << true, boolalpha << false: \"%s\"\n", btext.c_str());

                // And numbers out of a wide istream: a float, an int, and a
                // word that is no number, which sets failbit. Laid out with
                // the narrow istream's table, which puts basic_ios at +8 as the
                // wide one does; what is read is four bytes a character.
                const uint32_t wis = cb + 0xf00, wsb2 = cb + 0x1000, wget = cb + 0x1080;
                const uint32_t wvt = table("__ZTVNSt3__113basic_istreamIcNS_11char_traitsIcEEEE");
                memory.write<uint32_t>(wis, wvt + 12);
                memory.write<uint32_t>(wis + 8, wvt + 32);
                lshim("__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEEC2Ev", {wsb2});
                const char* wsrc = "  2.5 -7 x";
                const uint32_t wn = (uint32_t)strlen(wsrc);
                for (uint32_t k = 0; k < wn; ++k) memory.write<uint32_t>(wget + 4 * k, (uint8_t)wsrc[k]);
                memory.write<uint32_t>(wsb2 + 8, wget);
                memory.write<uint32_t>(wsb2 + 12, wget);
                memory.write<uint32_t>(wsb2 + 16, wget + 4 * wn);
                lshim("__ZNSt3__18ios_base4initEPv", {wis + 8, wsb2});
                const uint32_t wv = cb + 0x1100;
                lshim("__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERf", {wis, wv});
                float wf;
                memcpy(&wf, memory.host(wv), 4);
                lshim("__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERi", {wis, wv});
                const int32_t wi = (int32_t)at(wv);
                const uint32_t state_before = at(wis + 8 + 16);
                lshim("__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERi", {wis, wv});
                printf("  wistream >> float, int, int: %g %d, state %u then %u\n", wf, wi,
                       state_before, at(wis + 8 + 16));
                // And a character at a time from where the failed number left
                // it: the word, then the end.
                lshim("__ZNSt3__18ios_base5clearEj", {wis + 8, 0});
                lshim("__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEE4peekEv", {wis});
                const uint32_t wpeek = probe.cpu().r[0];
                lshim("__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEE3getEv", {wis});
                const uint32_t wgot = probe.cpu().r[0];
                lshim("__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEE3getEv", {wis});
                printf("  wistream peek, get, get: %#x %#x %d, state %u\n", wpeek, wgot,
                       (int32_t)probe.cpu().r[0], at(wis + 8 + 16));
            }
            // A string copied out of a member of a null object: the guest read
            // `this` from the null page, whose words are the poison 0xdead0000,
            // and passed the member's address beside it -- reserved, unmapped
            // memory. Refused as a representation that is not mapped, rather
            // than read and faulted on outside the guest.
            {
                const uint32_t dst = scratch + 0x1F00;
                const bool answered = shim("__ZNSsC1ERKSs", {dst, 0xDEAD0010u});
                printf("  a std::string copied from a null object's member: %s\n",
                       answered ? "answered" : "refused");
            }
            // An ifstream closed the way an inlined destructor closes one: its
            // filebuf's close(), eight bytes in, and nothing of the stream's
            // own. stdio hands the freed FILE to the next fopen anywhere in
            // the process, and the session's end must leave that one open --
            // its descriptor can be one a system library guards. Last,
            // because the sweep closes everything.
            {
                // The file the round trip used was removed above; made again,
                // and its name put back where the probes since have written.
                if (FILE* w = ::fopen(path.c_str(), "w")) ::fclose(w);
                memcpy(memory.host(gpath), path.c_str(), path.size() + 1);
                shim("__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode",
                     {ifs, gpath, 0x08});
                shim("__ZNSt13basic_filebufIcSt11char_traitsIcEE5closeEv", {ifs + 8});
                const bool closed_one = probe.cpu().r[0] == ifs + 8;
                // Another file, so that nothing but the stale FILE can name
                // it, opened sixteen times: stdio takes the first free slot,
                // and any left free earlier in the probe come first.
                const std::string other = path + ".host";
                if (FILE* w = ::fopen(other.c_str(), "w")) ::fclose(w);
                FILE* host[16] = {};
                int fds[16];
                for (int k = 0; k < 16; ++k) {
                    host[k] = ::fopen(other.c_str(), "r");
                    fds[k] = host[k] ? ::fileno(host[k]) : -1;
                }
                bridge.libc().closeOpenFiles();
                int still = 0;
                for (int k = 0; k < 16; ++k) {
                    if (fds[k] >= 0 && ::fcntl(fds[k], F_GETFD) != -1) {
                        ++still;
                        ::fclose(host[k]);
                    }
                }
                printf("  FILEs fopened after a stream's filebuf closed that survive the sweep: %d of 16"
                       " (the filebuf closed %s)\n",
                       still, closed_one ? "its file" : "nothing");
                ::unlink(other.c_str());
                ::remove(path.c_str());
            }
            return 0;
        }

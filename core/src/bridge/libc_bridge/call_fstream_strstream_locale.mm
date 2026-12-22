// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: libstdc++'s file streams, strstream, and the locale's facets.
    if (sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE7seekoffExSt12_Ios_SeekdirSt13_Ios_Openmode" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE7seekposESt4fposI11__mbstate_tESt13_Ios_Openmode") {
        const bool by_offset = sym.find("7seekoff") != std::string_view::npos;
        const uint32_t out = a.next(), self = a.next();
        const int64_t off = static_cast<int64_t>(a.next64());
        const uint32_t dir = by_offset ? a.next() : 0;
        CxxStreamBuf* st = streamFileOf(self);
        int64_t at = -1;
        if (st && st->file &&
            ::fseek(st->file, static_cast<long>(off),
                    dir == 1 ? SEEK_CUR : dir == 2 ? SEEK_END : SEEK_SET) == 0)
            at = ::ftell(st->file);
        if (errnoWatchOn() && filebuf_reports_ < kStreamReports) {
            ++filebuf_reports_;
            NSLog(@"ios32: filebuf::%s(%lld, %u) on %#x -> %lld%s",
                  by_offset ? "seekoff" : "seekpos", (long long)off, dir, self,
                  (long long)at, st && st->file ? "" : " (no file)");
        }
        if (out) {
            if (!range(out, 24)) return bail("std::filebuf::seekoff");
            memset(memory.host(out), 0, 24);
            memory.write<uint32_t>(out, static_cast<uint32_t>(at));
            memory.write<uint32_t>(out + 4, static_cast<uint32_t>(static_cast<uint64_t>(at) >> 32));
        }
        ret32(cpu, out);
        return true;
    }
    // basic_fstream: the shadow the other two file streams have, and where
    // there is room for it the layout a guest reads inline. One built with gcc
    // 4.2 against the iOS 4.2 SDK keeps its stream in a 664-byte frame slot and
    // reads _M_streambuf_state at +548 -- basic_ios at 528, behind the
    // istream's vptr and gcount, the ostream's vptr at 8 and a filebuf at 12.
    // It reads it there twice: `!stream` straight after the constructor, and
    // `while (!(state & eofbit))` around its reads. With basic_ios at `this`
    // neither word was ever written: a missing file passed for open, and a read
    // loop never saw its end.
    //
    // Where the object is smaller than that -- nothing measured one, but a
    // guest is free to construct into whatever it likes -- it is laid out the
    // old way, basic_ios at `this` and a table that says so.
    if (sym == "__ZNKSt13basic_fstreamIcSt11char_traitsIcEE7is_openEv" ||
        sym == "__ZNSt13basic_fstreamIcSt11char_traitsIcEE7is_openEv") {
        const uint32_t self = a.next();
        auto it = cxx_bufs_.find(self);
        ret32(cpu, it != cxx_bufs_.end() && it->second.file);
        return true;
    }
    // open() is the constructor's work again on a stream that already exists,
    // as ifstream's and ofstream's are: whatever it had open is closed first.
    // A guest makes its fstream with the default constructor and opens it
    // afterwards, and with no answer here its launch stopped on the import.
    // The base-object form, with the VTT second, is what a guest calls when
    // it inlined the rest of the complete constructor: it builds the virtual
    // base itself first, and stores the stream's final vptrs over the ones
    // this writes as soon as it returns -- so the VTT is not needed, and the
    // open() that follows writes this side's tables back.
    if (sym == "__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode" ||
        sym == "__ZNSt13basic_fstreamIcSt11char_traitsIcEEC1Ev" ||
        sym == "__ZNSt13basic_fstreamIcSt11char_traitsIcEEC2Ev" ||
        sym == "__ZNSt13basic_fstreamIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode") {
        const bool opens = sym.find("EPKc") != std::string_view::npos;
        const uint32_t self = a.next();
        const std::string path = opens ? gstr(a.next()) : std::string();
        const uint32_t mode = opens ? a.next() : (kModeIn | kModeOut);
        if (sym.find("4openEPKc") != std::string_view::npos) {
            auto was = cxx_bufs_.find(self);
            if (was != cxx_bufs_.end() && was->second.file) {
                ::fclose(was->second.file);
                was->second.file = nullptr;
            }
        }
        if (!range(self, kIosSize)) return bail("std::fstream::fstream");
        const bool gcc = fileStreamLayout(objc) == 1;
        const uint32_t fbuf = gcc ? 12 : 16;
        const uint32_t fios = gcc ? 528 : 536;
        const bool laid_out =
            memory.regionEnd(self) >= static_cast<uint64_t>(self) + fios + kIosSize;
        // Two tables: [2] says basic_ios is at `this`, [3] is the laid-out
        // stream's, whose ostream half at +8 has a table of its own -- the
        // ostream shims are handed that address, and find basic_ios through
        // it, 520 further on.
        const Loader& img = interpreter.loaderRef();
        const uint32_t d1 = img.trapForSymbol("__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev");
        const uint32_t d0 = img.trapForSymbol("__ZNSt13basic_fstreamIcSt11char_traitsIcEED0Ev");
        uint32_t& table = stream_vtable_[(laid_out ? 3 : 2) + (gcc ? 4 : 0)];
        if (!table) {
            if (const uint32_t block = heap_.alloc(40)) {
                memset(memory.host(block), 0, 40);
                table = block + 12;
                memory.write<uint32_t>(table, d1);
                memory.write<uint32_t>(table + 4, d0);
                if (laid_out) {
                    memory.write<uint32_t>(block, fios);
                    memory.write<uint32_t>(block + 20, fios - kFstreamOstream);
                    memory.write<uint32_t>(block + 24, static_cast<uint32_t>(-static_cast<int32_t>(kFstreamOstream)));
                    memory.write<uint32_t>(block + 32, d1);
                    memory.write<uint32_t>(block + 36, d0);
                }
            }
        }
        memory.write<uint32_t>(self, table);
        const bool in = (mode & kModeIn) != 0, out = (mode & kModeOut) != 0;
        const bool trunc = (mode & kModeTrunc) != 0, app = (mode & kModeApp) != 0;
        std::string fm = app ? "a" : (in && out) ? (trunc ? "w+" : "r+") : out ? "w" : "r";
        if (mode & kModeBinary) fm += "b";
        FILE* fp = path.empty() ? nullptr : ::fopen(path.c_str(), fm.c_str());
        if (fp && (mode & kModeAte)) ::fseek(fp, 0, SEEK_END);  // as the other two
        if (opens && fopen_reports_ < 40) {
            ++fopen_reports_;
            NSLog(@"ios32: fstream::open(\"%s\", %s) -> %s", path.c_str(), fm.c_str(),
                  fp ? "ok" : "FAILED");
        }
        watchStream(path, fm.c_str(), fp != nullptr);
        streams_[self] = fp;
        CxxStreamBuf& st = cxx_bufs_[self];
        st = CxxStreamBuf{};
        st.mode = mode;
        st.file = fp;
        st.is_file = true;
        uint32_t ios = self;
        if (laid_out) {
            ios = self + fios;
            memory.write<uint32_t>(self + kIsGcount, 0);
            if (table) memory.write<uint32_t>(self + kFstreamOstream, table + 20);
            // The filebuf as the ifstream's is: zero, with the filebuf table,
            // whose virtuals find the record behind it; and its __basic_file
            // word non-zero while the file is open.
            memset(memory.host(self + fbuf), 0, fios - fbuf);
            const uint32_t fvt = iostreamTable("__ZTVSt13basic_filebufIcSt11char_traitsIcEE",
                                               img, objc);
            if (fvt) memory.write<uint32_t>(self + fbuf, fvt + 8);
            memory.write<uint32_t>(self + fbuf + kFileBufBasicFile, fp ? 1u : 0u);
            memory.write<uint32_t>(ios + kIosStreambuf, self + fbuf);
        }
        cxx_ios_buf_[ios] = self;
        memory.write<uint32_t>(ios + kIosState, (fp || !opens) ? 0u : kFailBit);
        memory.write<uint32_t>(ios + kIosWidth, 0);
        memory.write<uint32_t>(ios + kIosFlags, kFmtSkipws | kFmtDec);
        memory.write<uint32_t>(ios + kIosPrecision, 6);
        memory.write<uint8_t>(ios + kIosFillInit, 0);
        // And the two words basic_ios::init zeroes that the sentries and clear()
        // act on. The object is the guest's own stack or heap, so left alone
        // they hold whatever the last frame there left. A guest's font loader
        // can build its fstream where a method of its XML reader had just
        // saved `this`, so _M_tie was that reader: getline's sentry "flushed"
        // it, found no buffer, and set badbit in it -- an OR of 1 into the
        // reader's current node pointer, which the next lookup followed into
        // unmapped memory.
        memory.write<uint32_t>(ios + 16, 0);   // _M_exception
        memory.write<uint32_t>(ios + 112, 0);  // _M_tie
        // And the locale, for the complete constructor alone -- the base one
        // is handed a basic_ios its caller made, and open() a stream that has
        // one. As far in as a 664-byte fstream reaches, and no further: the
        // guests clang built that were measured keep theirs in exactly that,
        // filebuf at 12, where this session has basic_ios eight bytes later
        // and the two words past +128 are the caller's next variable. See
        // seatIosLocale.
        if (laid_out && sym.find("EEC1E") != std::string_view::npos)
            seatIosLocale(interpreter, objc, err, ios, kFstreamLeast - fios);
        return true;
    }
    if (sym == "__ZNSt13basic_fstreamIcSt11char_traitsIcEE5closeEv" ||
        sym == "__ZNSt13basic_fstreamIcSt11char_traitsIcEED1Ev" ||
        sym == "__ZNSt13basic_fstreamIcSt11char_traitsIcEED2Ev" ||
        sym == "__ZNSt13basic_fstreamIcSt11char_traitsIcEED0Ev") {
        const bool closing = sym.find("5closeEv") != std::string_view::npos;
        uint32_t self = a.next();
        // A destructor reached through the ostream half's table arrives on
        // that half.
        if (!cxx_bufs_.count(self) && self >= kFstreamOstream &&
            cxx_bufs_.count(self - kFstreamOstream) &&
            cxx_bufs_[self - kFstreamOstream].is_file)
            self -= kFstreamOstream;
        const uint32_t ios = iosOf(self);
        auto it = cxx_bufs_.find(self);
        const bool known = it != cxx_bufs_.end();
        if (known) {
            if (it->second.file) ::fclose(it->second.file);
            it->second.file = nullptr;
            if (!closing) cxx_bufs_.erase(it);
        }
        auto sh = streams_.find(self);
        if (sh != streams_.end()) sh->second = nullptr;
        if (ios != self && ios > self + kFstreamOstream + 4)
            memory.write<uint32_t>(self + (ios - self == 528 ? 12 : 16) + kFileBufBasicFile, 0);
        if (!closing) {
            streams_.erase(self);
            cxx_ios_buf_.erase(self);
            cxx_ios_buf_.erase(ios);
        }
        if (closing && !known) setState(ios, kFailBit);
        return true;
    }

    // ---- <strstream>: a buffer that is the guest's own array, or one this
    // side grows
    //
    // The ostrstream over a caller's array and the default strstream are the
    // two the corpus builds. Both keep their characters where the guest can
    // read them, which is what str() hands back, so neither has a record: the
    // strstreambuf's six pointers are real and its virtuals below are
    // <strstream.cc>'s.
    auto makeStrstream = [&](uint32_t self, bool io, uint32_t get, uint32_t n,
                             uint32_t put) -> bool {
        const uint32_t sb = self + (io ? 12 : 4);
        const uint32_t vb = (io ? 12 : 4) + kSsbSize;
        if (!range(self, vb + kIosSize)) return bail("std::strstream::strstream");
        memset(memory.host(self), 0, vb + kIosSize);
        const uint32_t vt = iostreamTable(io ? "__ZTVSt9strstream" : "__ZTVSt10ostrstream",
                                          interpreter.loaderRef(), objc);
        const uint32_t sbvt = iostreamTable("__ZTVSt12strstreambuf", interpreter.loaderRef(), objc);
        if (!vt || !sbvt) {
            if (err) *err = "out of guest heap building a strstream vtable";
            return false;
        }
        memory.write<uint32_t>(self, vt + 12);
        if (io) memory.write<uint32_t>(self + 8, vt + 32);
        memory.write<uint32_t>(self + vb, vt + (io ? 52 : 32));
        memory.write<uint32_t>(sb, sbvt + 8);
        if (get) {
            // _M_setup: a get area over the array and a put area from `put`,
            // n characters long -- or up to the terminator for n == 0, and
            // unbounded for a negative n.
            const uint32_t len = static_cast<int32_t>(n) > 0 ? n
                               : n == 0 ? static_cast<uint32_t>(guestText(memory, get, 1u << 20).size())
                                        : 0x7FFFFFFFu;
            if (put) {
                memory.write<uint32_t>(sb + kSbEback, get);
                memory.write<uint32_t>(sb + kSbGptr, get);
                memory.write<uint32_t>(sb + kSbEgptr, put);
                memory.write<uint32_t>(sb + kSbPbase, put);
                memory.write<uint32_t>(sb + kSbPptr, put);
                memory.write<uint32_t>(sb + kSbEpptr, put + len - (put - get));
            } else {
                memory.write<uint32_t>(sb + kSbEback, get);
                memory.write<uint32_t>(sb + kSbGptr, get);
                memory.write<uint32_t>(sb + kSbEgptr, get + len);
            }
        } else {
            memory.write<uint8_t>(sb + kSsbDynamic, 1);
        }
        return initIos(self + vb, sb);
    };
    if (sym == "__ZNSt10ostrstreamC1EPciSt13_Ios_Openmode" ||
        sym == "__ZNSt10ostrstreamC2EPciSt13_Ios_Openmode") {
        const uint32_t self = a.next(), s = a.next(), n = a.next(), mode = a.next();
        const uint32_t put = (mode & kModeApp)
                                 ? s + static_cast<uint32_t>(guestText(memory, s, 1u << 20).size())
                                 : s;
        return makeStrstream(self, false, s, n, put);
    }
    if (sym == "__ZNSt9strstreamC1Ev") return makeStrstream(a.next(), true, 0, 0, 0);
    // And the default ostrstream, which grows a buffer of this side's as the
    // default strstream does: a guest formats its log lines into one and asks
    // str() for them. Its base-object form is handed the VTT second, and the
    // vptrs written here are the complete object's either way.
    if (sym == "__ZNSt10ostrstreamC1Ev" || sym == "__ZNSt10ostrstreamC2Ev")
        return makeStrstream(a.next(), false, 0, 0, 0);
    // istrstream: an istream over the caller's characters, which stay where
    // they are -- up to the terminator, or n of them. A guest reads its scripts
    // through one.
    if (sym == "__ZNSt10istrstreamC1EPKc" || sym == "__ZNSt10istrstreamC2EPKc" ||
        sym == "__ZNSt10istrstreamC1EPc" || sym == "__ZNSt10istrstreamC2EPc" ||
        sym == "__ZNSt10istrstreamC1EPKci" || sym == "__ZNSt10istrstreamC2EPKci" ||
        sym == "__ZNSt10istrstreamC1EPci" || sym == "__ZNSt10istrstreamC2EPci") {
        const bool base_object = sym.find("C2E") != std::string_view::npos;
        const uint32_t self = a.next();
        if (base_object) a.next();  // the VTT; the derived class writes its vptrs after
        const uint32_t s = a.next();
        const bool counted = sym.str().back() == 'i';
        const int32_t n = counted ? static_cast<int32_t>(a.next()) : 0;
        const uint32_t sb = self + 8, vb = 8 + kSsbSize;
        if (!range(self, vb + kIosSize)) return bail("std::istrstream::istrstream");
        memset(memory.host(self), 0, vb + kIosSize);
        const uint32_t vt = iostreamTable("__ZTVSt10istrstream", interpreter.loaderRef(), objc);
        const uint32_t sbvt = iostreamTable("__ZTVSt12strstreambuf", interpreter.loaderRef(), objc);
        if (!vt || !sbvt) {
            if (err) *err = "out of guest heap building an istrstream vtable";
            return false;
        }
        memory.write<uint32_t>(self, vt + 12);
        memory.write<uint32_t>(self + vb, vt + 32);
        memory.write<uint32_t>(sb, sbvt + 8);
        memory.write<uint8_t>(sb + kSsbConstant, 1);
        const uint32_t len = n > 0 ? static_cast<uint32_t>(n)
                           : n == 0 ? static_cast<uint32_t>(guestText(memory, s, 1u << 20).size())
                                    : 0x7FFFFFFFu;
        memory.write<uint32_t>(sb + kSbEback, s);
        memory.write<uint32_t>(sb + kSbGptr, s);
        memory.write<uint32_t>(sb + kSbEgptr, s + len);
        return initIos(self + vb, sb);
    }
    if (sym == "__ZNSt10istrstreamD0Ev" || sym == "__ZNSt10istrstreamD1Ev" ||
        sym == "__ZNSt10istrstreamD2Ev" || sym == "__ZTv0_n12_NSt10istrstreamD0Ev" ||
        sym == "__ZTv0_n12_NSt10istrstreamD1Ev") {
        uint32_t self = a.next();
        if (sym.compare(0, 6, "__ZTv0") == 0) self += static_cast<uint32_t>(vbaseOf(self));
        cxx_ios_buf_.erase(self + 8 + kSsbSize);
        if (sym.compare(sym.size() - 4, 4, "D0Ev") == 0) heap_.free(self);
        return true;
    }
    if (sym == "__ZNSt10istrstream3strEv") {
        ret32(cpu, sbWord(a.next() + 8, kSbEback));
        return true;
    }
    auto dropStrstream = [&](uint32_t self, bool io) {
        const uint32_t sb = self + (io ? 12 : 4);
        if (memory.regionEnd(sb) < static_cast<uint64_t>(sb) + kSsbSize) return;
        if (memory.read<uint8_t>(sb + kSsbDynamic) && !memory.read<uint8_t>(sb + kSsbFrozen)) {
            if (const uint32_t buf = memory.read<uint32_t>(sb + kSbEback)) heap_.free(buf);
            else if (const uint32_t pbuf = memory.read<uint32_t>(sb + kSbPbase)) heap_.free(pbuf);
        }
        cxx_ios_buf_.erase(self + (io ? 12 : 4) + kSsbSize);
    };
    if (sym == "__ZNSt10ostrstreamD1Ev" || sym == "__ZNSt10ostrstreamD2Ev" ||
        sym == "__ZNSt10ostrstreamD0Ev" || sym == "__ZNSt9strstreamD1Ev" ||
        sym == "__ZTv0_n12_NSt10ostrstreamD0Ev" || sym == "__ZTv0_n12_NSt10ostrstreamD1Ev") {
        const bool io = sym.find("9strstream") != std::string_view::npos;
        uint32_t self = a.next();
        if (sym.compare(0, 6, "__ZTv0") == 0) self += static_cast<uint32_t>(vbaseOf(self));
        dropStrstream(self, io);
        if (sym.compare(sym.size() - 4, 4, "D0Ev") == 0) heap_.free(self);
        return true;
    }
    if (sym == "__ZNKSt10ostrstream6pcountEv" || sym == "__ZNKSt9strstream6pcountEv") {
        const bool io = sym.find("9strstream") != std::string_view::npos;
        const uint32_t sb = a.next() + (io ? 12 : 4);
        ret32(cpu, sbWord(sb, kSbPptr) - sbWord(sb, kSbPbase));
        return true;
    }
    if (sym == "__ZNSt9strstream3strEv" || sym == "__ZNSt10ostrstream3strEv") {
        // freeze, and the characters where they are -- which for a dynamic
        // buffer this side grew is that buffer. The ostrstream's buffer is
        // four bytes in rather than twelve: it has one vptr in front of it.
        const uint32_t sb = a.next() + (sym[6] == '9' ? 12 : 4);
        if (memory.regionEnd(sb) >= static_cast<uint64_t>(sb) + kSsbSize)
            memory.write<uint8_t>(sb + kSsbFrozen, 1);
        const uint32_t base = sbWord(sb, kSbPbase) ? sbWord(sb, kSbPbase) : sbWord(sb, kSbEback);
        ret32(cpu, base);
        return true;
    }
    if (sym == "__ZNSt12strstreambuf8overflowEi" || sym == "__ZNSt12strstreambuf9underflowEv" ||
        sym == "__ZNSt12strstreambuf9pbackfailEi" || sym == "__ZNSt12strstreambuf6setbufEPci") {
        const uint32_t self = a.next();
        uint32_t r = kEof;
        if (!ssbVirtual(self, sym.find("8overflow") != std::string_view::npos ? kSlotOverflow
                              : sym.find("9underflow") != std::string_view::npos ? kSlotUnderflow
                              : sym.find("9pbackfail") != std::string_view::npos ? 11u
                                                                                 : 3u,
                        sym.find("9underflow") != std::string_view::npos ? 0u : a.next(), &r))
            return false;
        ret32(cpu, r);
        return true;
    }
    if (sym == "__ZNSt12strstreambufD1Ev" || sym == "__ZNSt12strstreambufD0Ev") {
        const uint32_t self = a.next();
        if (memory.regionEnd(self) >= static_cast<uint64_t>(self) + kSsbSize &&
            memory.read<uint8_t>(self + kSsbDynamic) && !memory.read<uint8_t>(self + kSsbFrozen)) {
            if (const uint32_t buf = memory.read<uint32_t>(self + kSbPbase)) heap_.free(buf);
        }
        if (sym == "__ZNSt12strstreambufD0Ev") heap_.free(self);
        return true;
    }

    // ---- std::locale and its _Impl
    //
    // See the table builder for why the word can now point at a real _Impl.
    // Zero and the classic _Impl both mean the classic locale; everything
    // here reads either.
    if (sym == "__ZNSt6locale7classicEv") {
        ret32(cpu, gnuClassicLocale());
        return true;
    }
    if (sym == "__ZNSt6localeC1ERKS_" || sym == "__ZNSt6localeC2ERKS_") {
        const uint32_t self = a.next(), from = a.next();
        const uint32_t impl = from && memory.regionEnd(from) >= static_cast<uint64_t>(from) + 4
                                  ? memory.read<uint32_t>(from)
                                  : 0;
        gnuLocaleRef(impl, +1);
        if (self && memory.regionEnd(self) >= static_cast<uint64_t>(self) + 4)
            memory.write<uint32_t>(self, impl);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt6localeaSERKS_") {
        const uint32_t self = a.next(), from = a.next();
        const uint32_t impl = from && memory.regionEnd(from) >= static_cast<uint64_t>(from) + 4
                                  ? memory.read<uint32_t>(from)
                                  : 0;
        if (!range(self, 4)) return bail("std::locale::operator=");
        const uint32_t was = memory.read<uint32_t>(self);
        gnuLocaleRef(impl, +1);
        memory.write<uint32_t>(self, impl);
        if (!gnuLocaleRef(was, -1)) return false;
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNKSt6localeeqERKS_") {
        const uint32_t self = a.next(), other = a.next();
        const uint32_t classic = gnuClassicImpl();
        auto implOf = [&](uint32_t loc) -> uint32_t {
            const uint32_t w = loc && memory.regionEnd(loc) >= static_cast<uint64_t>(loc) + 4
                                   ? memory.read<uint32_t>(loc)
                                   : 0;
            return w ? w : classic;
        };
        const uint32_t x = implOf(self), y = implOf(other);
        bool same = x == y;
        if (!same) {
            // Two _Impls are the same locale when both are named and the
            // names agree; a locale made with a facet installed has had its
            // name taken away, and equals only itself.
            auto name0 = [&](uint32_t impl) -> std::string {
                const uint32_t names = impl ? memory.read<uint32_t>(impl + 16) : 0;
                const uint32_t n0 = names && memory.regionEnd(names) >= static_cast<uint64_t>(names) + 4
                                        ? memory.read<uint32_t>(names)
                                        : 0;
                return n0 ? guestText(memory, n0, 256) : std::string();
            };
            const std::string a0 = name0(x), b0 = name0(y);
            same = !a0.empty() && a0 == b0;
        }
        ret32(cpu, same ? 1 : 0);
        return true;
    }
    if (sym == "__ZNKSt6locale2id5_M_idEv") {
        ret32(cpu, gnuFacetIndex(a.next()));
        return true;
    }
    if (sym == "__ZNSt6locale5_ImplC1ERKS0_m" || sym == "__ZNSt6locale5_ImplC2ERKS0_m") {
        const uint32_t self = a.next(), from = a.next(), refs = a.next();
        if (!gnuImplCopy(self, from ? from : gnuClassicImpl(), refs)) {
            if (err) *err = "out of guest heap copying a locale";
            return false;
        }
        return true;
    }
    if (sym == "__ZNSt6locale5_ImplD1Ev" || sym == "__ZNSt6locale5_ImplD2Ev") {
        return gnuImplDestroy(a.next());
    }
    if (sym == "__ZNSt6locale5_Impl16_M_install_facetEPKNS_2idEPKNS_5facetE") {
        const uint32_t self = a.next(), id = a.next(), f = a.next();
        if (!gnuInstallFacet(self, id, f)) {
            if (err) *err = "out of guest heap installing a facet";
            return false;
        }
        return true;
    }
    // use_facet over the facets this side has, by the slot their id names. A
    // locale that has no facet there is a bad_cast, which is what the
    // template's own check throws.
    //
    // has_facet is the same question with the answer a bool and nothing
    // thrown: whether the locale's _Impl has a facet in that slot.
    const bool has_facet = sym == "__ZSt9has_facetISt5ctypeIcEEbRKSt6locale" ||
                           sym == "__ZSt9has_facetISt5ctypeIwEEbRKSt6locale" ||
                           sym == "__ZSt9has_facetISt8numpunctIcEEbRKSt6locale" ||
                           sym == "__ZSt9has_facetISt8numpunctIwEEbRKSt6locale" ||
                           sym == "__ZSt9has_facetISt7collateIcEEbRKSt6locale" ||
                           sym == "__ZSt9has_facetISt8messagesIcEEbRKSt6locale" ||
                           sym == "__ZSt9has_facetISt7codecvtIwc11__mbstate_tEEbRKSt6locale";
    if (has_facet ||
        sym == "__ZSt9use_facetISt5ctypeIcEERKT_RKSt6locale" ||
        sym == "__ZSt9use_facetISt5ctypeIwEERKT_RKSt6locale" ||
        sym == "__ZSt9use_facetISt8numpunctIcEERKT_RKSt6locale" ||
        sym == "__ZSt9use_facetISt8numpunctIwEERKT_RKSt6locale" ||
        sym == "__ZSt9use_facetISt7collateIcEERKT_RKSt6locale" ||
        sym == "__ZSt9use_facetISt8messagesIcEERKT_RKSt6locale" ||
        sym == "__ZSt9use_facetISt7codecvtIwc11__mbstate_tEERKT_RKSt6locale") {
        const uint32_t loc = a.next();
        const char* id_name = sym.find("5ctypeIcE") != std::string_view::npos
                                  ? "__ZNSt5ctypeIcE2idE"
                              : sym.find("5ctypeIwE") != std::string_view::npos
                                  ? "__ZNSt5ctypeIwE2idE"
                              : sym.find("8numpunctIw") != std::string_view::npos
                                  ? "__ZNSt8numpunctIwE2idE"
                              : sym.find("7collateIc") != std::string_view::npos
                                  ? "__ZNSt7collateIcE2idE"
                              : sym.find("8messagesIc") != std::string_view::npos
                                  ? "__ZNSt8messagesIcE2idE"
                              : sym.find("8numpunct") != std::string_view::npos
                                  ? "__ZNSt8numpunctIcE2idE"
                                  : "__ZNSt7codecvtIwc11__mbstate_tE2idE";
        const uint32_t classic = gnuClassicImpl();
        uint32_t impl = loc && memory.regionEnd(loc) >= static_cast<uint64_t>(loc) + 4
                            ? memory.read<uint32_t>(loc)
                            : 0;
        if (!impl) impl = classic;
        const uint32_t idx =
            gnuFacetIndex(iostreamTable(id_name, interpreter.loaderRef(), objc));
        const uint32_t found = gnuFacetAt(impl, idx);
        if (has_facet) {
            ret32(cpu, found ? 1 : 0);
            return true;
        }
        if (!found) return call(kCxaBadCastName, interpreter, objc, err);
        ret32(cpu, found);
        return true;
    }
    // The three imbues. Each returns the locale it replaced, by value -- so
    // the room is r0 and `this` is r1 -- and the reference the old one held
    // moves into that room rather than being given up.
    auto imbueWord = [&](uint32_t at, uint32_t loc, uint32_t old_out) -> bool {
        const uint32_t impl = loc && memory.regionEnd(loc) >= static_cast<uint64_t>(loc) + 4
                                  ? memory.read<uint32_t>(loc)
                                  : 0;
        if (!range(at, 4)) return bail("std::ios_base::imbue");
        const uint32_t was = memory.read<uint32_t>(at);
        gnuLocaleRef(impl, +1);
        memory.write<uint32_t>(at, impl);
        if (old_out && memory.regionEnd(old_out) >= static_cast<uint64_t>(old_out) + 4)
            memory.write<uint32_t>(old_out, was);
        else if (!gnuLocaleRef(was, -1))
            return false;
        return true;
    };
    if (sym == "__ZNSt8ios_base5imbueERKSt6locale") {
        const uint32_t out = a.next(), self = a.next(), loc = a.next();
        if (!imbueWord(self + kIosLocale, loc, out)) return false;
        ret32(cpu, out);
        return true;
    }
    // What basic_ios::init does first, called on its own by a guest that
    // inlined the rest of init: the formatting state of a new stream, and
    // _M_ios_locale = locale(), which is the classic one here.
    if (sym == "__ZNSt8ios_base7_M_initEv") {
        const uint32_t self = a.next();
        if (!range(self, kIosLocale + 4)) return bail("std::ios_base::_M_init");
        memory.write<uint32_t>(self + kIosPrecision, 6);
        memory.write<uint32_t>(self + kIosWidth, 0);
        memory.write<uint32_t>(self + kIosFlags, kFmtSkipws | kFmtDec);
        const uint32_t classic = gnuClassicImpl();
        const uint32_t was = memory.read<uint32_t>(self + kIosLocale);
        memory.write<uint32_t>(self + kIosLocale, classic);
        return was == classic || gnuLocaleRef(was, -1);
    }
    // Whether the standard streams share stdio's buffers: they write through
    // to it here either way, so this only remembers what it was told and
    // answers what it was before, which is all the guest can see of it.
    if (sym == "__ZNSt8ios_base15sync_with_stdioEb") {
        const bool sync = (a.next() & 0xff) != 0;
        ret32(cpu, cxx_sync_with_stdio_ ? 1u : 0u);
        cxx_sync_with_stdio_ = sync;
        return true;
    }
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE8pubimbueERKSt6locale") {
        const uint32_t out = a.next(), self = a.next(), loc = a.next();
        // The buffer's own imbue first, which a guest streambuf may override.
        uint32_t ignored = 0;
        if (!sbVirtual(self, 2, {loc}, &ignored)) return false;
        if (!imbueWord(self + kSbLocale, loc, out)) return false;
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEE5imbueERKSt6locale") {
        // ios_base::imbue, the cached facets, and the streambuf's pubimbue --
        // whose own old locale is dropped, because only the stream's is
        // returned.
        const uint32_t out = a.next(), self = a.next(), loc = a.next();
        if (!imbueWord(self + kIosLocale, loc, out)) return false;
        const uint32_t classic = gnuClassicImpl();
        uint32_t impl = loc && memory.regionEnd(loc) >= static_cast<uint64_t>(loc) + 4
                            ? memory.read<uint32_t>(loc)
                            : 0;
        if (!impl) impl = classic;
        if (range(self, kIosSize)) {
            memory.write<uint32_t>(self + 124, gnuFacetAt(impl, gnuFacetIndex(iostreamTable(
                                                "__ZNSt5ctypeIcE2idE", interpreter.loaderRef(), objc))));
        }
        uint32_t sb = bufOfIos(self);
        // A file stream this side constructed is tied to its own address,
        // where its record is kept, and that is not its streambuf: the
        // filebuf is a few words in, and basic_ios has its address. Taken as
        // the buffer, the stream gave pubimbue its own vptr to dispatch
        // through and the locale went into the filebuf's _M_out_cur. The
        // address is the one the constructor put the filebuf's vptr at -- 8,
        // 12 or 16 in -- so the locale word 28 behind it is inside the stream
        // whichever layout that was. IOS32_FILEBUF_IMBUE=0 takes the stream's
        // address again.
        if (auto own = cxx_bufs_.find(sb); own != cxx_bufs_.end() && own->second.is_file) {
            static const bool into_filebuf = [] {
                const char* v = getenv("IOS32_FILEBUF_IMBUE");
                return !(v && v[0] == '0');
            }();
            if (into_filebuf) {
                const uint32_t fb = iosWord(self, kIosStreambuf);
                sb = fb > sb && fb - sb <= 16 ? fb : 0;
            }
        }
        if (sb) {
            uint32_t ignored = 0;
            if (!sbVirtual(sb, 2, {loc}, &ignored)) return false;
            if (!imbueWord(sb + kSbLocale, loc, 0)) return false;
        }
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSt6localeC1Ev" || sym == "__ZNSt6localeC2Ev") {
        // The global locale, which is the classic one until something sets it.
        const uint32_t self = a.next();
        if (self && memory.regionEnd(self) >= static_cast<uint64_t>(self) + 4)
            memory.write<uint32_t>(self, gnuClassicImpl());
        return true;
    }
    // A locale by name. The iPhone OS libstdc++ was built with the generic
    // locale model, which knows "C" and "POSIX" and takes "" from an
    // environment that has no LANG -- the classic locale every time -- and
    // throws for any other name. That other name is answered with the classic
    // locale too rather than a throw: it is what a guest that catches the
    // runtime_error falls back to, and one that did not catch it never ran on
    // a device. A guest builds std::locale("C") in a static initialiser, and
    // being refused stops the initialiser partway.
    if (sym == "__ZNSt6localeC1EPKc" || sym == "__ZNSt6localeC2EPKc") {
        const uint32_t self = a.next(), name = a.next();
        const std::string wanted = name ? guestText(memory, name, 64) : std::string();
        if (wanted != "C" && wanted != "POSIX" && !wanted.empty())
            NSLog(@"ios32: std::locale(\"%s\") is the classic locale here", wanted.c_str());
        if (self && memory.regionEnd(self) >= static_cast<uint64_t>(self) + 4)
            memory.write<uint32_t>(self, gnuClassicImpl());
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt6localeD1Ev" || sym == "__ZNSt6localeD2Ev") {
        const uint32_t self = a.next();
        const uint32_t was = self && memory.regionEnd(self) >= static_cast<uint64_t>(self) + 4
                                 ? memory.read<uint32_t>(self)
                                 : 0;
        return gnuLocaleRef(was, -1);
    }

    // ---- the four facets' own members
    //
    // In the C locale, which is the only one any of these is: the identity for
    // widen and narrow, the C library's toupper and tolower, and the classic
    // punctuation.
    if (sym == "__ZNKSt5ctypeIcE10do_toupperEc" || sym == "__ZNKSt5ctypeIcE10do_tolowerEc") {
        a.next();
        const int c = static_cast<int>(a.next() & 0xFF);
        ret32(cpu, static_cast<uint8_t>(sym.find("toupper") != std::string_view::npos
                                            ? ::toupper(c) : ::tolower(c)));
        return true;
    }
    if (sym == "__ZNKSt5ctypeIcE10do_toupperEPcPKc" || sym == "__ZNKSt5ctypeIcE10do_tolowerEPcPKc") {
        a.next();
        const uint32_t lo = a.next(), hi = a.next();
        const bool up = sym.find("toupper") != std::string_view::npos;
        if (hi > lo) {
            uint8_t* p = range(lo, hi - lo);
            if (!p) return bail("std::ctype<char>::toupper");
            for (uint32_t i = 0; i < hi - lo; ++i)
                p[i] = static_cast<uint8_t>(up ? ::toupper(p[i]) : ::tolower(p[i]));
        }
        ret32(cpu, hi);
        return true;
    }
    if (sym == "__ZNKSt5ctypeIcE8do_widenEc" || sym == "__ZNKSt5ctypeIcE9do_narrowEcc") {
        a.next();
        ret32(cpu, a.next() & 0xFF);
        return true;
    }
    if (sym == "__ZNKSt5ctypeIcE8do_widenEPKcS2_Pc" ||
        sym == "__ZNKSt5ctypeIcE9do_narrowEPKcS2_cPc") {
        a.next();
        const bool narrow = sym.find("narrow") != std::string_view::npos;
        const uint32_t lo = a.next(), hi = a.next();
        if (narrow) a.next();  // the default, which the identity never needs
        const uint32_t dst = a.next();
        if (hi > lo) {
            const uint8_t* p = range(lo, hi - lo);
            uint8_t* q = range(dst, hi - lo);
            if (!p || !q) return bail("std::ctype<char>::widen");
            memmove(q, p, hi - lo);
        }
        ret32(cpu, hi);
        return true;
    }
    // The public members, for a guest that did not inline them: each is its
    // virtual, so a numpunct the guest derived -- a guest can build one
    // over the base constructor below for its own decimal point -- answers
    // with its own override, and only this side's own slot falls through to
    // the classic punctuation.
    if (sym == "__ZNKSt8numpunctIcE13decimal_pointEv" ||
        sym == "__ZNKSt8numpunctIcE13thousands_sepEv" ||
        sym == "__ZNKSt8numpunctIcE8groupingEv" || sym == "__ZNKSt8numpunctIcE8truenameEv" ||
        sym == "__ZNKSt8numpunctIcE9falsenameEv") {
        const bool by_value = sym.find("13") == std::string_view::npos;
        const uint32_t room = by_value ? a.next() : 0;
        const uint32_t self = a.next();
        const uint32_t slot = sym.find("13decimal") != std::string_view::npos ? 2
                            : sym.find("13thousands") != std::string_view::npos ? 3
                            : sym.find("8grouping") != std::string_view::npos ? 4
                            : sym.find("8truename") != std::string_view::npos ? 5 : 6;
        static const char* const kOwn[] = {"", "", "__ZNKSt8numpunctIcE16do_decimal_pointEv",
                                           "__ZNKSt8numpunctIcE16do_thousands_sepEv",
                                           "__ZNKSt8numpunctIcE11do_groupingEv",
                                           "__ZNKSt8numpunctIcE11do_truenameEv",
                                           "__ZNKSt8numpunctIcE12do_falsenameEv"};
        const uint32_t vptr = range(self, 4) ? memory.read<uint32_t>(self) : 0;
        const uint32_t fn = vptr && range(vptr + 4 * slot, 4) ? memory.read<uint32_t>(vptr + 4 * slot) : 0;
        if (fn && fn != interpreter.loaderRef().trapForSymbol(kOwn[slot])) {
            uint64_t r = 0;
            std::string why;
            const std::vector<uint32_t> args = by_value ? std::vector<uint32_t>{room, self}
                                                        : std::vector<uint32_t>{self};
            if (!objc.callGuestPointer(fn, args, {}, &r, &why)) {
                if (err) *err = "a guest numpunct's own member: " + why;
                return false;
            }
            ret32(cpu, by_value ? room : static_cast<uint32_t>(r));
            return true;
        }
        cpu.r[0] = by_value ? room : self;
        cpu.r[1] = self;
        return call(kOwn[slot], interpreter, objc, err);
    }
    // The base constructor a derived numpunct calls: this side's table, the
    // reference count facet's constructor gives it, and the classic locale's
    // punctuation cache as _M_data -- which ~numpunct, being this side's, does
    // not delete.
    if (sym == "__ZNSt8numpunctIcEC1Em" || sym == "__ZNSt8numpunctIcEC2Em") {
        const uint32_t self = a.next(), refs = a.next();
        if (!range(self, 12)) return bail("std::numpunct<char>::numpunct");
        const uint32_t vt = iostreamTable("__ZTVSt8numpunctIcE", interpreter.loaderRef(), objc);
        const uint32_t classic = iostreamTable("ios32 std::numpunct<char>", interpreter.loaderRef(), objc);
        memory.write<uint32_t>(self, vt ? vt + 8 : 0);
        memory.write<uint32_t>(self + 4, refs ? 1 : 0);
        memory.write<uint32_t>(self + 8, classic && range(classic + 8, 4) ? memory.read<uint32_t>(classic + 8) : 0);
        return true;
    }
    if (sym == "__ZNSt8numpunctIcED0Ev" || sym == "__ZNSt8numpunctIcED1Ev" ||
        sym == "__ZNSt8numpunctIcED2Ev") {
        const uint32_t self = a.next();
        if (sym == "__ZNSt8numpunctIcED0Ev" && self != iostreamTable("ios32 std::numpunct<char>",
                                                                       interpreter.loaderRef(), objc))
            heap_.free(self);
        return true;
    }
    // collate<char>'s three, in the C locale: byte order, the bytes as they
    // are, and libstdc++'s own rotate-and-add hash.
    if (sym == "__ZNKSt7collateIcE10do_compareEPKcS2_S2_S2_") {
        a.next();
        const uint32_t lo1 = a.next(), hi1 = a.next(), lo2 = a.next(), hi2 = a.next();
        const uint32_t n1 = hi1 > lo1 ? hi1 - lo1 : 0, n2 = hi2 > lo2 ? hi2 - lo2 : 0;
        if ((n1 && !range(lo1, n1)) || (n2 && !range(lo2, n2))) return bail("collate::compare");
        const int c = memcmp(memory.host(lo1), memory.host(lo2), std::min(n1, n2));
        ret32(cpu, static_cast<uint32_t>(c < 0 ? -1 : c > 0 ? 1 : n1 < n2 ? -1 : n1 > n2 ? 1 : 0));
        return true;
    }
    if (sym == "__ZNKSt7collateIcE12do_transformEPKcS2_") {
        const uint32_t room = a.next();
        a.next();
        const uint32_t lo = a.next(), hi = a.next();
        const uint32_t n = hi > lo ? hi - lo : 0;
        if (n && !range(lo, n)) return bail("collate::transform");
        if (!range(room, 4)) return bail("collate::transform");
        memory.write<uint32_t>(room, 0);
        if (!swrite(room, std::string(reinterpret_cast<const char*>(memory.host(lo)), n))) return false;
        ret32(cpu, room);
        return true;
    }
    if (sym == "__ZNKSt7collateIcE7do_hashEPKcS2_") {
        a.next();
        const uint32_t lo = a.next(), hi = a.next();
        // "*lo + rotate", and *lo is a char, which this platform's compilers
        // make signed: a byte past 0x7f is added sign-extended, so a UTF-8
        // name hashes as the guest's own library hashed it.
        uint32_t v = 0;
        for (uint32_t p = lo; p < hi && range(p, 1); ++p)
            v = static_cast<uint32_t>(static_cast<int32_t>(memory.read<int8_t>(p))) +
                ((v << 7) | (v >> (32 - 7)));
        ret32(cpu, v);
        return true;
    }
    // hash(), the public half: do_hash through the facet's own vtable, with
    // the arguments as they arrived. The facet out of the classic locale is
    // this side's and its slot is the arm above, entered directly; a facet of
    // the guest's own deriving has a function of the guest's there, and that
    // is what is called. Slot 4: the two destructors, do_compare,
    // do_transform, do_hash.
    if (sym == "__ZNKSt7collateIcE4hashEPKcS2_") {
        constexpr const char kDoHash[] = "__ZNKSt7collateIcE7do_hashEPKcS2_";
        const uint32_t self = cpu.r[0];
        const uint32_t vptr = range(self, 4) ? memory.read<uint32_t>(self) : 0;
        const uint32_t fn = vptr && range(vptr + 16, 4) ? memory.read<uint32_t>(vptr + 16) : 0;
        overflow = false;
        if (!fn || fn == interpreter.loaderRef().trapForSymbol(kDoHash))
            return call(kDoHash, interpreter, objc, err);
        uint64_t r = 0;
        std::string why;
        if (!objc.callGuestPointer(fn, {cpu.r[0], cpu.r[1], cpu.r[2]}, {}, &r, &why)) {
            if (err) *err = "std::collate<char>::hash: " + why;
            return false;
        }
        ret32(cpu, static_cast<uint32_t>(r));
        return true;
    }
    // transform() and compare(), the public halves of the other two, the same
    // way: slot 3 is do_transform and slot 2 do_compare. transform answers a
    // string, so its first word is the room for it and the facet comes
    // second; compare's last end is on the stack, and goes back there.
    if (sym == "__ZNKSt7collateIcE9transformEPKcS2_") {
        constexpr const char kDoTransform[] = "__ZNKSt7collateIcE12do_transformEPKcS2_";
        const uint32_t self = cpu.r[1];
        const uint32_t vptr = range(self, 4) ? memory.read<uint32_t>(self) : 0;
        const uint32_t fn = vptr && range(vptr + 12, 4) ? memory.read<uint32_t>(vptr + 12) : 0;
        overflow = false;
        if (!fn || fn == interpreter.loaderRef().trapForSymbol(kDoTransform))
            return call(kDoTransform, interpreter, objc, err);
        const uint32_t room = cpu.r[0];
        uint64_t r = 0;
        std::string why;
        if (!objc.callGuestPointer(fn, {cpu.r[0], cpu.r[1], cpu.r[2], cpu.r[3]}, {}, &r, &why)) {
            if (err) *err = "std::collate<char>::transform: " + why;
            return false;
        }
        ret32(cpu, room);
        return true;
    }
    if (sym == "__ZNKSt7collateIcE7compareEPKcS2_S2_S2_") {
        constexpr const char kDoCompare[] = "__ZNKSt7collateIcE10do_compareEPKcS2_S2_S2_";
        const uint32_t self = cpu.r[0];
        const uint32_t vptr = range(self, 4) ? memory.read<uint32_t>(self) : 0;
        const uint32_t fn = vptr && range(vptr + 8, 4) ? memory.read<uint32_t>(vptr + 8) : 0;
        overflow = false;
        if (!fn || fn == interpreter.loaderRef().trapForSymbol(kDoCompare))
            return call(kDoCompare, interpreter, objc, err);
        if (!range(cpu.sp(), 4)) return bail("collate::compare");
        const uint32_t hi2 = memory.read<uint32_t>(cpu.sp());
        uint64_t r = 0;
        std::string why;
        if (!objc.callGuestPointer(fn, {cpu.r[0], cpu.r[1], cpu.r[2], cpu.r[3]}, {hi2}, &r,
                                   &why)) {
            if (err) *err = "std::collate<char>::compare: " + why;
            return false;
        }
        ret32(cpu, static_cast<uint32_t>(r));
        return true;
    }
    if (sym == "__ZNSt7collateIcED0Ev" || sym == "__ZNSt7collateIcED1Ev") {
        a.next();
        return true;
    }
    // messages<char>'s three, where no catalogue exists: there is nothing to
    // open, so open is -1 as the real one answers for a name it cannot find,
    // a message is its default, and close has nothing to close.
    if (sym == "__ZNKSt8messagesIcE7do_openERKSsRKSt6locale") {
        ret32(cpu, 0xFFFFFFFFu);
        return true;
    }
    if (sym == "__ZNKSt8messagesIcE6do_getEiiiRKSs") {
        const uint32_t room = a.next();
        a.next();  // this
        a.next();  // the catalogue
        a.next();  // the set
        a.next();  // the message
        const uint32_t dfault = a.next();
        if (!range(room, 4)) return bail("messages::get");
        memory.write<uint32_t>(room, 0);
        if (!swrite(room, dfault && range(dfault, 4) ? stext(dfault) : std::string()))
            return false;
        ret32(cpu, room);
        return true;
    }
    if (sym == "__ZNKSt8messagesIcE8do_closeEi") {
        return true;
    }
    // The base constructor a guest's own messages<char> calls, and the
    // destructors; the classic one is this side's and never deleted.
    if (sym == "__ZNSt8messagesIcEC1Em" || sym == "__ZNSt8messagesIcEC2Em") {
        const uint32_t self = a.next(), refs = a.next();
        if (!range(self, 16)) return bail("std::messages<char>::messages");
        const uint32_t vt = iostreamTable("__ZTVSt8messagesIcE", interpreter.loaderRef(), objc);
        memory.write<uint32_t>(self, vt ? vt + 8 : 0);
        memory.write<uint32_t>(self + 4, refs ? 1 : 0);
        memory.write<uint32_t>(self + 8, 0);
        memory.write<uint32_t>(self + 12, 0);
        return true;
    }
    if (sym == "__ZNSt8messagesIcED0Ev" || sym == "__ZNSt8messagesIcED1Ev" ||
        sym == "__ZNSt8messagesIcED2Ev") {
        const uint32_t self = a.next();
        if (sym == "__ZNSt8messagesIcED0Ev" && self != iostreamTable("ios32 std::messages<char>",
                                                                       interpreter.loaderRef(), objc))
            heap_.free(self);
        return true;
    }
    if (sym == "__ZNKSt8numpunctIcE16do_decimal_pointEv" ||
        sym == "__ZNKSt8numpunctIcE16do_thousands_sepEv") {
        a.next();
        ret32(cpu, sym.find("decimal") != std::string_view::npos ? '.' : ',');
        return true;
    }
    if (sym == "__ZNKSt8numpunctIcE11do_groupingEv" ||
        sym == "__ZNKSt8numpunctIcE11do_truenameEv" ||
        sym == "__ZNKSt8numpunctIcE12do_falsenameEv") {
        // A string by value: the room is r0.
        const uint32_t out = a.next();
        const std::string v = sym.find("truename") != std::string_view::npos ? "true"
                            : sym.find("falsename") != std::string_view::npos ? "false"
                                                                               : "";
        if (!range(out, 4)) return bail("std::numpunct<char>::grouping");
        memory.write<uint32_t>(out, 0);
        if (!swrite(out, v)) return false;
        ret32(cpu, out);
        return true;
    }
    // codecvt<wchar_t, char, mbstate_t>, as a UTF-8 conversion: the external
    // form every one of these apps writes its file names in. The constructor
    // is the base-object one a derived facet's constructor calls -- Boost's
    // UTF-8 facet, for one -- and lays out exactly the three
    // words it owns.
    if (sym == "__ZNSt7codecvtIwc11__mbstate_tEC1Em" || sym == "__ZNSt7codecvtIwc11__mbstate_tEC2Em") {
        const uint32_t self = a.next(), refs = a.next();
        if (!range(self, 12)) return bail("std::codecvt<wchar_t>::codecvt");
        const uint32_t vt = iostreamTable("__ZTVSt7codecvtIwc11__mbstate_tE", interpreter.loaderRef(), objc);
        memory.write<uint32_t>(self, vt ? vt + 8 : 0);
        memory.write<uint32_t>(self + 4, refs ? 1 : 0);
        memory.write<uint32_t>(self + 8, 0);
        return true;
    }
    if (sym == "__ZNSt7codecvtIwc11__mbstate_tED1Ev" || sym == "__ZNSt7codecvtIwc11__mbstate_tED2Ev" ||
        sym == "__ZNSt7codecvtIwc11__mbstate_tED0Ev") {
        const uint32_t self = a.next();
        if (sym == "__ZNSt7codecvtIwc11__mbstate_tED0Ev") heap_.free(self);
        return true;
    }
    // codecvt<char, char, mbstate_t>, which converts nothing: every conversion
    // answers noconv and leaves the pointers where they began, as libstdc++'s
    // own does. The constructor and destructors are the wide one's.
    if (sym == "__ZNSt7codecvtIcc11__mbstate_tEC1Em" || sym == "__ZNSt7codecvtIcc11__mbstate_tEC2Em") {
        const uint32_t self = a.next(), refs = a.next();
        if (!range(self, 12)) return bail("std::codecvt<char>::codecvt");
        const uint32_t vt = iostreamTable("__ZTVSt7codecvtIcc11__mbstate_tE", interpreter.loaderRef(), objc);
        memory.write<uint32_t>(self, vt ? vt + 8 : 0);
        memory.write<uint32_t>(self + 4, refs ? 1 : 0);
        memory.write<uint32_t>(self + 8, 0);
        return true;
    }
    if (sym == "__ZNSt7codecvtIcc11__mbstate_tED1Ev" || sym == "__ZNSt7codecvtIcc11__mbstate_tED2Ev" ||
        sym == "__ZNSt7codecvtIcc11__mbstate_tED0Ev") {
        const uint32_t self = a.next();
        if (sym == "__ZNSt7codecvtIcc11__mbstate_tED0Ev") heap_.free(self);
        return true;
    }
    if (sym == "__ZNKSt7codecvtIcc11__mbstate_tE11do_encodingEv" ||
        sym == "__ZNKSt7codecvtIcc11__mbstate_tE16do_always_noconvEv" ||
        sym == "__ZNKSt7codecvtIcc11__mbstate_tE13do_max_lengthEv") {
        a.next();
        ret32(cpu, 1);
        return true;
    }
    if (sym == "__ZNKSt7codecvtIcc11__mbstate_tE9do_lengthERS0_PKcS4_m") {
        a.next();
        a.next();
        const uint32_t from = a.next(), end = a.next(), max = a.next();
        ret32(cpu, end > from ? std::min(end - from, max) : 0);
        return true;
    }
    if (sym == "__ZNKSt7codecvtIcc11__mbstate_tE6do_outERS0_PKcS4_RS4_PcS6_RS6_" ||
        sym == "__ZNKSt7codecvtIcc11__mbstate_tE5do_inERS0_PKcS4_RS4_PcS6_RS6_" ||
        sym == "__ZNKSt7codecvtIcc11__mbstate_tE10do_unshiftERS0_PcS3_RS3_") {
        auto put = [&](uint32_t at, uint32_t v) {
            if (at && memory.regionEnd(at) >= static_cast<uint64_t>(at) + 4) memory.write<uint32_t>(at, v);
        };
        a.next();
        a.next();  // the state
        if (sym.find("10do_unshift") != std::string_view::npos) {
            const uint32_t to = a.next();
            a.next();
            put(a.next(), to);
        } else {
            const uint32_t from = a.next();
            a.next();
            const uint32_t from_next = a.next(), to = a.next();
            a.next();
            put(from_next, from);
            put(a.next(), to);
        }
        ret32(cpu, 3);  // noconv
        return true;
    }
    if (sym == "__ZNKSt7codecvtIwc11__mbstate_tE11do_encodingEv" ||
        sym == "__ZNKSt7codecvtIwc11__mbstate_tE16do_always_noconvEv" ||
        sym == "__ZNKSt7codecvtIwc11__mbstate_tE13do_max_lengthEv") {
        a.next();
        ret32(cpu, sym.find("max_length") != std::string_view::npos ? 6 : 0);
        return true;
    }
    if (sym == "__ZNKSt7codecvtIwc11__mbstate_tE9do_lengthERS0_PKcS4_m") {
        // How many external bytes make up at most `max` characters.
        a.next();
        a.next();  // the state, which UTF-8 does not need
        const uint32_t from = a.next(), end = a.next(), max = a.next();
        uint32_t at = from, chars = 0;
        while (at < end && chars < max && memory.regionEnd(at) > at) {
            const uint8_t b = memory.read<uint8_t>(at);
            const uint32_t n = b < 0x80 ? 1 : (b >> 5) == 6 ? 2 : (b >> 4) == 14 ? 3
                             : (b >> 3) == 30 ? 4 : 1;
            if (at + n > end) break;
            at += n;
            ++chars;
        }
        ret32(cpu, at - from);
        return true;
    }
    if (sym == "__ZNKSt7codecvtIwc11__mbstate_tE5do_inERS0_PKcS4_RS4_PwS6_RS6_" ||
        sym == "__ZNKSt7codecvtIwc11__mbstate_tE6do_outERS0_PKwS4_RS4_PcS6_RS6_" ||
        sym == "__ZNKSt7codecvtIwc11__mbstate_tE10do_unshiftERS0_PcS3_RS3_") {
        // ok 0, partial 1, error 2, noconv 3.
        a.next();
        a.next();  // the state
        if (sym.find("10do_unshift") != std::string_view::npos) {
            const uint32_t to = a.next();
            a.next();  // to_end, which nothing is written before
            const uint32_t next = a.next();
            if (next && memory.regionEnd(next) >= static_cast<uint64_t>(next) + 4)
                memory.write<uint32_t>(next, to);
            ret32(cpu, 3);
            return true;
        }
        const bool in = sym.find("5do_in") != std::string_view::npos;
        const uint32_t from = a.next(), from_end = a.next(), from_next = a.next();
        const uint32_t to = a.next(), to_end = a.next(), to_next = a.next();
        uint32_t f = from, t = to, result = 0;
        while (f < from_end) {
            if (in) {
                const uint8_t* p = range(f, 1);
                if (!p) return bail("std::codecvt<wchar_t>::in");
                const uint8_t b = p[0];
                const uint32_t n = b < 0x80 ? 1 : (b >> 5) == 6 ? 2 : (b >> 4) == 14 ? 3
                                 : (b >> 3) == 30 ? 4 : 0;
                if (!n) { result = 2; break; }
                if (f + n > from_end) { result = 1; break; }
                if (t + 4 > to_end) { result = 1; break; }
                uint32_t cp = n == 1 ? b : b & (0x7F >> n);
                for (uint32_t k = 1; k < n; ++k) cp = (cp << 6) | (memory.read<uint8_t>(f + k) & 0x3F);
                if (!range(t, 4)) return bail("std::codecvt<wchar_t>::in");
                memory.write<uint32_t>(t, cp);
                f += n;
                t += 4;
            } else {
                if (f + 4 > from_end) break;
                const uint32_t cp = memory.read<uint32_t>(f);
                uint8_t buf[4];
                uint32_t n = 0;
                if (cp < 0x80) buf[n++] = static_cast<uint8_t>(cp);
                else if (cp < 0x800) { buf[n++] = 0xC0 | (cp >> 6); buf[n++] = 0x80 | (cp & 0x3F); }
                else if (cp < 0x10000) {
                    buf[n++] = 0xE0 | (cp >> 12); buf[n++] = 0x80 | ((cp >> 6) & 0x3F);
                    buf[n++] = 0x80 | (cp & 0x3F);
                } else if (cp < 0x110000) {
                    buf[n++] = 0xF0 | (cp >> 18); buf[n++] = 0x80 | ((cp >> 12) & 0x3F);
                    buf[n++] = 0x80 | ((cp >> 6) & 0x3F); buf[n++] = 0x80 | (cp & 0x3F);
                } else { result = 2; break; }
                if (t + n > to_end) { result = 1; break; }
                if (!range(t, n)) return bail("std::codecvt<wchar_t>::out");
                memory.writeBytes(t, buf, n);
                f += 4;
                t += n;
            }
        }
        if (from_next && memory.regionEnd(from_next) >= static_cast<uint64_t>(from_next) + 4)
            memory.write<uint32_t>(from_next, f);
        if (to_next && memory.regionEnd(to_next) >= static_cast<uint64_t>(to_next) + 4)
            memory.write<uint32_t>(to_next, t);
        ret32(cpu, result);
        return true;
    }
    // ctype<wchar_t>, by the host's wide classification. The mask bits are
    // Darwin's _CTYPE_ ones, which is what ctype_base::mask is there.
    if (sym == "__ZNKSt5ctypeIwE5do_isEmw") {
        a.next();
        const uint32_t m = a.next(), c = a.next();
        ret32(cpu, (wideMask(c) & m) ? 1 : 0);
        return true;
    }
    if (sym == "__ZNKSt5ctypeIwE5do_isEPKwS2_Pm") {
        a.next();
        const uint32_t lo = a.next(), hi = a.next(), vec = a.next();
        for (uint32_t p = lo, i = 0; p + 4 <= hi; p += 4, ++i) {
            if (!range(p, 4) || !range(vec + i * 4, 4)) return bail("std::ctype<wchar_t>::is");
            memory.write<uint32_t>(vec + i * 4, wideMask(memory.read<uint32_t>(p)));
        }
        ret32(cpu, hi);
        return true;
    }
    if (sym == "__ZNKSt5ctypeIwE10do_scan_isEmPKwS2_" ||
        sym == "__ZNKSt5ctypeIwE11do_scan_notEmPKwS2_") {
        a.next();
        const bool want = sym.find("scan_is") != std::string_view::npos;
        const uint32_t m = a.next(), lo = a.next(), hi = a.next();
        uint32_t p = lo;
        while (p + 4 <= hi && memory.regionEnd(p) >= static_cast<uint64_t>(p) + 4 &&
               ((wideMask(memory.read<uint32_t>(p)) & m) != 0) != want)
            p += 4;
        ret32(cpu, p);
        return true;
    }
    if (sym == "__ZNKSt5ctypeIwE10do_toupperEw" || sym == "__ZNKSt5ctypeIwE10do_tolowerEw") {
        a.next();
        const uint32_t c = a.next();
        ret32(cpu, static_cast<uint32_t>(sym.find("toupper") != std::string_view::npos
                                             ? ::towupper(static_cast<wint_t>(c))
                                             : ::towlower(static_cast<wint_t>(c))));
        return true;
    }
    if (sym == "__ZNKSt5ctypeIwE10do_toupperEPwPKw" || sym == "__ZNKSt5ctypeIwE10do_tolowerEPwPKw") {
        a.next();
        const bool up = sym.find("toupper") != std::string_view::npos;
        const uint32_t lo = a.next(), hi = a.next();
        for (uint32_t p = lo; p + 4 <= hi; p += 4) {
            if (!range(p, 4)) return bail("std::ctype<wchar_t>::toupper");
            const wint_t c = static_cast<wint_t>(memory.read<uint32_t>(p));
            memory.write<uint32_t>(p, static_cast<uint32_t>(up ? ::towupper(c) : ::towlower(c)));
        }
        ret32(cpu, hi);
        return true;
    }
    if (sym == "__ZNKSt5ctypeIwE8do_widenEc") {
        a.next();
        ret32(cpu, a.next() & 0xFF);
        return true;
    }
    if (sym == "__ZNKSt5ctypeIwE9do_narrowEwc") {
        a.next();
        const uint32_t c = a.next(), dfault = a.next() & 0xFF;
        ret32(cpu, c < 0x80 ? c : dfault);
        return true;
    }
    if (sym == "__ZNKSt5ctypeIwE8do_widenEPKcS2_Pw" ||
        sym == "__ZNKSt5ctypeIwE9do_narrowEPKwS2_cPc") {
        a.next();
        const bool narrow = sym.find("narrow") != std::string_view::npos;
        const uint32_t lo = a.next(), hi = a.next();
        const uint32_t dfault = narrow ? (a.next() & 0xFF) : 0;
        const uint32_t dst = a.next();
        if (narrow) {
            for (uint32_t p = lo, i = 0; p + 4 <= hi; p += 4, ++i) {
                if (!range(p, 4) || !range(dst + i, 1)) return bail("std::ctype<wchar_t>::narrow");
                const uint32_t c = memory.read<uint32_t>(p);
                memory.write<uint8_t>(dst + i, static_cast<uint8_t>(c < 0x80 ? c : dfault));
            }
        } else {
            for (uint32_t p = lo, i = 0; p < hi; ++p, ++i) {
                if (!range(p, 1) || !range(dst + i * 4, 4)) return bail("std::ctype<wchar_t>::widen");
                memory.write<uint32_t>(dst + i * 4, memory.read<uint8_t>(p));
            }
        }
        ret32(cpu, hi);
        return true;
    }
    // The facets' destructors, which a locale's release reaches only for a
    // facet whose count ran out -- never one of the four above, whose count
    // does not -- and a derived facet's destructor reaches as its base's.
    // numpunct<char>'s are with its constructor.
    if (sym == "__ZNSt5ctypeIcED1Ev" || sym == "__ZNSt5ctypeIcED0Ev" ||
        sym == "__ZNSt5ctypeIwED1Ev" || sym == "__ZNSt5ctypeIwED0Ev") {
        a.next();
        return true;
    }

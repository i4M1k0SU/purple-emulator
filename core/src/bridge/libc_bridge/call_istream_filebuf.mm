// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: libstdc++'s istream extractors, getline, and basic_filebuf.
    // The number extractions. libstdc++ writes every one of them as
    // _M_extract<T> over a reference, so the value goes back through the
    // pointer rather than in r0, and only failure is reported in the state.
    //
    // The parse is readNumber's, the C locale's: num_get's own grammar has a
    // thousands separator and a decimal point out of the locale, and there is
    // none of that to read.
    if (sym == "__ZNSi10_M_extractIlEERSiRT_" || sym == "__ZNSi10_M_extractImEERSiRT_" ||
        sym == "__ZNSi10_M_extractIxEERSiRT_" || sym == "__ZNSi10_M_extractIyEERSiRT_" ||
        sym == "__ZNSi10_M_extractIjEERSiRT_" || sym == "__ZNSi10_M_extractItEERSiRT_" ||
        sym == "__ZNSi10_M_extractIdEERSiRT_" || sym == "__ZNSi10_M_extractIfEERSiRT_" ||
        sym == "__ZNSi10_M_extractIeEERSiRT_" || sym == "__ZNSi10_M_extractIbEERSiRT_" ||
        sym == "__ZNSi10_M_extractIPvEERSiRT_" ||
        // And the operator>> members a newer libstdc++ exports for the same
        // types, which are _M_extract<T> by another name. A guest may read a
        // double with one at launch.
        sym == "__ZNSirsERd" || sym == "__ZNSirsERe" || sym == "__ZNSirsERl" ||
        sym == "__ZNSirsERm" || sym == "__ZNSirsERj" || sym == "__ZNSirsERt" ||
        sym == "__ZNSirsERx" || sym == "__ZNSirsERy" || sym == "__ZNSirsERPv") {
        const uint32_t self = a.next(), slot = a.next();
        // The type's letter: last in an operator>>, and in _M_extract<T> the
        // one in front of "EERSiRT_". It was read one place too far along,
        // which is the E closing the template arguments, so every type was
        // parsed as an integer and written as a word -- a double came back as
        // its integer part in the low half and garbage in the high one.
        // void* ends in Pv, and is read as unsigned and in hexadecimal.
        char kind = sym.compare(0, 9, "__ZNSirsE") == 0 ? sym[sym.size() - 1]
                                                         : sym[sym.size() - 9];
        if (kind == 'v') kind = 'p';
        if (!readNumber(self, kind, slot)) return false;
        ret32(cpu, self);
        return true;
    }

    // Characters up to a delimiter, for the two getlines and operator>> over a
    // string. `stop` decides; the delimiter itself is taken but not kept when
    // `take_stop`, which is getline's rule, and left in the stream otherwise,
    // which is operator>>'s.
    auto gather = [&](uint32_t sb, size_t limit, bool take_stop,
                      const std::function<bool(char)>& stop, std::string* got,
                      bool* hit_eof, bool* hit_stop) -> bool {
        *hit_eof = *hit_stop = false;
        while (got->size() < limit) {
            uint32_t c = kEof;
            if (!sbPeek(sb, &c)) return false;
            if (c == kEof) { *hit_eof = true; break; }
            const char ch = static_cast<char>(c & 0xFF);
            if (stop(ch)) {
                *hit_stop = true;
                if (take_stop && !sbTake(sb, &c)) return false;
                break;
            }
            if (!sbTake(sb, &c)) return false;
            got->push_back(ch);
        }
        return true;
    };

    if (sym == "__ZNSirsERi" || sym == "__ZNSirsERs" || sym == "__ZNSirsERb" ||
        sym == "__ZNSirsERf") {
        // The member extractions libstdc++ 4.2 still defines rather than
        // forwarding to _M_extract: int and short extract a long and range
        // check it, which on a 32-bit long only short can fail.
        const uint32_t self = a.next(), slot = a.next();
        const char kind = sym[sym.size() - 1];
        if (!readNumber(self, kind == 'i' ? 'l' : kind, slot)) return false;
        ret32(cpu, self);
        return true;
    }
    // operator>>(istream&, string&): whitespace-delimited, up to width() if
    // that is set, which is then put back to zero.
    if (sym == "__ZStrsIcSt11char_traitsIcESaIcEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_E") {
        const uint32_t self = a.next(), str = a.next();
        const uint32_t ios = iosOf(self);
        bool ok = false;
        if (!sentryIn(self, false, &ok)) return false;
        std::string got;
        if (ok) {
            const int32_t width = static_cast<int32_t>(iosWord(ios, kIosWidth));
            const size_t limit = width > 0 ? static_cast<size_t>(width) : (1u << 30);
            bool at_eof = false, at_stop = false;
            if (!gather(bufOfIos(ios), limit, false,
                        [](char ch) { return isspace(static_cast<unsigned char>(ch)) != 0; },
                        &got, &at_eof, &at_stop))
                return false;
            if (width) memory.write<uint32_t>(ios + kIosWidth, 0);
            if (at_eof) setState(ios, kEofBit);
            if (got.empty()) setState(ios, kFailBit);
            if (!swrite(str, got)) return false;
        }
        ret32(cpu, self);
        return true;
    }
    // operator>>(istream&, char*): the same word as the string's, into the
    // caller's buffer and NUL-terminated -- at most width() - 1 characters
    // when a width is set, which is then put back to zero, and as many as the
    // guest's memory under the buffer holds when it is not. A guest that
    // reads its level scripts a token at a time this way, from every frame's
    // -updateFrame, failed every frame on the missing bridge.
    if (sym == "__ZStrsIcSt11char_traitsIcEERSt13basic_istreamIT_T0_ES6_PS3_") {
        const uint32_t self = a.next(), dst = a.next();
        const uint32_t ios = iosOf(self);
        bool ok = false;
        if (!sentryIn(self, false, &ok)) return false;
        if (ok) {
            const uint64_t room = dst ? memory.regionEnd(dst) - dst : 0;
            if (room == 0) {
                setState(ios, kFailBit);
            } else {
                const int32_t width = static_cast<int32_t>(iosWord(ios, kIosWidth));
                size_t limit = width > 0 ? static_cast<size_t>(width) - 1 : (1u << 30);
                if (limit > room - 1) limit = static_cast<size_t>(room - 1);
                std::string got;
                bool at_eof = false, at_stop = false;
                if (!gather(bufOfIos(ios), limit, false,
                            [](char ch) { return isspace(static_cast<unsigned char>(ch)) != 0; },
                            &got, &at_eof, &at_stop))
                    return false;
                if (width) memory.write<uint32_t>(ios + kIosWidth, 0);
                if (at_eof) setState(ios, kEofBit);
                if (got.empty()) setState(ios, kFailBit);
                memory.writeBytes(dst, got.data(), got.size());
                memory.write<uint8_t>(dst + static_cast<uint32_t>(got.size()), 0);
            }
        }
        ret32(cpu, self);
        return true;
    }
    // getline(istream&, string&[, char]): up to the delimiter, which is taken
    // and dropped. Nothing at all extracted is failbit; running out first is
    // eofbit.
    if (sym == "__ZSt7getlineIcSt11char_traitsIcESaIcEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_ES4_" ||
        sym == "__ZSt7getlineIcSt11char_traitsIcESaIcEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_E") {
        const bool with_delim = sym.compare(sym.size() - 4, 4, "ES4_") == 0;
        const uint32_t self = a.next(), str = a.next();
        const char delim = with_delim ? static_cast<char>(a.next() & 0xFF) : '\n';
        const uint32_t ios = iosOf(self);
        bool ok = false;
        if (!sentryIn(self, true, &ok)) return false;
        if (ok) {
            std::string got;
            bool at_eof = false, at_stop = false;
            if (!gather(bufOfIos(ios), (1u << 30), true,
                        [delim](char ch) { return ch == delim; }, &got, &at_eof, &at_stop))
                return false;
            if (at_eof) setState(ios, kEofBit);
            if (got.empty() && !at_stop) setState(ios, kFailBit);
            if (!swrite(str, got)) return false;
        }
        ret32(cpu, self);
        return true;
    }
    // operator>>(istream&, char&) and get(char&): one character, the first
    // after whitespace for the formatted one.
    if (sym == "__ZStrsIcSt11char_traitsIcEERSt13basic_istreamIT_T0_ES6_RS3_" ||
        sym == "__ZNSi3getERc") {
        const bool formatted = sym.compare(0, 6, "__ZStr") == 0;
        const uint32_t self = a.next(), slot = a.next();
        const uint32_t ios = iosOf(self);
        bool ok = false;
        if (!sentryIn(self, !formatted, &ok)) return false;
        gcountSet(self, 0);
        if (ok) {
            uint32_t c = kEof;
            if (!sbTake(bufOfIos(ios), &c)) return false;
            if (c == kEof) {
                setState(ios, kEofBit | kFailBit);
            } else {
                if (slot && memory.regionEnd(slot) > slot) memory.write<uint8_t>(slot, c & 0xFF);
                if (!formatted) gcountSet(self, 1);
            }
        }
        ret32(cpu, self);
        return true;
    }
    // istream::getline(char*, n[, delim]): at most n - 1 characters and a
    // terminator; the delimiter counts in gcount but is not stored, and
    // filling the array without meeting it is failbit.
    if (sym == "__ZNSi7getlineEPcic" || sym == "__ZNSi7getlineEPci") {
        const bool with_delim = sym == "__ZNSi7getlineEPcic";
        const uint32_t self = a.next(), dst = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        const char delim = with_delim ? static_cast<char>(a.next() & 0xFF) : '\n';
        const uint32_t ios = iosOf(self);
        bool ok = false;
        if (!sentryIn(self, true, &ok)) return false;
        std::string got;
        uint32_t count = 0;
        if (ok && n > 0) {
            bool at_eof = false, at_stop = false;
            if (!gather(bufOfIos(ios), static_cast<size_t>(n - 1), true,
                        [delim](char ch) { return ch == delim; }, &got, &at_eof, &at_stop))
                return false;
            count = static_cast<uint32_t>(got.size()) + (at_stop ? 1 : 0);
            if (at_eof) setState(ios, kEofBit);
            if (!at_stop && !at_eof && got.size() == static_cast<size_t>(n - 1))
                setState(ios, kFailBit);
            if (!count) setState(ios, kFailBit);
        }
        if (dst && n > 0) {
            if (!range(dst, got.size() + 1)) return bail("std::istream::getline");
            memory.writeBytes(dst, got.data(), got.size());
            memory.write<uint8_t>(dst + static_cast<uint32_t>(got.size()), 0);
        }
        gcountSet(self, count);
        ret32(cpu, self);
        return true;
    }
    // istream::get(char*, n[, delim]): getline's rule with the one difference
    // that matters -- the delimiter stays in the stream for the next read --
    // and no failbit for filling the array, only for taking nothing at all.
    // A guest reads its scripts a line at a time this way.
    if (sym == "__ZNSi3getEPcic" || sym == "__ZNSi3getEPci") {
        const bool with_delim = sym == "__ZNSi3getEPcic";
        const uint32_t self = a.next(), dst = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        const char delim = with_delim ? static_cast<char>(a.next() & 0xFF) : '\n';
        const uint32_t ios = iosOf(self);
        bool ok = false;
        if (!sentryIn(self, true, &ok)) return false;
        std::string got;
        if (ok && n > 0) {
            bool at_eof = false, at_stop = false;
            if (!gather(bufOfIos(ios), static_cast<size_t>(n - 1), false,
                        [delim](char ch) { return ch == delim; }, &got, &at_eof, &at_stop))
                return false;
            if (at_eof) setState(ios, kEofBit);
            if (got.empty()) setState(ios, kFailBit);
        }
        if (dst && n > 0) {
            if (!range(dst, got.size() + 1)) return bail("std::istream::get");
            memory.writeBytes(dst, got.data(), got.size());
            memory.write<uint8_t>(dst + static_cast<uint32_t>(got.size()), 0);
        }
        gcountSet(self, static_cast<uint32_t>(got.size()));
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSi6ignoreEv") {
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        bool ok = false;
        if (!sentryIn(self, true, &ok)) return false;
        gcountSet(self, 0);
        if (ok) {
            uint32_t c = kEof;
            if (!sbTake(bufOfIos(ios), &c)) return false;
            if (c == kEof) setState(ios, kEofBit);
            else gcountSet(self, 1);
        }
        ret32(cpu, self);
        return true;
    }
    // ignore(n, delim) and ignore(n): up to n characters taken and dropped,
    // stopping after the delimiter if one is met -- it is taken and counted --
    // and with eofbit if the stream ends first. n of INT_MAX is
    // numeric_limits<streamsize>::max(), which <istream> reads as no limit at
    // all; that is the spelling every one of the forty apps uses, behind
    // `cin.ignore(numeric_limits<streamsize>::max(), '\n')` or its stringstream
    // twin.
    if (sym == "__ZNSi6ignoreEii" || sym == "__ZNSi6ignoreEi") {
        const uint32_t self = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        const uint32_t delim = sym == "__ZNSi6ignoreEii" ? a.next() : kEof;
        const uint32_t ios = iosOf(self);
        bool ok = false;
        if (!sentryIn(self, true, &ok)) return false;
        gcountSet(self, 0);
        if (ok && n > 0) {
            const uint32_t sb = bufOfIos(ios);
            const bool unlimited = n == INT32_MAX;
            uint32_t taken = 0;
            while (unlimited || taken < static_cast<uint32_t>(n)) {
                uint32_t c = kEof;
                if (!sbTake(sb, &c)) return false;
                if (c == kEof) {
                    setState(ios, kEofBit);
                    break;
                }
                ++taken;
                if (delim != kEof && c == delim) break;
            }
            gcountSet(self, taken);
        }
        ret32(cpu, self);
        return true;
    }
    // readsome: what is already there and no more, which for a buffer this
    // side keeps is the rest of its characters and for a guest's is the get
    // area.
    if (sym == "__ZNSi8readsomeEPci") {
        const uint32_t self = a.next(), dst = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        const uint32_t ios = iosOf(self);
        const uint32_t sb = bufOfIos(ios);
        uint32_t got_n = 0;
        if (iosWord(ios, kIosState) == 0 && n > 0) {
            size_t avail = 0;
            if (CxxStreamBuf* st = bufState(sb)) {
                avail = st->file ? 0 : (st->gpos < st->text.size() ? st->text.size() - st->gpos : 0);
            } else {
                const uint32_t g = sbWord(sb, kSbGptr), e = sbWord(sb, kSbEgptr);
                avail = (g && e > g) ? e - g : 0;
            }
            std::string got;
            if (avail && !sbGet(sb, &got, std::min<size_t>(avail, static_cast<size_t>(n))))
                return false;
            if (!got.empty()) {
                if (!range(dst, got.size())) return bail("std::istream::readsome");
                memory.writeBytes(dst, got.data(), got.size());
            }
            got_n = static_cast<uint32_t>(got.size());
        } else if (n > 0) {
            setState(ios, kFailBit);
        }
        gcountSet(self, got_n);
        ret32(cpu, got_n);
        return true;
    }
    // std::ws: skip whitespace, and eofbit if that is all there was.
    if (sym == "__ZSt2wsIcSt11char_traitsIcEERSt13basic_istreamIT_T0_ES6_") {
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        const uint32_t sb = bufOfIos(ios);
        for (;;) {
            uint32_t c = kEof;
            if (!sbPeek(sb, &c)) return false;
            if (c == kEof) { setState(ios, kEofBit); break; }
            if (!isspace(static_cast<int>(c & 0xFF))) break;
            if (!sbTake(sb, &c)) return false;
        }
        ret32(cpu, self);
        return true;
    }
    // The two sentries as objects. istream's is one bool; ostream's is the
    // bool and the stream it guards, which ~sentry -- inlined -- reads back to
    // decide whether to flush.
    if (sym == "__ZNSi6sentryC1ERSib") {
        const uint32_t self = a.next(), is = a.next();
        const bool noskipws = (a.next() & 0xFF) != 0;
        bool ok = false;
        if (!sentryIn(is, noskipws, &ok)) return false;
        if (self && memory.regionEnd(self) > self) memory.write<uint8_t>(self, ok ? 1 : 0);
        return true;
    }
    if (sym == "__ZNSo6sentryC1ERSo") {
        const uint32_t self = a.next(), os = a.next();
        const uint32_t ios = iosOf(os);
        if (iosWord(ios, kIosState) == 0) {
            if (const uint32_t tie = iosWord(ios, 112); tie && tieIsAStream(tie)) {
                if (!flushStream(tie)) return false;
            }
        }
        const bool good = ios && iosWord(ios, kIosState) == 0;
        if (!good && ios) setState(ios, kFailBit);
        if (self && memory.regionEnd(self) >= static_cast<uint64_t>(self) + 8) {
            memory.write<uint8_t>(self, good ? 1 : 0);
            memory.write<uint32_t>(self + 4, os);
        }
        return true;
    }
    // And its destructor, which a compiler that did not inline it calls:
    // such a guest's every formatted insertion ends in __ZNSo6sentryD2Ev,
    // thousands of times before a first frame. The stream is flushed when
    // it asked for that with unitbuf (_S_unitbuf, 1 << 13) -- the
    // uncaught-exception test in <ostream> only ever decides to skip it.
    if (sym == "__ZNSo6sentryD1Ev" || sym == "__ZNSo6sentryD2Ev") {
        const uint32_t self = a.next();
        if (!self || memory.regionEnd(self) < static_cast<uint64_t>(self) + 8) return true;
        const uint32_t os = memory.read<uint32_t>(self + 4);
        const uint32_t ios = iosOf(os);
        if (ios && iosWord(ios, kIosState) == 0 && (iosWord(ios, kIosFlags) & 0x2000)) {
            if (!flushStream(os)) return false;
        }
        return true;
    }
    // operator bool of either sentry, out of line: _M_ok, the first byte of
    // the object and the one the constructors above wrote. A guest's own
    // inserter asks it before it writes a character, and writes none when
    // the answer is no.
    if (sym == "__ZNKSo6sentrycvbEv" || sym == "__ZNKSi6sentrycvbEv") {
        const uint32_t self = a.next();
        if (!range(self, 1)) return bail("std::ostream::sentry::operator bool");
        ret32(cpu, memory.read<uint8_t>(self) ? 1 : 0);
        return true;
    }

    // The constructors that take a streambuf. C1 builds the whole object --
    // its own vptrs and the virtual base -- and C2 is handed the VTT slice
    // that says which vptrs to store, which is the only difference the ABI
    // makes between them. Both end in basic_ios::init(sb).
    auto initIos = [&](uint32_t ios, uint32_t sb) -> bool {
        if (!range(ios, kIosSize)) return bail("std::basic_ios::init");
        cxx_ios_buf_[ios] = sb;
        memory.write<uint32_t>(ios + kIosStreambuf, sb);
        memory.write<uint32_t>(ios + kIosFlags, kFmtSkipws | kFmtDec);
        memory.write<uint32_t>(ios + kIosPrecision, 6);
        memory.write<uint32_t>(ios + kIosWidth, 0);
        memory.write<uint32_t>(ios + kIosExcept, 0);
        memory.write<uint8_t>(ios + kIosFillInit, 0);
        memory.write<uint32_t>(ios + 112, 0);  // _M_tie
        memory.write<uint32_t>(ios + 124,      // _M_ctype, the classic one
                            iostreamTable("ios32 std::ctype<char>", interpreter.loaderRef(), objc));
        // And the locale it is cached out of. Every caller has checked or
        // sized a whole basic_ios here.
        seatIosLocale(interpreter, objc, err, ios, kIosSize);
        memory.write<uint32_t>(ios + kIosState, sb ? 0u : kBadBit);
        return true;
    };
    if (sym == "__ZNSiC1EPSt15basic_streambufIcSt11char_traitsIcEE" ||
        sym == "__ZNSoC1EPSt15basic_streambufIcSt11char_traitsIcEE") {
        const bool in = sym.compare(0, 6, "__ZNSi") == 0;
        const uint32_t self = a.next(), sb = a.next();
        const uint32_t vt = iostreamTable(in ? "__ZTVSi" : "__ZTVSo", interpreter.loaderRef(), objc);
        const uint32_t vb = in ? 8 : 4;
        if (!vt) {
            if (err) *err = "out of guest heap building an iostreams vtable";
            return false;
        }
        if (!range(self, vb + kIosSize)) return bail("std::istream::istream");
        memset(memory.host(self), 0, vb + kIosSize);
        memory.write<uint32_t>(self, vt + 12);
        memory.write<uint32_t>(self + vb, vt + 32);
        return initIos(self + vb, sb);
    }
    // And iostream's protected default constructor, which is the same work over
    // no streambuf at all: basic_iostream() is basic_istream() and then
    // basic_ostream() on the half at +8, each of them init(0), and then its own
    // three vptrs. That leaves what init(0) leaves -- badbit and no buffer --
    // and the vptrs of the last step, so it is this arm with a null buffer.
    // A stringstream some gcc 4.2 libstdc++ builds inline is built that way:
    // the virtual base, this with &VTT[1], the stream's own vptrs, the
    // stringbuf laid out by hand, and then init(&stringbuf). Guests build
    // their stringstreams so, and the first such stream ended the frame it
    // was in. The VTT order was read out of two of them: [0] at this, [5] at
    // the virtual base, [6] at +8, with the istream pair at [1] and [2] and
    // the ostream pair at [3] and [4] in between.
    if (sym == "__ZNSoC2EPSt15basic_streambufIcSt11char_traitsIcEE" ||
        sym == "__ZNSdC2EPSt15basic_streambufIcSt11char_traitsIcEE" ||
        sym == "__ZNSdC2Ev") {
        const bool io = sym.compare(0, 6, "__ZNSd") == 0;
        const bool unbuffered = sym == "__ZNSdC2Ev";
        const uint32_t self = a.next(), vtt = a.next(), sb = unbuffered ? 0 : a.next();
        if (!range(self, 4) || !range(vtt, io ? 28 : 8)) return bail("std::ostream::ostream");
        const uint32_t primary = memory.read<uint32_t>(vtt);
        memory.write<uint32_t>(self, primary);
        const int32_t off = vbaseOf(self);
        // The iostream's VTT: its own primary, the istream-in-iostream pair,
        // the ostream-in-iostream pair, then the virtual base's vptr and the
        // secondary one for the ostream at +8 -- in that order, which is the
        // order clang's own iostream C2 reads them in: [5] stored through the
        // virtual-base offset, [6] at +8.
        if (io) {
            if (!range(self, 12)) return bail("std::iostream::iostream");
            memory.write<uint32_t>(self + 4, 0);  // _M_gcount
            memory.write<uint32_t>(self + 8, memory.read<uint32_t>(vtt + 24));
        }
        const uint32_t ios = self + static_cast<uint32_t>(off);
        if (off) memory.write<uint32_t>(ios, memory.read<uint32_t>(vtt + (io ? 20 : 4)));
        return initIos(ios, sb);
    }
    // The non-virtual thunks for an iostream's destructor, reached from its
    // ostream half eight bytes in.
    if (sym == "__ZThn8_NSdD0Ev" || sym == "__ZThn8_NSdD1Ev") {
        const uint32_t self = a.next() - 8;
        cxx_ios_buf_.erase(iosOf(self));
        if (sym == "__ZThn8_NSdD0Ev") heap_.free(self);
        return true;
    }

    // ---- basic_ios's own members
    if (sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEE4fillEv") {
        // fill() widens a space the first time it is asked and remembers it,
        // which is what _M_fill_init is for.
        const uint32_t self = a.next();
        const char f = fillOf(self);
        if (self && memory.regionEnd(self) >= static_cast<uint64_t>(self) + kIosSize &&
            memory.isWritable(self + kIosFill)) {
            memory.write<uint8_t>(self + kIosFill, static_cast<uint8_t>(f));
            memory.write<uint8_t>(self + kIosFillInit, 1);
        }
        ret32(cpu, static_cast<uint8_t>(f));
        return true;
    }
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEE4fillEc") {
        const uint32_t self = a.next();
        const uint8_t c = static_cast<uint8_t>(a.next() & 0xFF);
        const char was = fillOf(self);
        if (!range(self, kIosSize)) return bail("std::basic_ios::fill");
        memory.write<uint8_t>(self + kIosFill, c);
        memory.write<uint8_t>(self + kIosFillInit, 1);
        ret32(cpu, static_cast<uint8_t>(was));
        return true;
    }
    if (sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEEntEv" ||
        sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEEcvPvEv") {
        const uint32_t self = a.next();
        const bool failed = (iosWord(self, kIosState) & (kBadBit | kFailBit)) != 0;
        ret32(cpu, sym.find("ntEv") != std::string_view::npos ? (failed ? 1u : 0u)
                                                               : (failed ? 0u : self));
        return true;
    }
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEE8setstateESt12_Ios_Iostate") {
        const bool set = sym.find("8setstate") != std::string_view::npos;
        const uint32_t self = a.next(), bits = a.next();
        bool thrown = false;
        if (!clearState(self, set ? (iosWord(self, kIosState) | bits) : bits, &thrown))
            return false;
        return true;
    }
    // ios_base's formatting state, the tie, the fill and the locale with the
    // facets it caches, and then the exception mask the way exceptions() sets
    // one -- so a stream already failed throws, as the library's does. The
    // callbacks and the iword/pword arrays are not copied: nothing here
    // registers either, and a guest that did would have done it inline.
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEE7copyfmtERKS2_") {
        constexpr uint32_t kLocale = 108, kTie = 112, kFacets = 124;
        const uint32_t self = a.next(), from = a.next();
        if (!range(self, kIosSize) || !range(from, kIosSize))
            return bail("std::basic_ios::copyfmt");
        if (self != from) {
            for (uint32_t off : {kIosPrecision, kIosWidth, kIosFlags, kTie})
                memory.write<uint32_t>(self + off, memory.read<uint32_t>(from + off));
            memory.write<uint8_t>(self + kIosFill, memory.read<uint8_t>(from + kIosFill));
            memory.write<uint8_t>(self + kIosFillInit, memory.read<uint8_t>(from + kIosFillInit));
            const uint32_t was = memory.read<uint32_t>(self + kLocale);
            const uint32_t now = memory.read<uint32_t>(from + kLocale);
            if (was != now) {
                gnuLocaleRef(now, +1);
                memory.write<uint32_t>(self + kLocale, now);
                if (!gnuLocaleRef(was, -1)) return false;
            }
            for (uint32_t k = 0; k < 3; ++k)
                memory.write<uint32_t>(self + kFacets + 4 * k, memory.read<uint32_t>(from + kFacets + 4 * k));
            memory.write<uint32_t>(self + kIosExcept, memory.read<uint32_t>(from + kIosExcept));
            bool thrown = false;
            if (!clearState(self, iosWord(self, kIosState), &thrown)) return false;
            if (thrown) return true;
        }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEE10exceptionsESt12_Ios_Iostate") {
        // The mask, and then clear(rdstate()) -- so a stream already failed
        // throws the moment it is told to.
        const uint32_t self = a.next(), mask = a.next();
        if (!range(self, kIosSize)) return bail("std::basic_ios::exceptions");
        memory.write<uint32_t>(self + kIosExcept, mask);
        bool thrown = false;
        return clearState(self, iosWord(self, kIosState), &thrown);
    }
    // exceptions() with no argument reads the mask the form above writes.
    if (sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEE10exceptionsEv") {
        ret32(cpu, iosWord(a.next(), kIosExcept));
        return true;
    }
    // narrow(c, dfault) is ctype<char>::narrow, which in the classic locale
    // hands every character back as it is: the default is for a character the
    // locale has no narrow form of, and a char is already narrow. See widen.
    if (sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEE6narrowEcc") {
        a.next();
        ret32(cpu, a.next() & 0xFF);
        return true;
    }
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEE5rdbufEPSt15basic_streambufIcS1_E") {
        const uint32_t self = a.next(), sb = a.next();
        const uint32_t was = bufOfIos(self);
        if (!range(self, kIosSize)) return bail("std::basic_ios::rdbuf");
        cxx_ios_buf_[self] = sb;
        memory.write<uint32_t>(self + kIosStreambuf, sb);
        bool thrown = false;
        if (!clearState(self, 0, &thrown)) return false;
        if (!thrown) ret32(cpu, was);
        return true;
    }

    // ---- basic_ostream's remaining members
    if (sym == "__ZNSo5tellpEv") {
        // A streampos is returned through the caller's buffer: the 64-bit
        // offset first, then an mbstate_t this side leaves clear.
        const uint32_t out = a.next(), self = a.next();
        int64_t at = -1;
        if (CxxStreamBuf* st = bufState(bufOfStream(self))) {
            at = st->file ? static_cast<int64_t>(::ftell(st->file))
                          : static_cast<int64_t>(st->ppos);
        } else if (const uint32_t sb = bufOfStream(self)) {
            const uint32_t p = sbWord(sb, kSbPptr), b = sbWord(sb, kSbPbase);
            if (b) at = static_cast<int64_t>(p - b);
        }
        if (out) {
            if (!range(out, 24)) return bail("std::ostream::tellp");
            memset(memory.host(out), 0, 24);
            memory.write<uint32_t>(out, static_cast<uint32_t>(at));
            memory.write<uint32_t>(out + 4, static_cast<uint32_t>(static_cast<uint64_t>(at) >> 32));
        }
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSo5seekpExSt12_Ios_Seekdir" ||
        sym == "__ZNSo5seekpESt4fposI11__mbstate_tE") {
        const bool by_offset = sym == "__ZNSo5seekpExSt12_Ios_Seekdir";
        const uint32_t self = a.next();
        const int64_t off = static_cast<int64_t>(a.next64());
        const uint32_t dir = by_offset ? a.next() : 0;
        const uint32_t ios = iosOf(self);
        CxxStreamBuf* st = bufState(bufOfStream(self));
        bool failed = false;
        if (st && st->file) {
            failed = ::fseek(st->file, static_cast<long>(off),
                             dir == 1 ? SEEK_CUR : dir == 2 ? SEEK_END : SEEK_SET) != 0;
        } else if (st) {
            const int64_t base = dir == 1 ? static_cast<int64_t>(st->ppos)
                               : dir == 2 ? static_cast<int64_t>(st->text.size())
                                          : 0;
            const int64_t want = base + off;
            if (want < 0 || static_cast<size_t>(want) > st->text.size()) failed = true;
            else st->ppos = static_cast<size_t>(want);
        } else if (const uint32_t sb = bufOfStream(self)) {
            const uint32_t b = sbWord(sb, kSbPbase), e = sbWord(sb, kSbEpptr),
                           p = sbWord(sb, kSbPptr);
            const int64_t base = dir == 1 ? static_cast<int64_t>(p - b)
                               : dir == 2 ? static_cast<int64_t>(std::max(p, sbWord(sb, kSbEgptr)) - b)
                                          : 0;
            const int64_t want = base + off;
            if (!b || want < 0 || want > static_cast<int64_t>(e - b)) failed = true;
            else memory.write<uint32_t>(sb + kSbPptr, b + static_cast<uint32_t>(want));
        } else {
            failed = true;
        }
        if (failed) setState(ios, kFailBit);
        ret32(cpu, self);
        return true;
    }
    // operator<< with a manipulator: the function is called with the stream,
    // or with its basic_ios, which is how std::hex and its kin reach the
    // flags. The manipulator may be the guest's own code or one of this
    // side's traps -- std::endl is an import -- and callGuest is the one way
    // in for both.
    //
    // operator>> takes the same three: `in >> std::hex` is the ios_base one,
    // which a guest may read its level files with.
    if (sym == "__ZNSolsEPFRSoS_E" || sym == "__ZNSolsEPFRSt8ios_baseS0_E" ||
        sym == "__ZNSolsEPFRSt9basic_iosIcSt11char_traitsIcEES3_E" ||
        sym == "__ZNSirsEPFRSiS_E" || sym == "__ZNSirsEPFRSt8ios_baseS0_E" ||
        sym == "__ZNSirsEPFRSt9basic_iosIcSt11char_traitsIcEES3_E") {
        const bool on_ios = sym.find("EPFRSt") != std::string_view::npos;
        const uint32_t self = a.next(), fn = a.next();
        if (fn) {
            uint64_t r = 0;
            std::string why;
            if (!objc.callGuestPointer(fn, {on_ios ? iosOf(self) : self}, {}, &r, &why)) {
                if (err) *err = "a stream manipulator: " + why;
                return false;
            }
        }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZSt4endlIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_" ||
        sym == "__ZSt4endsIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_" ||
        sym == "__ZSt5flushIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_") {
        const uint32_t self = a.next();
        const bool endl = sym.find("4endl") != std::string_view::npos;
        const bool ends = sym.find("4ends") != std::string_view::npos;
        if (endl || ends) {
            const char ch = endl ? '\n' : '\0';
            if (!toStandardStream(self, std::string(1, ch))) {
                const uint32_t sb = bufOfStream(self);
                size_t wrote = 0;
                if (!sb) setState(iosOf(self), kBadBit);
                else if (!sbPut(sb, &ch, 1, &wrote)) return false;
                if (sb && !wrote) setState(iosOf(self), kBadBit);
            }
        }
        if (!ends && !flushStream(self)) return false;
        ret32(cpu, self);
        return true;
    }
    // One character, formatted -- so padded to width() like any insertion --
    // and the unsigned and signed spellings, which are the same character.
    if (sym == "__ZStlsISt11char_traitsIcEERSt13basic_ostreamIcT_ES5_c" ||
        sym == "__ZStlsISt11char_traitsIcEERSt13basic_ostreamIcT_ES5_a" ||
        sym == "__ZStlsISt11char_traitsIcEERSt13basic_ostreamIcT_ES5_h") {
        const uint32_t self = a.next();
        const char ch = static_cast<char>(a.next() & 0xFF);
        if (!insert(self, std::string(1, ch))) return false;
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZStlsISt11char_traitsIcEERSt13basic_ostreamIcT_ES5_PKh") {
        const uint32_t self = a.next(), src = a.next();
        if (!src) setState(iosOf(self), kBadBit);
        else if (!insert(self, guestText(memory, src, 1u << 20))) return false;
        ret32(cpu, self);
        return true;
    }
    // setw and setfill, each a one-member struct passed by value -- so the
    // member is the second argument. setw into an input stream as well, which
    // bounds the next string extraction the same way.
    if (sym == "__ZStlsIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_St5_Setw" ||
        sym == "__ZStrsIcSt11char_traitsIcEERSt13basic_istreamIT_T0_ES6_St5_Setw") {
        const uint32_t self = a.next(), w = a.next();
        const uint32_t ios = iosOf(self);
        if (ios && range(ios, kIosSize)) memory.write<uint32_t>(ios + kIosWidth, w);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZStlsIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_St8_SetfillIS3_E") {
        const uint32_t self = a.next();
        const uint8_t c = static_cast<uint8_t>(a.next() & 0xFF);
        const uint32_t ios = iosOf(self);
        if (ios && range(ios, kIosSize)) {
            memory.write<uint8_t>(ios + kIosFill, c);
            memory.write<uint8_t>(ios + kIosFillInit, 1);
        }
        ret32(cpu, self);
        return true;
    }
    // Everything a streambuf has, into this stream: until the source runs out
    // or this one will take no more. Nothing at all inserted is failbit, and a
    // null source is badbit.
    auto copyBufs = [&](uint32_t in, uint32_t out_sb, uint32_t out_stream, bool* in_eof,
                        uint32_t* copied) -> bool {
        *in_eof = false;
        *copied = 0;
        for (;;) {
            uint32_t c = kEof;
            if (!sbPeek(in, &c)) return false;
            if (c == kEof) { *in_eof = true; return true; }
            const char ch = static_cast<char>(c & 0xFF);
            size_t wrote = 0;
            if (out_stream && toStandardStream(out_stream, std::string(1, ch))) {
                wrote = 1;
            } else if (!sbPut(out_sb, &ch, 1, &wrote)) {
                return false;
            }
            if (!wrote) return true;
            if (!sbTake(in, &c)) return false;
            ++*copied;
        }
    };
    if (sym == "__ZNSolsEPSt15basic_streambufIcSt11char_traitsIcEE") {
        const uint32_t self = a.next(), in = a.next();
        const uint32_t ios = iosOf(self);
        if (!in) {
            setState(ios, kBadBit);
        } else {
            bool in_eof = false;
            uint32_t copied = 0;
            if (!copyBufs(in, bufOfIos(ios), self, &in_eof, &copied)) return false;
            if (!copied) setState(ios, kFailBit);
        }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZSt21__copy_streambufs_eofIcSt11char_traitsIcEEiPSt15basic_streambufIT_T0_ES6_Rb") {
        const uint32_t in = a.next(), out_sb = a.next(), eof_slot = a.next();
        bool in_eof = false;
        uint32_t copied = 0;
        if (!copyBufs(in, out_sb, 0, &in_eof, &copied)) return false;
        if (eof_slot && memory.regionEnd(eof_slot) > eof_slot)
            memory.write<uint8_t>(eof_slot, in_eof ? 1 : 0);
        ret32(cpu, copied);
        return true;
    }
    // operator<<(long long) and (unsigned long long), and (const void*),
    // which libstdc++ 4.2 declares as members and these apps call out of line.
    if (sym == "__ZNSolsEx" || sym == "__ZNSolsEy" || sym == "__ZNSolsEPKv") {
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        std::string body;
        if (sym == "__ZNSolsEPKv") {
            char buf[24];
            snprintf(buf, sizeof buf, "0x%x", a.next());
            body = buf;
        } else {
            const uint64_t raw = a.next64();
            const bool is_signed = sym == "__ZNSolsEx";
            const uint32_t base_field = iosWord(ios, kIosFlags) & (kFmtHex | kFmtOct);
            const bool negative = is_signed && static_cast<int64_t>(raw) < 0 && !base_field;
            body = number(ios, negative ? ~raw + 1 : raw, negative, true);
        }
        if (!insert(self, body)) return false;
        ret32(cpu, self);
        return true;
    }
    // sputc, for a guest that did not inline it: the put area if there is
    // room, overflow otherwise.
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE5sputcEc") {
        const uint32_t self = a.next();
        const char ch = static_cast<char>(a.next() & 0xFF);
        size_t wrote = 0;
        if (!sbPut(self, &ch, 1, &wrote)) return false;
        ret32(cpu, wrote ? static_cast<uint8_t>(ch) : kEof);
        return true;
    }
    // The public halves of the two seeks, for a guest that did not inline
    // them: the virtual they stand in front of, called with the arguments
    // exactly as they arrived -- the same signature, so the same registers
    // and the same stack. An fpos is passed by value, and on this platform it
    // is a streamoff and a 128-byte mbstate_t: r2 and r3 hold the offset and
    // thirty-two words of state follow on the stack, then the mode.
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE10pubseekoffExSt12_Ios_SeekdirSt13_Ios_Openmode" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE10pubseekposESt4fposI11__mbstate_tESt13_Ios_Openmode") {
        const bool pos = sym.find("10pubseekpos") != std::string_view::npos;
        const uint32_t out = cpu.r[0], self = cpu.r[1];
        const std::vector<uint32_t> core = {cpu.r[0], cpu.r[1], cpu.r[2], cpu.r[3]};
        std::vector<uint32_t> stack;
        const uint32_t sp = cpu.sp();
        for (uint32_t i = 0; i < (pos ? 33u : 2u); ++i)
            stack.push_back(range(sp + 4 * i, 4) ? memory.read<uint32_t>(sp + 4 * i) : 0);
        const uint32_t vptr = range(self, 4) ? memory.read<uint32_t>(self) : 0;
        const uint32_t slot = pos ? 5 : 4;
        const uint32_t fn = vptr && range(vptr + slot * 4, 4) ? memory.read<uint32_t>(vptr + slot * 4) : 0;
        if (!fn) {
            if (out && range(out, 24)) {
                memset(memory.host(out), 0, 24);
                memory.write<uint32_t>(out, kEof);
                memory.write<uint32_t>(out + 4, kEof);
            }
        } else {
            uint64_t r = 0;
            std::string why;
            if (!objc.callGuestPointer(fn, core, stack, &r, &why)) {
                if (err) *err = "std::streambuf::pubseek: " + why;
                return false;
            }
        }
        ret32(cpu, out);
        return true;
    }
    // sbumpc and sgetc, the same way the extractors read: a stream this side
    // keeps the characters of answers from its record, and any other buffer
    // from its get area if that has a character, uflow or underflow if not.
    //
    // sgetc is five letters and mangles as 5sgetcEv. It was spelled 4sgetcEv
    // here, a name no compiler emits, so the arm was never entered and the
    // eight apps that import the real one were told there was no bridge.
    // Once it was entered it read a file stream's buffer by its pointers
    // alone: all six are null in a stream made here, and its underflow slot
    // is a trap, which sbVirtual takes for the base's "nothing more" -- the
    // first character of every file was the end of it, and a loader that
    // reads a whole file through istreambuf_iterator parsed an empty
    // document and followed the null it gave back.
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE6sbumpcEv" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE5sgetcEv") {
        const bool bump = sym.find("6sbumpc") != std::string_view::npos;
        const uint32_t self = a.next();
        uint32_t c = kEof;
        if (!(bump ? sbTake(self, &c) : sbPeek(self, &c))) return false;
        ret32(cpu, c);
        return true;
    }
    // sungetc and sputbackc, the other direction: the character behind the
    // head is the head again, and the answer is that character. sungetc takes
    // whichever is there; sputbackc only the one it names, and otherwise --
    // or at the start of the get area -- asks pbackfail, which for the base
    // class has nowhere to put one and answers EOF. A parser that reads one
    // character past its token hands it back this way without a stream.
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE7sungetcEv" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE9sputbackcEc") {
        const bool any = sym.find("7sungetc") != std::string_view::npos;
        const uint32_t self = a.next();
        const uint32_t c = any ? kEof : (a.next() & 0xFF);
        uint32_t got = kEof;
        if (!sbBack(self, c, any, &got)) return false;
        ret32(cpu, got);
        return true;
    }
    // The base's two seeks, which fail: an fpos of -1, returned through the
    // caller's buffer.
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE7seekoffExSt12_Ios_SeekdirSt13_Ios_Openmode" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE7seekposESt4fposI11__mbstate_tESt13_Ios_Openmode") {
        const uint32_t out = a.next();
        if (out) {
            if (!range(out, 24)) return bail("std::streambuf::seekoff");
            memset(memory.host(out), 0, 24);
            memory.write<uint32_t>(out, kEof);
            memory.write<uint32_t>(out + 4, kEof);
        }
        ret32(cpu, out);
        return true;
    }

    // ---- a stringbuf the guest built itself
    //
    // Six apps call _M_stringbuf_init and five _M_sync, which is what an
    // inlined basic_stringbuf constructor calls: the object is the guest's,
    // its _M_string a real string the guest constructed, and its six buffer
    // pointers are about to point into that string's characters. There is no
    // record of it here and there cannot be one -- the guest reads and writes
    // those characters through the pointers without asking -- so what this
    // side owns is the stringbuf's virtuals, the vtable the inlined
    // constructor stored being this side's, and they do to a buffer in guest
    // memory what <sstream.tcc> does. See sbHostVirtual, which is how the
    // stream shims above reach the same functions.
    if (sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE17_M_stringbuf_initESt13_Ios_Openmode") {
        const uint32_t self = a.next(), mode = a.next();
        if (!range(self, kBufSize)) return bail("std::stringbuf::_M_stringbuf_init");
        memory.write<uint32_t>(self + kBufMode, mode);
        // A buffer this side built has its text here and not behind its
        // pointers, whose put area has no room so that every access comes
        // through the virtuals. Its own str(const string&) is inline in <sstream> --
        // _M_string.assign(s), then this -- so this is where the new text
        // arrives, and the record has to take it, or the next insertion
        // lands after the old text. Ogre's settings are built that way, one
        // stream and str("") between the three handles, and without this the
        // view's ran on from the window's into a number no view has.
        if (CxxStreamBuf* st = bufState(self)) {
            st->text = stext(self + kBufString);
            st->mode = mode;
            st->gpos = 0;
            st->ppos = (mode & (kModeAte | kModeApp)) ? st->text.size() : 0;
            // The guest has just assigned _M_string, which may have moved it.
            putArea(self, *st);
            return true;
        }
        const uint32_t data = memory.read<uint32_t>(self + kBufString);
        const uint32_t len = (mode & (kModeAte | kModeApp)) ? gsbSize(data) : 0;
        gsbSync(self, data, 0, len);
        return true;
    }
    if (sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE7_M_syncEPcmm") {
        const uint32_t self = a.next(), base = a.next(), i = a.next(), o = a.next();
        if (!range(self, kBufSize)) return bail("std::stringbuf::_M_sync");
        // The same split as _M_stringbuf_init's above, and for the same
        // reason: a buffer this side built keeps its text in the record.
        // Some gcc 4.2 builds inline str(s) as _M_string.assign(s) and then
        // this, with init folded away -- and writing the pointers the guest
        // asked for into such a buffer left pbase == pptr == the new text
        // while every insertion went on into the record, so its inlined
        // str(), which reads string(pbase, max(pptr, egptr)) whenever pptr is
        // set, read nothing. A guest that composes its shaders so linked
        // every program from empty sources. The record takes the sync, and
        // the put area is then the record's as after any other change:
        // putArea.
        if (CxxStreamBuf* st = bufState(self)) {
            st->text = stext(self + kBufString);
            st->mode = memory.read<uint32_t>(self + kBufMode);
            st->gpos = std::min<size_t>(i, st->text.size());
            st->ppos = std::min<size_t>(o, st->text.size());
            putArea(self, *st);
            return true;
        }
        gsbSync(self, base, i, o);
        return true;
    }

    // ---- basic_filebuf on its own, and the __basic_file inside it
    //
    // A filebuf this side builds is a streambuf with its six pointers null
    // and a record behind it holding the FILE*, the same arrangement the file
    // streams' shadows have -- so every one of the stream shims reads and
    // writes it through the same functions. One the guest reached by way of a
    // file stream's rdbuf() is a subobject of that stream, eight bytes into
    // it, and is found by the window streamFileOf searches.
    auto streamFileOf = [&](uint32_t at) -> CxxStreamBuf* {
        if (CxxStreamBuf* st = bufState(at)) return st;
        for (uint32_t back = 4; back <= 256 && back <= at; back += 4) {
            auto it = cxx_bufs_.find(at - back);
            if (it != cxx_bufs_.end() && (it->second.file || it->second.is_file))
                return &it->second;
        }
        return nullptr;
    };
    // And the __basic_file<char> inside a filebuf of wide characters, which
    // is the same class: basic_filebuf<wchar_t> converts through a codecvt
    // and keeps its bytes in a __basic_file<char> as the narrow one does. gcc
    // inlines wofstream::is_open() and wifstream::is_open() down to
    // __basic_file<char>::is_open(&_M_file), so the question about a wide
    // stream arrives under the narrow name with the address of that member.
    // Asked of the narrow records alone, a wide stream that had just opened
    // its file answered that it had not, and a guest that saves through one
    // took the save for failed.
    //
    // _M_file is 76 bytes into the filebuf whatever the character: the
    // streambuf is its vptr, six pointers and a locale, 32 bytes, and the
    // __c_lock that follows is a pthread_mutex_t, 44 on a 32-bit Darwin.
    // wide_files_ holds a filebuf for exactly as long as its file is open.
    constexpr uint32_t kFilebufFile = 76;
    auto wideFileHolding = [&](uint32_t file_at) {
        return file_at < kFilebufFile ? wide_files_.end()
                                      : wide_files_.find(file_at - kFilebufFile);
    };
    if (sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEEC1Ev" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEEC2Ev") {
        const uint32_t self = a.next();
        if (!range(self, 516)) return bail("std::filebuf::filebuf");
        memset(memory.host(self), 0, 516);
        const uint32_t vt = iostreamTable("__ZTVSt13basic_filebufIcSt11char_traitsIcEE",
                                          interpreter.loaderRef(), objc);
        if (vt) memory.write<uint32_t>(self, vt + 8);
        CxxStreamBuf& st = cxx_bufs_[self];
        st = CxxStreamBuf{};
        st.is_file = true;
        return true;
    }
    if (sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEED1Ev" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEED2Ev" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEED0Ev") {
        const uint32_t self = a.next();
        auto it = cxx_bufs_.find(self);
        if (it != cxx_bufs_.end()) {
            if (it->second.file) ::fclose(it->second.file);
            cxx_bufs_.erase(it);
        }
        if (sym[sym.size() - 3] == '0') heap_.free(self);
        return true;
    }
    if (sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode") {
        const uint32_t self = a.next();
        const std::string path = gstr(a.next());
        const uint32_t mode = a.next();
        CxxStreamBuf* st = streamFileOf(self);
        if (!st) {
            CxxStreamBuf& made = cxx_bufs_[self];
            made = CxxStreamBuf{};
            made.is_file = true;
            st = &made;
        }
        if (st->file) {
            ret32(cpu, 0);  // already open, which open() refuses
            return true;
        }
        const bool in = (mode & kModeIn) != 0, out = (mode & kModeOut) != 0;
        const bool trunc = (mode & kModeTrunc) != 0, app = (mode & kModeApp) != 0;
        const bool binary = (mode & kModeBinary) != 0;
        std::string fm = app ? "a" : (in && out) ? (trunc ? "w+" : "r+") : out ? "w" : "r";
        if (binary) fm += "b";
        st->file = path.empty() ? nullptr : ::fopen(path.c_str(), fm.c_str());
        st->mode = mode;
        if (st->file && (mode & kModeAte)) ::fseek(st->file, 0, SEEK_END);
        if (fopen_reports_ < 40) {
            ++fopen_reports_;
            NSLog(@"ios32: filebuf::open(\"%s\", %s) -> %s", path.c_str(), fm.c_str(),
                  st->file ? "ok" : "FAILED");
        }
        watchStream(path, fm.c_str(), st->file != nullptr);
        ret32(cpu, st->file ? self : 0);
        return true;
    }
    if (sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE5closeEv") {
        const uint32_t self = a.next();
        CxxStreamBuf* st = streamFileOf(self);
        const bool was = st && st->file;
        if (was) {
            // An ifstream's destructor and close() are inlined into the guest
            // as a call to this, so the stream's own shims -- which empty
            // streams_ -- are never reached. The entry kept the closed FILE,
            // stdio handed the slot to the next fopen anywhere in the
            // process, and the session's end fclosed that FILE: one with a
            // descriptor a guarded system file now held, EXC_GUARD.
            forgetStreamFile(st->file);
            ::fclose(st->file);
            st->file = nullptr;
        }
        ret32(cpu, was ? self : 0);
        return true;
    }
    if (sym == "__ZNKSt13basic_filebufIcSt11char_traitsIcEE7is_openEv" ||
        sym == "__ZNKSt12__basic_fileIcE7is_openEv") {
        const uint32_t self = a.next();
        // A wide filebuf's own file first, by its exact place; see
        // wideFileHolding. Only under the __basic_file's name: a wide
        // filebuf's own is_open is another symbol.
        if (sym == "__ZNKSt12__basic_fileIcE7is_openEv") {
            auto wide = wideFileHolding(self);
            if (wide != wide_files_.end()) {
                ret32(cpu, wide->second.f ? 1 : 0);
                return true;
            }
        }
        CxxStreamBuf* st = streamFileOf(self);
        ret32(cpu, st && st->file ? 1 : 0);
        return true;
    }
    if (sym == "__ZNSt12__basic_fileIcED1Ev") {
        // ~__basic_file closes what it opened. The filebuf's close() has
        // normally done that already, and then there is nothing left to do.
        const uint32_t self = a.next();
        // The same for a wide filebuf's, as its own close() does it.
        {
            auto wide = wideFileHolding(self);
            if (wide != wide_files_.end()) {
                const uint32_t fb = self - kFilebufFile;
                if (wide->second.f) ::fclose(wide->second.f);
                if (wide->second.buf) heap_.free(wide->second.buf);
                wide_files_.erase(wide);
                // The get area was a run of the file in that buffer.
                if (range(fb, 16)) {
                    for (uint32_t at = 4; at <= 12; at += 4) memory.write<uint32_t>(fb + at, 0);
                }
                return true;
            }
        }
        if (CxxStreamBuf* st = streamFileOf(self)) {
            if (st->file) {
                forgetStreamFile(st->file);  // as close() does, above
                ::fclose(st->file);
            }
            st->file = nullptr;
        }
        return true;
    }
    // The filebuf's virtuals, for one this side built or opened. The stream
    // shims never come through here -- they read the record directly -- but a
    // guest that holds the filebuf and calls through its vtable does.
    if (sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE8overflowEi" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE9underflowEv" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE9pbackfailEi" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE4syncEv" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE9showmanycEv" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE6xsputnEPKci" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE6xsgetnEPci" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE6setbufEPci" ||
        sym == "__ZNSt13basic_filebufIcSt11char_traitsIcEE5imbueERKSt6locale") {
        const uint32_t self = a.next();
        CxxStreamBuf* st = streamFileOf(self);
        FILE* fp = st ? st->file : nullptr;
        // The virtual half of a file stream, which a guest reaches through
        // rdbuf() or an inlined sgetn and which the istream shims above never
        // see. Said under the same watch as their reads.
        const bool watched = errnoWatchOn() && filebuf_reports_ < kStreamReports;
        if (watched && !fp) {
            ++filebuf_reports_;
            const std::string name = sym.str();
            NSLog(@"ios32: filebuf %s on %#x, which has no file",
                  name.c_str() + std::min<size_t>(name.size(), 42), self);
        }
        if (sym.find("8overflowEi") != std::string_view::npos) {
            const uint32_t c = a.next();
            if (c == kEof) { ret32(cpu, fp ? 0 : kEof); return true; }
            ret32(cpu, fp && ::fputc(static_cast<int>(c & 0xFF), fp) != EOF ? c : kEof);
        } else if (sym.find("9underflowEv") != std::string_view::npos) {
            int c = fp ? ::fgetc(fp) : EOF;
            if (c != EOF) ::ungetc(c, fp);
            ret32(cpu, c == EOF ? kEof : static_cast<uint32_t>(c & 0xFF));
        } else if (sym.find("9pbackfailEi") != std::string_view::npos) {
            const uint32_t c = a.next();
            ret32(cpu, fp && c != kEof && ::ungetc(static_cast<int>(c & 0xFF), fp) != EOF ? c
                                                                                         : kEof);
        } else if (sym.find("4syncEv") != std::string_view::npos) {
            ret32(cpu, fp && ::fflush(fp) != 0 ? kEof : 0);
        } else if (sym.find("9showmanycEv") != std::string_view::npos) {
            ret32(cpu, fp ? 0 : kEof);
        } else if (sym.find("6xsputnEPKci") != std::string_view::npos) {
            const uint32_t src = a.next();
            const int32_t n = static_cast<int32_t>(a.next());
            size_t wrote = 0;
            if (fp && n > 0) {
                const uint8_t* p = range(src, static_cast<uint32_t>(n));
                if (!p) return bail("std::filebuf::xsputn");
                wrote = ::fwrite(p, 1, static_cast<size_t>(n), fp);
            }
            ret32(cpu, static_cast<uint32_t>(wrote));
        } else if (sym.find("6xsgetnEPci") != std::string_view::npos) {
            const uint32_t dst = a.next();
            const int32_t n = static_cast<int32_t>(a.next());
            size_t got = 0;
            if (fp && n > 0) {
                uint8_t* p = range(dst, static_cast<uint32_t>(n));
                if (!p) return bail("std::filebuf::xsgetn");
                got = ::fread(p, 1, static_cast<size_t>(n), fp);
                if (watched) {
                    ++filebuf_reports_;
                    char head[40] = {0};
                    for (size_t i = 0; i < got && i < 16; ++i)
                        snprintf(head + i * 2, 3, "%02x", p[i]);
                    NSLog(@"ios32: filebuf::xsgetn(%d) on %#x -> %zu [%s]", n, self, got, head);
                }
            }
            ret32(cpu, static_cast<uint32_t>(got));
        } else if (sym.find("6setbufEPci") != std::string_view::npos) {
            ret32(cpu, self);
        }
        return true;
    }

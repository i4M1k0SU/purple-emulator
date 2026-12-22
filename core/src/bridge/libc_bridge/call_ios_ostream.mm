// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: libstdc++'s basic_ios, ostream's inserters, and the virtual-base thunks.
    // ---- basic_ios, ios_base and locale
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEEC1Ev" ||
        sym == "__ZNSt9basic_iosIcSt11char_traitsIcEEC2Ev" ||
        sym == "__ZNSt8ios_baseC1Ev" || sym == "__ZNSt8ios_baseC2Ev") {
        // The one thing this must not do is write a vptr. A guest's own
        // ostringstream constructor calls basic_ios::basic_ios first and only
        // then stores its vtable's virtual-base address point at this + 44 --
        // so a vptr written here would be overwritten anyway, and one written
        // for an object whose real class is the guest's would be wrong until
        // it was.
        const uint32_t self = a.next();
        if (!range(self, kIosSize)) return bail("std::basic_ios::basic_ios");
        const uint32_t vptr = memory.read<uint32_t>(self);
        memset(memory.host(self), 0, kIosSize);
        memory.write<uint32_t>(self, vptr);
        memory.write<uint32_t>(self + kIosFlags, kFmtSkipws | kFmtDec);
        memory.write<uint32_t>(self + kIosPrecision, 6);  // precision
        return true;
    }
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEED0Ev" ||
        sym == "__ZNSt9basic_iosIcSt11char_traitsIcEED1Ev" ||
        sym == "__ZNSt9basic_iosIcSt11char_traitsIcEED2Ev" ||
        sym == "__ZNSt8ios_baseD0Ev" || sym == "__ZNSt8ios_baseD1Ev" ||
        sym == "__ZNSt8ios_baseD2Ev") {
        // The virtual base goes last, so this is the end of any stream that
        // has one -- and for a guest that inlined its own destructor it is the
        // only piece of the teardown that reaches this side at all. So the
        // characters are let go here as well as in the stream destructors,
        // which is what keeps a stack address from being handed to the next
        // stream still holding the last one's text.
        //
        // The planted _M_string is *not* freed here, which is the whole reason
        // this does the erase by hand rather than through dropBuf: a guest
        // that got this far by inlining its own destructor has already run the
        // reference count down and called _Rep::_M_destroy on it.
        const uint32_t self = a.next();
        auto tied = cxx_ios_buf_.find(self);
        if (tied != cxx_ios_buf_.end()) {
            auto buf = cxx_bufs_.find(tied->second);
            if (buf != cxx_bufs_.end()) {
                if (buf->second.file) ::fclose(buf->second.file);
                cxx_bufs_.erase(buf);
            }
            cxx_ios_buf_.erase(tied);
        }
        return true;
    }
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEE4initEPSt15basic_streambufIcS1_E") {
        const uint32_t self = a.next(), sb = a.next();
        if (!range(self, kIosSize)) return bail("std::basic_ios::init");
        cxx_ios_buf_[self] = sb;
        memory.write<uint32_t>(self + kIosStreambuf, sb);
        memory.write<uint32_t>(self + kIosFlags, kFmtSkipws | kFmtDec);
        memory.write<uint32_t>(self + kIosPrecision, 6);   // precision, as ios_base::_M_init sets it
        memory.write<uint32_t>(self + kIosWidth, 0);
        memory.write<uint8_t>(self + kIosFillInit, 0);
        memory.write<uint32_t>(self + 16, 0);   // _M_exception
        memory.write<uint32_t>(self + 112, 0);  // _M_tie
        // _M_ctype, which an inlined widen() or is() reaches through
        // __check_facet: the classic ctype<char> the locale builder makes.
        memory.write<uint32_t>(self + 124, iostreamTable("ios32 std::ctype<char>",
                                                      interpreter.loaderRef(), objc));
        // And the locale that facet is cached out of, which _M_init sets. The
        // basic_ios is one the guest handed over, so all of it is there.
        seatIosLocale(interpreter, objc, err, self, kIosSize);
        // "state = sb ? goodbit : badbit", which is init's own last line and
        // the one thing a guest reads back off it -- one tests fail()
        // immediately after constructing a stream.
        memory.write<uint32_t>(self + kIosState, sb ? 0u : kBadBit);
        return true;
    }
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEE5clearESt12_Ios_Iostate") {
        const uint32_t self = a.next(), state = a.next();
        if (!self) {
            if (err) *err = "basic_ios::clear on a null stream";
            return false;
        }
        if (!range(self, 24)) return bail("basic_ios::clear");
        memory.write<uint32_t>(self + kIosState, state);
        return true;
    }
    if (sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEE4failEv" ||
        sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEE4goodEv" ||
        sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEE3eofEv" ||
        sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEE3badEv" ||
        sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEE7rdstateEv") {
        const uint32_t self = a.next();
        const uint32_t state = iosWord(self, kIosState);
        ret32(cpu, sym.find("7rdstateEv") != std::string_view::npos ? state
                   : sym.find("4failEv") != std::string_view::npos
                       ? ((state & (kBadBit | kFailBit)) != 0)
                   : sym.find("4goodEv") != std::string_view::npos ? (state == 0)
                   : sym.find("3eofEv") != std::string_view::npos
                       ? ((state & kEofBit) != 0)
                       : ((state & kBadBit) != 0));
        return true;
    }
    if (sym == "__ZNSt9basic_iosIcSt11char_traitsIcEE5rdbufEv" ||
        sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEE5rdbufEv") {
        ret32(cpu, bufOfIos(a.next()));
        return true;
    }
    // widen() and narrow(), which for the C locale are the identity. The facet
    // is refused above; this is the answer the classic ctype<char> gives and
    // the only locale any of these apps is in.
    if (sym == "__ZNKSt9basic_iosIcSt11char_traitsIcEE5widenEc") {
        a.next();
        ret32(cpu, a.next() & 0xFF);
        return true;
    }
    // ---- basic_ostream
    //
    // The base-object constructor of a class with a virtual base takes the VTT
    // and stores the two vptrs it names; the standard says so and a guest's own
    // ostringstream constructor calls it exactly that way, with &VTT[1].
    if (sym == "__ZNSoC1Ev" || sym == "__ZNSoC2Ev") {
        const uint32_t self = a.next(), vtt = a.next();
        if (self && vtt && memory.regionEnd(vtt) >= static_cast<uint64_t>(vtt) + 8 &&
            memory.regionEnd(self) >= static_cast<uint64_t>(self) + 4) {
            const uint32_t primary = memory.read<uint32_t>(vtt);
            memory.write<uint32_t>(self, primary);
            const int32_t off = vbaseOf(self);
            if (off) memory.write<uint32_t>(self + static_cast<uint32_t>(off),
                                         memory.read<uint32_t>(vtt + 4));
        }
        return true;
    }
    // The destructors. D2 is the base-object one and leaves the virtual base
    // alone; D1 destroys it as well; D0 is D1 and a delete, and the delete is
    // the guest's heap because the object came out of it.
    if (sym == "__ZNSoD0Ev" || sym == "__ZNSoD1Ev" || sym == "__ZNSoD2Ev" ||
        sym == "__ZNSiD0Ev" || sym == "__ZNSiD1Ev" || sym == "__ZNSiD2Ev" ||
        sym == "__ZNSdD0Ev" || sym == "__ZNSdD1Ev" || sym == "__ZNSdD2Ev") {
        const uint32_t self = a.next();
        // D2 is the base-object destructor and leaves the virtual base
        // alone; D1 destroys it too; D0 is D1 and a delete.
        const char which = sym[sym.size() - 3];
        if (which != '2') cxx_ios_buf_.erase(iosOf(self));
        if (which == '0') heap_.free(self);
        return true;
    }
    // The virtual-base thunks, which exist only as vtable entries -- three
    // apps all bind __ZTv0_n12_NSoD0Ev and its D1 in __data.
    // `this` arrives as the basic_ios subobject and the thunk's own name says
    // how to get back: v0 is a fixed adjustment of zero, n12 is "add the word
    // twelve bytes in front of the vptr", which is the virtual-base offset the
    // tables above put there as a negative number. __ZThn8_ is the plain
    // non-virtual kind, on the ostream half of an iostream.
    //
    // Named one at a time rather than answered by their prefix, because a
    // prefix would also catch the __ZTv0_n12_NSt3__113basic_ostream
    // thunks -- libc++'s, over a layout none of this describes -- and freeing
    // an object of a class this side does not know is worse than the stop with
    // a name they get now.
    if (sym == "__ZTv0_n12_NSoD0Ev" || sym == "__ZTv0_n12_NSoD1Ev" ||
        sym == "__ZTv0_n12_NSiD0Ev" || sym == "__ZTv0_n12_NSiD1Ev" ||
        sym == "__ZTv0_n12_NSdD0Ev" || sym == "__ZTv0_n12_NSdD1Ev" ||
        sym == "__ZTv0_n12_NSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED0Ev" ||
        sym == "__ZTv0_n12_NSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED1Ev" ||
        sym == "__ZTv0_n12_NSt19basic_istringstreamIcSt11char_traitsIcESaIcEED0Ev" ||
        sym == "__ZTv0_n12_NSt19basic_istringstreamIcSt11char_traitsIcESaIcEED1Ev" ||
        sym == "__ZTv0_n12_NSt18basic_stringstreamIcSt11char_traitsIcESaIcEED0Ev" ||
        sym == "__ZTv0_n12_NSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev" ||
        sym == "__ZThn8_NSt18basic_stringstreamIcSt11char_traitsIcESaIcEED0Ev" ||
        sym == "__ZThn8_NSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev") {
        const uint32_t arrived = a.next();
        const bool fixed = sym.compare(0, 8, "__ZThn8_") == 0;
        const uint32_t self =
            fixed ? arrived - 8 : arrived + static_cast<uint32_t>(vbaseOf(arrived));
        const bool deleting = sym.compare(sym.size() - 4, 4, "D0Ev") == 0;
        if (!fixed) cxx_ios_buf_.erase(arrived);
        // Which stream it was is in the name, and the three shapes differ only
        // in where their streambuf sits.
        if (sym.find("19basic_ostringstream") != std::string_view::npos)
            dropStream(self, kOss);
        else if (sym.find("19basic_istringstream") != std::string_view::npos)
            dropStream(self, kIss);
        else if (sym.find("18basic_stringstream") != std::string_view::npos)
            dropStream(self, kSs);
        if (deleting) heap_.free(self);
        return true;
    }
    // Characters into a stream. This and the number insertions below are the
    // only parts of <ostream> libstdc++ leaves out of line, so between them
    // they see everything a guest streams in.
    if (sym == "__ZSt16__ostream_insertIcSt11char_traitsIcEERSt13basic_ostreamIT_T0_ES6_PKS3_i") {
        const uint32_t self = a.next(), src = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        std::string body;
        if (n > 0) {
            const uint8_t* p = range(src, static_cast<uint32_t>(n));
            if (!p) return bail("std::__ostream_insert");
            body.assign(reinterpret_cast<const char*>(p), static_cast<size_t>(n));
        }
        if (!insert(self, body)) return false;
        ret32(cpu, self);
        return true;
    }
    // operator<<(const char*), which is __ostream_insert with the length taken
    // here, and operator<<(const basic_string&) over any allocator.
    if (sym == "__ZStlsISt11char_traitsIcEERSt13basic_ostreamIcT_ES5_PKc" ||
        sym == "__ZStlsIcSt11char_traitsIcESaIcEERSt13basic_ostreamIT_T0_ES7_RKSbIS4_S5_T1_E" ||
        sym == "__ZStlsIcSt11char_traitsIcESaIcEERSt13basic_ostreamIT_T0_ES7_RKSbIS4_S5_S6_E") {
        const uint32_t self = a.next(), src = a.next();
        const bool is_string = sym.find("RKSb") != std::string_view::npos;
        if (!insert(self, is_string ? stext(src) : guestText(memory, src, 1u << 20)))
            return false;
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSo3putEc") {
        const uint32_t self = a.next(), c = a.next();
        const char ch = static_cast<char>(c & 0xFF);
        // std::endl is put('\n') and then flush, and both halves land here for
        // a standard stream: the newline is what ends the log line.
        if (toStandardStream(self, std::string(1, ch))) {
            ret32(cpu, self);
            return true;
        }
        size_t wrote = 0;
        const uint32_t sb = bufOfStream(self);
        if (!sb) setState(iosOf(self), kBadBit);
        else if (!sbPut(sb, &ch, 1, &wrote)) return false;
        if (sb && !wrote) setState(iosOf(self), kBadBit);
        if (!unitbufSync(iosOf(self), sb)) return false;
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSo5writeEPKci") {
        const uint32_t self = a.next(), src = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        if (n > 0) {
            const uint8_t* p = range(src, static_cast<uint32_t>(n));
            if (!p) return bail("std::ostream::write");
            const uint32_t sb = bufOfStream(self);
            size_t wrote = 0;
            if (!sb) setState(iosOf(self), kBadBit);
            else if (!sbPut(sb, reinterpret_cast<const char*>(p),
                            static_cast<size_t>(n), &wrote))
                return false;
            else if (wrote != static_cast<size_t>(n))
                setState(iosOf(self), kBadBit);
            if (!unitbufSync(iosOf(self), sb)) return false;
        }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSo5flushEv") {
        const uint32_t self = a.next();
        // A standard stream flushes what it has composed so far, whether or
        // not the guest ended the line: that is what a flush means, and a
        // guest that flushes without a newline is usually the one with
        // something worth reading.
        if (const int which = standardStreamIndex(self); which >= 0) {
            flushStandardStream(which);
            ret32(cpu, self);
            return true;
        }
        if (CxxStreamBuf* st = bufState(bufOfStream(self))) {
            if (st->file) ::fflush(st->file);
        } else {
            uint32_t out = 0;
            if (!sbVirtual(bufOfStream(self), kSlotSync, {}, &out)) return false;
        }
        ret32(cpu, self);
        return true;
    }
    // The number insertions. libstdc++ spells the small integer types as
    // members of basic_ostream and the rest as _M_insert<T>, and both arrive
    // here; which one it is says how many words the value takes and whether it
    // is signed. bool prints as 1 or 0 -- boolalpha is one of the flags this
    // side does not read, and it is named among the refusals above.
    if (sym == "__ZNSolsEi" || sym == "__ZNSolsEj" || sym == "__ZNSolsEl" ||
        sym == "__ZNSolsEm" || sym == "__ZNSolsEs" || sym == "__ZNSolsEt" ||
        sym == "__ZNSolsEb" || sym == "__ZNSo9_M_insertIlEERSoT_" ||
        sym == "__ZNSo9_M_insertImEERSoT_" || sym == "__ZNSo9_M_insertIxEERSoT_" ||
        sym == "__ZNSo9_M_insertIyEERSoT_" || sym == "__ZNSo9_M_insertIbEERSoT_" ||
        sym == "__ZNSo9_M_insertIPKvEERSoT_") {
        const uint32_t self = a.next();
        // The type is the last component of the name. A member's is the last
        // character of all -- `__ZNSolsEi`, where the E closes the nested name
        // and the i is the parameter -- and a _M_insert's is between the I and
        // the EE that end its template argument list. x and y are the two that
        // take a pair of words; i, l, s and x are the signed ones.
        const bool member = sym.compare(0, 8, "__ZNSols") == 0;
        const char kind = member ? sym[sym.size() - 1] : sym[sym.size() - 8];
        const bool pointer = sym.find("IPKvEE") != std::string_view::npos;
        const bool wide = !pointer && (kind == 'x' || kind == 'y');
        const uint64_t raw = wide ? a.next64() : a.next();
        const uint32_t ios = iosOf(self);
        std::string body;
        if (pointer) {
            // A pointer prints as hex with a base, whatever the stream's own
            // base field says, which is what num_put's do_put(const void*)
            // does by switching the stream to hex|showbase for the one call.
            char buf[24];
            snprintf(buf, sizeof buf, "0x%llx", static_cast<unsigned long long>(raw));
            body = buf;
        } else if (kind == 'b') {
            body = raw ? "1" : "0";
        } else {
            // Sign extended before anything is done with it: a negative int
            // arrives as a 32-bit pattern, and taking its magnitude without
            // widening first turns -5 into 4294967291.
            const bool is_signed = kind == 'i' || kind == 'l' || kind == 's' ||
                                   kind == 'x';
            const int64_t signed_value =
                wide ? static_cast<int64_t>(raw)
                     : static_cast<int64_t>(static_cast<int32_t>(raw));
            const bool negative = is_signed && signed_value < 0;
            // Hex and octal print the pattern rather than a magnitude, which
            // is why the base is settled before the sign is.
            const uint32_t base_field = iosWord(ios, kIosFlags) & (kFmtHex | kFmtOct);
            const uint64_t magnitude =
                (negative && !base_field)
                    ? static_cast<uint64_t>(-signed_value)
                    : (wide ? raw : (raw & 0xFFFFFFFFu));
            body = number(ios, magnitude, negative && !base_field, wide);
        }
        if (!insert(self, body)) return false;
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSo9_M_insertIdEERSoT_" || sym == "__ZNSolsEd" ||
        sym == "__ZNSo9_M_insertIeEERSoT_" || sym == "__ZNSolsEf") {
        const uint32_t self = a.next();
        // A float arrives as one word under softfp and a double as two.
        const double v = sym == "__ZNSolsEf" ? static_cast<double>(a.nextf())
                                             : a.nextd();
        const uint32_t ios = iosOf(self);
        // The default precision is six and the default float field is
        // "neither fixed nor scientific", which is exactly %g.
        int32_t precision = static_cast<int32_t>(iosWord(ios, kIosPrecision));
        if (precision <= 0 || precision > 40) precision = 6;
        char buf[64];
        snprintf(buf, sizeof buf, "%.*g", precision, v);
        if (!insert(self, buf)) return false;
        ret32(cpu, self);
        return true;
    }

    // ---- basic_istream
    //
    // get() and peek() take one character; read() takes a run. Each of them
    // sets eofbit and failbit the way <istream> says, because a guest's loop
    // is written around exactly those two.
    if (sym == "__ZNSi3getEv" || sym == "__ZNSi4peekEv") {
        const uint32_t self = a.next();
        const uint32_t sb = bufOfStream(self);
        uint32_t c = kEof;
        const bool take = sym == "__ZNSi3getEv";
        if (!(take ? sbTake(sb, &c) : sbPeek(sb, &c))) return false;
        if (c == kEof) setState(iosOf(self), kEofBit | (take ? kFailBit : 0u));
        // get() is an unformatted read and so sets gcount; peek() is not and
        // leaves it. See the note in read().
        if (take) {
            memory.write<uint32_t>(self + kIsGcount, c == kEof ? 0u : 1u);
        }
        ret32(cpu, c);
        return true;
    }
    // putback(c) and unget(), as libstdc++ of this era writes them: gcount to
    // nought, a sentry that skips nothing -- so a stream already at its end
    // fails rather than taking the character, eofbit is not cleared first
    // until a later standard -- and the character handed back to the buffer:
    // gptr stepped back over it where the one behind gptr is that character
    // (unget takes whatever is there), and otherwise the buffer's pbackfail.
    // badbit where neither takes it. A tokenizer reads one character too far
    // and puts it back.
    if (sym == "__ZNSi7putbackEc" || sym == "__ZNSi5ungetEv") {
        const bool back = sym == "__ZNSi7putbackEc";
        const uint32_t self = a.next();
        const uint32_t c = back ? (a.next() & 0xFF) : kEof;
        const uint32_t ios = iosOf(self);
        memory.write<uint32_t>(self + kIsGcount, 0);
        if (iosWord(ios, kIosState) != 0) {
            setState(ios, kFailBit);
            ret32(cpu, self);
            return true;
        }
        uint32_t got = kEof;
        if (!sbBack(bufOfStream(self), c, !back, &got)) return false;
        if (got == kEof) setState(ios, kBadBit);
        ret32(cpu, self);
        return true;
    }
    // sync(): -1 with nothing done for a stream that is not good or has no
    // buffer, otherwise the buffer's pubsync, badbit if that says -1. A file
    // this side reads has nothing to synchronise, and its answer is 0.
    if (sym == "__ZNSi4syncEv") {
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        const uint32_t sb = bufOfStream(self);
        int32_t answer = -1;
        if (iosWord(ios, kIosState) != 0) {
            setState(ios, kFailBit);
        } else if (bufState(sb)) {
            answer = 0;
        } else if (sb) {
            uint32_t got = 0;
            if (!sbVirtual(sb, kSlotSync, {}, &got)) return false;
            if (static_cast<int32_t>(got) == -1) setState(ios, kBadBit);
            else answer = 0;
        }
        ret32(cpu, static_cast<uint32_t>(answer));
        return true;
    }
    if (sym == "__ZNSi4readEPci") {
        const uint32_t self = a.next(), dst = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        std::string got;
        if (n > 0 && !sbGet(bufOfStream(self), &got, static_cast<size_t>(n)))
            return false;
        if (!got.empty()) {
            if (!range(dst, got.size())) return bail("std::istream::read");
            memory.writeBytes(dst, got.data(), got.size());
        }
        // How many arrived, which the caller reads back with gcount() and is
        // the only way an unformatted read says how much it got: read() itself
        // returns the stream. CryptoPP's FileStore is built on exactly that
        // pair -- read into a block, then gcount() to find out how much of it
        // is real -- so answering nought here fed its Base64 decoder an empty
        // message, five layers below anything that says the word "read".
        memory.write<uint32_t>(self + kIsGcount, static_cast<uint32_t>(got.size()));
        if (n > 0 && got.size() < static_cast<size_t>(n))
            setState(iosOf(self), kEofBit | kFailBit);
        ret32(cpu, self);
        return true;
    }
    // seekg in both spellings -- an offset and a direction, or an absolute
    // streampos, which is a 24-byte class of which only the first word is the
    // offset. Both clear eofbit first, which is what makes a guest's
    // "read to the end then rewind" work.
    //
    // A stream that has failed, though, does not move, and tellg answers -1
    // from it: GCC 4.2's seekg and tellg are both `if (!this->fail())`. A guest
    // that walks its own executable's load commands, seeking past each by its
    // cmdsize and stopping when tellg passes sizeofcmds, depends on it. Reading
    // a fat file from the top, the walk runs off the end; the short read zeroes
    // the cmdsize it seeks by, and a seek that still works puts it back where
    // it was, for good. On a device the failed read made tellg -1 and the walk
    // was over.
    if (sym == "__ZNSi5seekgExSt12_Ios_Seekdir" ||
        sym == "__ZNSi5seekgESt4fposI11__mbstate_tE") {
        const bool by_offset = sym == "__ZNSi5seekgExSt12_Ios_Seekdir";
        const uint32_t self = a.next();
        int64_t off = 0;
        uint32_t dir = 0;
        if (by_offset) {
            off = static_cast<int64_t>(a.next64());
            dir = a.next();
        } else {
            off = static_cast<int32_t>(a.next());
        }
        const uint32_t ios = iosOf(self);
        if (ios && memory.regionEnd(ios) >= static_cast<uint64_t>(ios) + kIosSize)
            memory.write<uint32_t>(ios + kIosState, iosWord(ios, kIosState) & ~kEofBit);
        CxxStreamBuf* st = bufState(bufOfStream(self));
        if (iosWord(ios, kIosState) & (kBadBit | kFailBit)) {
            ret32(cpu, self);
            return true;
        }
        if (st && st->file) {
            if (::fseek(st->file, static_cast<long>(off),
                        dir == 1 ? SEEK_CUR : dir == 2 ? SEEK_END : SEEK_SET) != 0)
                setState(ios, kFailBit);
            // Beside the reads, because a read that comes back with the wrong
            // bytes is a seek that went somewhere else as often as not.
            if (errnoWatchOn() && fread_reports_ < kStreamReports) {
                ++fread_reports_;
                NSLog(@"ios32: fstream::seekg(%lld, %u%s) -> %ld", (long long)off, dir,
                      by_offset ? "" : ", as a streampos", ::ftell(st->file));
            }
        } else if (st) {
            const int64_t base = dir == 1 ? static_cast<int64_t>(st->gpos)
                               : dir == 2 ? static_cast<int64_t>(st->text.size())
                                          : 0;
            const int64_t want = base + off;
            if (want < 0 || static_cast<size_t>(want) > st->text.size())
                setState(ios, kFailBit);
            else
                st->gpos = static_cast<size_t>(want);
        } else {
            setState(ios, kFailBit);
        }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSi5tellgEv") {
        // Returns std::streampos, a class type, so the caller passes the
        // return buffer in r0 and `this` in r1. Twenty-four bytes of it are
        // cleared and the offset written into the first word, which is the
        // same bargain seekoff above makes and for the same reason: the whole
        // of what a caller reads back is the offset, and how much mbstate sits
        // behind it is a number this side has no reading of.
        const uint32_t out = a.next(), self = a.next();
        int64_t at = -1;
        if (iosWord(iosOf(self), kIosState) & (kBadBit | kFailBit)) {
            // -1, as above.
        } else if (CxxStreamBuf* st = bufState(bufOfStream(self))) {
            at = st->file ? static_cast<int64_t>(::ftell(st->file))
                          : static_cast<int64_t>(st->gpos);
        } else if (const uint32_t sb = bufOfStream(self)) {
            if (const uint32_t b = sbWord(sb, kSbEback))
                at = static_cast<int64_t>(sbWord(sb, kSbGptr) - b);
        }
        if (out) {
            if (!range(out, 24)) return bail("std::istream::tellg");
            memset(memory.host(out), 0, 24);
            memory.write<uint32_t>(out, static_cast<uint32_t>(at));
            memory.write<uint32_t>(out + 4, static_cast<uint32_t>(static_cast<uint64_t>(at) >> 32));
        }
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSi6gcountEv" || sym == "__ZNKSi6gcountEv") {
        const uint32_t self = a.next();
        // _M_gcount, which read() and get() now keep. It used to answer zero
        // on the grounds that nothing was keeping it, and the comment here
        // said a guest that loops on gcount() would spin -- which was the
        // right worry about the wrong guest. The one that arrived does not
        // loop: CryptoPP's FileStore reads a block and asks how much of it is
        // real exactly once, believes the nought, and hands its Base64 decoder
        // nothing.
        ret32(cpu, memory.regionEnd(self) >= static_cast<uint64_t>(self) + kIsGcount + 4
                       ? memory.read<uint32_t>(self + kIsGcount)
                       : 0);
        return true;
    }
    // ---- libstdc++'s locale, as the table builder describes it
    //
    // A word that is zero or the classic _Impl is the classic locale; any
    // other word is an _Impl of five words -- refcount, facets, their count,
    // caches, names -- that a guest made inline or this side made for it.
    // Facets are counted at +4 and released through their own deleting
    // destructor when the count runs out, which is <locale_classes.h>'s
    // _M_remove_reference.
    constexpr uint32_t kLocCats = 6, kLocFacets = 28;
    auto gnuFacetIndex = [&](uint32_t id) -> uint32_t {
        if (!id || memory.regionEnd(id) < static_cast<uint64_t>(id) + 4) return 0xFFFFFFFFu;
        uint32_t idx = memory.read<uint32_t>(id);
        if (!idx) {
            idx = ++gnu_locale_ids_;
            if (memory.isWritable(id)) memory.write<uint32_t>(id, idx);
        }
        return idx - 1;
    };
    auto implWord = [&](uint32_t impl, uint32_t at) -> uint32_t {
        return impl && memory.regionEnd(impl) >= static_cast<uint64_t>(impl) + 20
                   ? memory.read<uint32_t>(impl + at)
                   : 0;
    };
    auto gnuFacetAt = [&](uint32_t impl, uint32_t idx) -> uint32_t {
        const uint32_t facets = implWord(impl, 4), n = implWord(impl, 8);
        if (idx >= n || !facets ||
            memory.regionEnd(facets) < static_cast<uint64_t>(facets) + 4ull * (idx + 1))
            return 0;
        return memory.read<uint32_t>(facets + 4 * idx);
    };
    auto facetRef = [&](uint32_t f, int delta) -> bool {
        if (!f || memory.regionEnd(f) < static_cast<uint64_t>(f) + 8 || !memory.isWritable(f + 4))
            return true;
        const int32_t rc = static_cast<int32_t>(memory.read<uint32_t>(f + 4));
        memory.write<uint32_t>(f + 4, static_cast<uint32_t>(rc + delta));
        if (delta >= 0 || rc != 1) return true;
        const uint32_t vptr = memory.read<uint32_t>(f);
        const uint32_t d0 = vptr && memory.regionEnd(vptr) >= static_cast<uint64_t>(vptr) + 8
                                ? memory.read<uint32_t>(vptr + 4)
                                : 0;
        if (d0 && !Loader::isTrap(d0)) {
            uint64_t r = 0;
            std::string why;
            if (!objc.callGuestPointer(d0, {f}, {}, &r, &why)) {
                if (err) *err = "a locale facet's destructor: " + why;
                return false;
            }
        } else if (d0) {
            heap_.free(f);
        }
        return true;
    };
    // An _Impl at `self`, copied from `from` -- which is never zero here --
    // with `refs` owners: every facet shared and counted, the caches left to
    // be rebuilt, and each category's name copied.
    auto gnuImplMake = [&](uint32_t self, uint32_t from, uint32_t refs) -> bool {
        if (!self || memory.regionEnd(self) < static_cast<uint64_t>(self) + 20) return false;
        const uint32_t from_n = implWord(from, 8);
        const uint32_t n = std::max(kLocFacets, from_n);
        const uint32_t facets = heap_.alloc(4 * n), caches = heap_.alloc(4 * n);
        const uint32_t names = heap_.alloc(4 * kLocCats);
        if (!facets || !caches || !names) return false;
        memset(memory.host(facets), 0, 4 * n);
        memset(memory.host(caches), 0, 4 * n);
        memset(memory.host(names), 0, 4 * kLocCats);
        for (uint32_t i = 0; i < from_n; ++i) {
            const uint32_t f = gnuFacetAt(from, i);
            memory.write<uint32_t>(facets + 4 * i, f);
            facetRef(f, +1);
        }
        const uint32_t from_names = implWord(from, 16);
        for (uint32_t i = 0; i < kLocCats; ++i) {
            std::string name = "C";
            if (from) {
                const uint32_t nm = from_names &&
                                            memory.regionEnd(from_names) >=
                                                static_cast<uint64_t>(from_names) + 4 * (i + 1)
                                        ? memory.read<uint32_t>(from_names + 4 * i)
                                        : 0;
                if (!nm) continue;
                name = guestText(memory, nm, 256);
            }
            const uint32_t text = heap_.alloc(static_cast<uint32_t>(name.size()) + 1);
            if (!text) return false;
            memcpy(memory.host(text), name.c_str(), name.size() + 1);
            memory.write<uint32_t>(names + 4 * i, text);
        }
        memory.write<uint32_t>(self, refs);
        memory.write<uint32_t>(self + 4, facets);
        memory.write<uint32_t>(self + 8, n);
        memory.write<uint32_t>(self + 12, caches);
        memory.write<uint32_t>(self + 16, names);
        // Known from here until it is destroyed, wherever its five words are:
        // the guest's own `new _Impl(other, 1)` arrives here with room it
        // allocated. See gnuLocaleRef.
        gnu_impls_.insert(self);
        return true;
    };
    auto gnuImplCopy = [&](uint32_t self, uint32_t from, uint32_t refs) -> bool {
        return gnuImplMake(self, from, refs);
    };
    auto gnuImplDestroy = [&](uint32_t self) -> bool {
        gnu_impls_.erase(self);
        const uint32_t facets = implWord(self, 4), n = implWord(self, 8);
        const uint32_t caches = implWord(self, 12), names = implWord(self, 16);
        for (uint32_t i = 0; i < n; ++i) {
            if (!facetRef(gnuFacetAt(self, i), -1)) return false;
            const uint32_t c = caches && memory.regionEnd(caches) >= static_cast<uint64_t>(caches) + 4 * (i + 1)
                                   ? memory.read<uint32_t>(caches + 4 * i)
                                   : 0;
            if (!facetRef(c, -1)) return false;
        }
        for (uint32_t i = 0; names && i < kLocCats; ++i) {
            if (memory.regionEnd(names) < static_cast<uint64_t>(names) + 4 * (i + 1)) break;
            if (const uint32_t nm = memory.read<uint32_t>(names + 4 * i)) heap_.free(nm);
        }
        if (facets) heap_.free(facets);
        if (caches) heap_.free(caches);
        if (names) heap_.free(names);
        if (self && memory.regionEnd(self) >= static_cast<uint64_t>(self) + 20)
            memset(memory.host(self) + 4, 0, 16);
        return true;
    };
    auto gnuInstallFacet = [&](uint32_t impl, uint32_t id, uint32_t f) -> bool {
        if (!f || !impl || memory.regionEnd(impl) < static_cast<uint64_t>(impl) + 20) return true;
        const uint32_t idx = gnuFacetIndex(id);
        if (idx == 0xFFFFFFFFu) return true;
        uint32_t n = implWord(impl, 8);
        if (idx >= n) {
            // Grown as <locale_classes.cc> grows it: room for this index and a
            // few more, the old entries carried across.
            const uint32_t grown = idx + 4;
            const uint32_t facets = heap_.alloc(4 * grown), caches = heap_.alloc(4 * grown);
            if (!facets || !caches) return false;
            memset(memory.host(facets), 0, 4 * grown);
            memset(memory.host(caches), 0, 4 * grown);
            const uint32_t old_f = implWord(impl, 4), old_c = implWord(impl, 12);
            if (old_f && n) memcpy(memory.host(facets), memory.host(old_f), 4 * n);
            if (old_c && n) memcpy(memory.host(caches), memory.host(old_c), 4 * n);
            if (old_f) heap_.free(old_f);
            if (old_c) heap_.free(old_c);
            memory.write<uint32_t>(impl + 4, facets);
            memory.write<uint32_t>(impl + 8, grown);
            memory.write<uint32_t>(impl + 12, caches);
            n = grown;
        }
        facetRef(f, +1);
        const uint32_t facets = implWord(impl, 4), caches = implWord(impl, 12);
        const uint32_t old = memory.read<uint32_t>(facets + 4 * idx);
        memory.write<uint32_t>(facets + 4 * idx, f);
        if (!facetRef(old, -1)) return false;
        const uint32_t cache = memory.read<uint32_t>(caches + 4 * idx);
        if (cache) {
            memory.write<uint32_t>(caches + 4 * idx, 0);
            if (!facetRef(cache, -1)) return false;
        }
        return true;
    };
    auto gnuClassicImpl = [&]() -> uint32_t {
        if (gnu_classic_impl_) return gnu_classic_impl_;
        const uint32_t impl = heap_.alloc(20);
        if (!impl || !gnuImplMake(impl, 0, 0x40000000u)) return 0;
        const Loader& ld = interpreter.loaderRef();
        static const char* const kClassicFacets[][2] = {
            {"__ZNSt5ctypeIcE2idE", "ios32 std::ctype<char>"},
            {"__ZNSt8numpunctIcE2idE", "ios32 std::numpunct<char>"},
            {"__ZNSt7codecvtIwc11__mbstate_tE2idE", "ios32 std::codecvt<wchar_t>"},
            {"__ZNSt5ctypeIwE2idE", "ios32 std::ctype<wchar_t>"},
            {"__ZNSt8numpunctIwE2idE", "ios32 std::numpunct<wchar_t>"},
            {"__ZNSt7collateIcE2idE", "ios32 std::collate<char>"},
            {"__ZNSt8messagesIcE2idE", "ios32 std::messages<char>"},
        };
        for (const auto& kv : kClassicFacets) {
            if (!gnuInstallFacet(impl, iostreamTable(kv[0], ld, objc), iostreamTable(kv[1], ld, objc)))
                return 0;
        }
        gnu_classic_impl_ = impl;
        return impl;
    };
    auto gnuClassicLocale = [&]() -> uint32_t {
        if (!gnu_classic_cell_) {
            const uint32_t impl = gnuClassicImpl();
            const uint32_t cell = impl ? heap_.alloc(4) : 0;
            if (cell) memory.write<uint32_t>(cell, impl);
            gnu_classic_cell_ = cell;
        }
        return gnu_classic_cell_;
    };
    // One owner more or one fewer of the _Impl a locale word names. The
    // classic one has more owners than any guest can give back.
    //
    // And only an _Impl this side knows is counted: the classic one, and every
    // one gnuImplMake built and gnuImplDestroy has not yet taken apart, which
    // is all of them -- _Impl's constructors are libstdc++'s own and arrive
    // here, whoever allocated the room. Any other word is not a locale. A
    // locale word is read out of a stream or a locale object of the guest's,
    // and one nothing constructed holds whatever its stack or heap last held
    // there; counting "owners" in the word that names is an increment of
    // somebody's variable. A saved frame pointer is the likeliest thing for a
    // stale stack word to be, and one more owner of it is a frame read one
    // byte off when its function returns. The word is left as it is and the
    // first one of a session is reported. IOS32_KNOWN_LOCALES=0 counts
    // whatever is named again.
    auto gnuLocaleRef = [&](uint32_t impl, int delta) -> bool {
        if (!impl || impl == gnu_classic_impl_) return true;
        if (memory.regionEnd(impl) < static_cast<uint64_t>(impl) + 20 || !memory.isWritable(impl))
            return true;
        if (!gnu_impls_.count(impl)) {
            static const bool known_only = [] {
                const char* v = getenv("IOS32_KNOWN_LOCALES");
                return !(v && v[0] == '0');
            }();
            if (known_only) {
                if (!gnu_locale_refused_) {
                    gnu_locale_refused_ = true;
                    NSLog(@"ios32: a locale word names %#x, which is no locale::_Impl made "
                          @"here%s: its count is left alone (%+d asked, lr %#x)",
                          impl, onGuestStack(impl) ? " and is on a guest stack" : "", delta,
                          cpu.lr() & ~1u);
                }
                return true;
            }
        }
        const int32_t rc = static_cast<int32_t>(memory.read<uint32_t>(impl));
        memory.write<uint32_t>(impl, static_cast<uint32_t>(rc + delta));
        if (delta < 0 && rc == 1) {
            if (!gnuImplDestroy(impl)) return false;
            heap_.free(impl);
        }
        return true;
    };
    // Darwin's ctype_base::mask, which is the _CTYPE_ bits <ctype.h> uses.
    auto wideMask = [](uint32_t c) -> uint32_t {
        const wint_t w = static_cast<wint_t>(c);
        uint32_t m = 0;
        if (iswalpha(w)) m |= 0x100;
        if (iswcntrl(w)) m |= 0x200;
        if (iswdigit(w)) m |= 0x400;
        if (iswgraph(w)) m |= 0x800;
        if (iswlower(w)) m |= 0x1000;
        if (iswpunct(w)) m |= 0x2000;
        if (iswspace(w)) m |= 0x4000;
        if (iswupper(w)) m |= 0x8000;
        if (iswxdigit(w)) m |= 0x10000;
        if (iswblank(w)) m |= 0x20000;
        if (iswprint(w)) m |= 0x40000;
        return m;
    };

    // ---- the rest of <istream> and <ostream>
    //
    // What the 191-app survey found still unanswered once the string streams
    // above were in: the member extractions libstdc++ 4.2 keeps out of line
    // for int and short, the free operator>> and getline over a string, the
    // manipulators, the sentries, and the stream constructors that take a
    // streambuf. Each follows <istream.tcc> and <ostream.tcc>: the state bits
    // are set exactly where those set them, because a guest's read loop is
    // written around eof and fail and nothing else.
    auto fillOf = [&](uint32_t ios) -> char {
        if (ios && memory.regionEnd(ios) >= static_cast<uint64_t>(ios) + kIosSize &&
            memory.read<uint8_t>(ios + kIosFillInit)) {
            return static_cast<char>(memory.read<uint8_t>(ios + kIosFill));
        }
        return ' ';
    };
    // ios_base::failure, thrown the way the guest's own `throw` would: an
    // object behind a __cxa_exception header, its vptr and message, and a
    // jump into ___cxa_throw with the type and the destructor. The record and
    // the table are ObjCBridge's, beside the other standard exceptions.
    auto throwFailure = [&](const char* what) -> bool {
        const uint32_t base = heap_.alloc(kCxaPrefixSize + 8);
        const uint32_t vtable = objc.cxxRuntimeSymbol("__ZTVNSt8ios_base7failureE");
        const uint32_t tinfo = objc.cxxRuntimeSymbol("__ZTINSt8ios_base7failureE");
        if (!base || !vtable || !tinfo) {
            if (err) *err = std::string(what) + ": an ios_base::failure with nothing to throw";
            return false;
        }
        memset(memory.host(base), 0, kCxaPrefixSize + 8);
        const uint32_t obj = base + kCxaPrefixSize;
        memory.write<uint32_t>(obj, vtable + 8);
        if (!swrite(obj + 4, what)) return false;
        cpu.r[0] = obj;
        cpu.r[1] = tinfo;
        cpu.r[2] = interpreter.loaderRef().trapForSymbol("__ZNSt8ios_base7failureD1Ev");
        return call(kCxaThrowName, interpreter, objc, err);
    };
    // clear() and setstate() end in "and throw if the mask says so". *thrown
    // tells the caller that the guest is now somewhere else.
    constexpr uint32_t kIosExcept = 16;
    auto clearState = [&](uint32_t ios, uint32_t state, bool* thrown) -> bool {
        *thrown = false;
        if (!ios || memory.regionEnd(ios) < static_cast<uint64_t>(ios) + kIosSize) return true;
        if (!memory.isWritable(ios + kIosState)) return true;
        const uint32_t whole = iosWord(ios, kIosStreambuf) ? state : (state | kBadBit);
        memory.write<uint32_t>(ios + kIosState, whole);
        if (whole & iosWord(ios, kIosExcept)) {
            *thrown = true;
            return throwFailure("basic_ios::clear");
        }
        return true;
    };
    // A stream's flush, which the sentries owe a tied stream and std::endl
    // owes its own.
    auto flushStream = [&](uint32_t os) -> bool {
        if (!os) return true;
        if (const int which = standardStreamIndex(os); which >= 0) {
            flushStandardStream(which);
            return true;
        }
        const uint32_t sb = bufOfStream(os);
        if (CxxStreamBuf* st = bufState(sb)) {
            if (st->file) ::fflush(st->file);
            return true;
        }
        uint32_t out = 0;
        if (!sbVirtual(sb, kSlotSync, {}, &out)) return false;
        if (out == kEof) setState(iosOf(os), kBadBit);
        return true;
    };
    // Whether a stream's _M_tie names a stream this side can flush. The tie is
    // a word in the guest's own object, and one nobody set is whatever that
    // memory held: an address, not a stream. Flushing it found no buffer and
    // set badbit "in" it -- an OR of 1 into the word twenty bytes past
    // wherever its vptr's offset pointed, which for an object that starts with
    // an empty std::string is the object itself. So a tie is flushed only when
    // it is a stream this side built or registered, or a standard one.
    auto tieIsAStream = [&](uint32_t os) -> bool {
        return standardStreamIndex(os) >= 0 || cxx_ios_buf_.count(iosOf(os)) != 0;
    };
    // istream::sentry's constructor, as a function: flush the tie, skip
    // whitespace unless told not to, and answer whether the extraction may go
    // ahead -- setting failbit, and eofbit if that is why, when it may not.
    auto sentryIn = [&](uint32_t self, bool noskipws, bool* ok) -> bool {
        *ok = false;
        const uint32_t ios = iosOf(self);
        if (!ios) return true;
        if (iosWord(ios, kIosState) == 0) {
            if (const uint32_t tie = iosWord(ios, 112); tie && tieIsAStream(tie)) {
                if (!flushStream(tie)) return false;
            }
            if (!noskipws && (iosWord(ios, kIosFlags) & kFmtSkipws)) {
                const uint32_t sb = bufOfIos(ios);
                for (;;) {
                    uint32_t c = kEof;
                    if (!sbPeek(sb, &c)) return false;
                    if (c == kEof) {
                        setState(ios, kEofBit | kFailBit);
                        return true;
                    }
                    if (!isspace(static_cast<int>(c & 0xFF))) break;
                    if (!sbTake(sb, &c)) return false;
                }
            }
        }
        if (iosWord(ios, kIosState) == 0) *ok = true;
        else setState(ios, kFailBit);
        return true;
    };
    auto gcountSet = [&](uint32_t self, uint32_t n) {
        if (self && memory.regionEnd(self) >= static_cast<uint64_t>(self) + 8 &&
            memory.isWritable(self + kIsGcount))
            memory.write<uint32_t>(self + kIsGcount, n);
    };
    // A number out of a stream, as gcc 4.2's num_get reads one in the C
    // locale: the sentry, then the characters the grammar takes and no more,
    // the value written back only when the whole conversion succeeds, failbit
    // when it does not, and eofbit whenever the characters ran out. `kind` is
    // the type's mangled letter: l and x signed, m j t y p unsigned (p in
    // hexadecimal), s a short read as a long, b a bool, f d e real.
    auto readNumber = [&](uint32_t self, char kind, uint32_t slot) -> bool {
        bool ok = false;
        if (!sentryIn(self, false, &ok)) return false;
        if (!ok) return true;
        const uint32_t ios = iosOf(self);
        const uint32_t sb = bufOfIos(ios);
        const uint32_t flags = iosWord(ios, kIosFlags);
        const bool real = kind == 'd' || kind == 'f' || kind == 'e';
        const bool is_signed = kind == 'l' || kind == 'x' || kind == 's';
        uint32_t c = kEof;
        auto take = [&](std::string* into) -> bool {
            if (into) into->push_back(static_cast<char>(c & 0xFF));
            uint32_t gone = kEof;
            return sbTake(sb, &gone) && sbPeek(sb, &c);
        };
        if (!sbPeek(sb, &c)) return false;
        // The value goes back only when the whole conversion succeeds; gcc
        // 4.2's num_get leaves it alone otherwise, which predates writing 0.
        auto put = [&](uint64_t v, unsigned bytes) {
            if (!slot || memory.regionEnd(slot) < static_cast<uint64_t>(slot) + bytes) return;
            if (bytes == 1) memory.write<uint8_t>(slot, static_cast<uint8_t>(v));
            else if (bytes == 2) memory.write<uint16_t>(slot, static_cast<uint16_t>(v));
            else if (bytes == 4) memory.write<uint32_t>(slot, static_cast<uint32_t>(v));
            else {
                memory.write<uint32_t>(slot, static_cast<uint32_t>(v));
                memory.write<uint32_t>(slot + 4, static_cast<uint32_t>(v >> 32));
            }
        };
        uint32_t bits = 0;
        if (kind == 'b' && (flags & kFmtBoolalpha)) {
            // "true" or "false", a character at a time for as long as one of
            // them is still possible.
            std::string word;
            while (c != kEof) {
                word.push_back(static_cast<char>(c & 0xFF));
                const bool may_t = std::string("true").compare(0, word.size(), word) == 0;
                const bool may_f = std::string("false").compare(0, word.size(), word) == 0;
                if (!may_t && !may_f) { word.pop_back(); break; }
                if (!take(nullptr)) return false;
                if (word == "true" || word == "false") break;
            }
            if (word == "true") put(1, 1);
            else if (word == "false") put(0, 1);
            else bits |= kFailBit;
        } else {
            // The characters num_get takes, and no more: the stream is left on
            // the first one the grammar refused. A sign (only '+' for an
            // unsigned type, in gcc 4.2), then for an integer a 0x where the
            // base field allows hexadecimal and the digits of the base, and
            // for a real digits, a point and an exponent. void* is read in
            // hexadecimal whatever the flags say.
            std::string text;
            const uint32_t basef = kind == 'p' ? kFmtHex : flags & (kFmtHex | kFmtOct | kFmtDec);
            int base = real ? 10 : basef == kFmtHex ? 16 : basef == kFmtOct ? 8
                     : basef == kFmtDec ? 10 : 0;
            auto digit = [&](uint32_t d, int b) {
                if (d >= '0' && d <= '9') return static_cast<int>(d - '0') < b;
                return b == 16 && ((d >= 'a' && d <= 'f') || (d >= 'A' && d <= 'F'));
            };
            auto dec = [&](uint32_t d) { return d >= '0' && d <= '9'; };
            if (c == '+' || (c == '-' && (real || is_signed || kind == 'b'))) {
                if (!take(&text)) return false;
            }
            if (real) {
                while (dec(c)) if (!take(&text)) return false;
                if (c == '.') {
                    if (!take(&text)) return false;
                    while (dec(c)) if (!take(&text)) return false;
                }
                if ((c == 'e' || c == 'E') && text.find_first_of("0123456789") != std::string::npos) {
                    if (!take(&text)) return false;
                    if (c == '+' || c == '-') {
                        if (!take(&text)) return false;
                    }
                    while (dec(c)) if (!take(&text)) return false;
                }
            } else {
                if ((base == 0 || base == 16) && c == '0') {
                    if (!take(&text)) return false;
                    if (c == 'x' || c == 'X') {
                        if (!take(&text)) return false;
                        base = 16;
                    } else if (base == 0) {
                        base = 8;
                    }
                }
                if (base == 0) base = 10;
                while (c != kEof && digit(c, base)) if (!take(&text)) return false;
            }
            errno = 0;
            char* end = nullptr;
            const char* begin = text.c_str();
            if (real) {
                const double dv = ::strtod(begin, &end);
                if (!end || end == begin || errno == ERANGE) {
                    bits |= kFailBit;
                } else if (kind == 'f') {
                    const float f = static_cast<float>(dv);
                    uint32_t fb;
                    memcpy(&fb, &f, 4);
                    put(fb, 4);
                } else {
                    uint64_t db;  // a long double is a double here
                    memcpy(&db, &dv, 8);
                    put(db, 8);
                }
            } else if (is_signed || kind == 'b') {
                const long long v = ::strtoll(begin, &end, base);
                bool fits = end && end != begin && errno != ERANGE;
                if (kind != 'x') fits = fits && v >= INT32_MIN && v <= INT32_MAX;
                // A short and a bool are read as a long and then range
                // checked, which is how 4.2's operator>> defines both.
                if (kind == 's') fits = fits && v >= INT16_MIN && v <= INT16_MAX;
                if (kind == 'b') fits = fits && (v == 0 || v == 1);
                if (!fits) bits |= kFailBit;
                else put(static_cast<uint64_t>(v), kind == 'b' ? 1 : kind == 's' ? 2 : kind == 'x' ? 8 : 4);
            } else {
                const unsigned long long v = ::strtoull(begin, &end, base);
                const unsigned bytes = kind == 'y' ? 8 : kind == 't' ? 2 : 4;
                bool fits = end && end != begin && errno != ERANGE;
                if (bytes == 4) fits = fits && v <= UINT32_MAX;
                if (bytes == 2) fits = fits && v <= UINT16_MAX;
                if (!fits) bits |= kFailBit;
                else put(v, bytes);
            }
        }
        // num_get's last word: eofbit whenever the characters ran out, which
        // is how a caller tells "6000" read to its end from "6000x" -- a
        // guest's parser may take anything else as a failure.
        if (c == kEof) bits |= kEofBit;
        if (bits) setState(ios, bits);
        return true;
    };

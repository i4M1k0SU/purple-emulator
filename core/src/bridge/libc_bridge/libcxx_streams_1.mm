// Part of core/src/bridge/libc_bridge.mm: LibcBridge::libcxxStreams(), libc++'s iostreams: streambufs, streams and their formatting.
// ---- libc++ (std::__1) iostreams -------------------------------------------
//
// A second library, not a second spelling of the first. Three staged apps
// link /usr/lib/libc++.1.dylib; iOS still ships that library, but only for
// architectures a 32-bit guest is not, so the same reasoning as libstdc++'s
// applies -- every out-of-line member they name is this side's to supply.
//
// It is a smaller job than libstdc++'s was, and for a structural reason: these
// apps instantiate the string streams *in their own image*. A guest that
// defines basic_stringbuf, basic_ostringstream and basic_stringstream itself
// and constructs them inline imports only the base classes --
// basic_streambuf's constructor and its fourteen virtuals, ios_base's five
// out-of-line members, and basic_ostream's insertions. Nothing here builds a
// stream; everything here operates on an object the guest laid out.
//
// Every offset below was read out of such a guest's armv7 slice, which
// carries libc++'s headers compiled into it. Where each came from:
//
//   * basic_streambuf<char>. Its own basic_stringbuf::underflow
//     is the whole layout in fourteen instructions: `ldr r2, [r0, #0x18]` for
//     pptr, `ldr r1, [r0, #0x2c]` for __hm_, `ldrb [r0, #0x30]` for __mode_
//     tested against 8, `ldr r3, [r0, #0x10]` for egptr and `ldr r2, [r0, #0xc]`
//     for gptr -- which is libc++'s six buffer pointers at 8, 12, 16, 20, 24,
//     28 behind a vptr and a locale, and so 32 bytes for the whole. Its
//     seekoff reads eback at +8 and pbase at +0x14 and agrees.
//     Realm's own File::Streambuf, whose first member lands at +0x20,
//     agrees a third time.
//
//   * ios_base and basic_ios<char>. The guest's inlined
//     __put_character_sequence finds the basic_ios by loading
//     the vptr and taking the word twelve bytes in front of it -- the same
//     virtual-base convention libstdc++ uses -- and then reads __fill_ at
//     +0x4c, __fmtflags_ at +4 and __rdbuf_ at +0x18; further on it reads
//     __rdstate_ at +0x10 and ORs 5 into it for badbit|failbit. Its inlined
//     basic_ios::init writes 0 and -1 to the two words at +72
//     and +76, which are __tie_ and __fill_ -- and __fill_ at 76 is the same
//     number the first reading gives, from a different function. 72 for the
//     rest of ios_base is what <ios> declares between __rdbuf_ and __tie_ and
//     is the one number here that is arithmetic; the frame confirms it, the
//     ostringstream at sp+0x38 in that function ending at sp+0xc0, which is
//     136 = 4 + 52 + 80.
//
//   * The format flags. The same function does `and r0, r5, #0xb0` and
//     `cmp r0, #0x20` -- adjustfield and left -- which is the same numbering
//     libstdc++ uses and which the shims below already have constants for.
//     The state bits are the same too: badbit|failbit is the 5 above.
//
//   * seekdir and openmode. seekoff tests the mode against
//     0x18, which is in|out, and branches on the way being 0, 1 and 2 for
//     beg, cur and end.
//
//   * fpos<mbstate_t>, which the two seek virtuals return. seekoff's failure
//     path zeroes 128 bytes and then writes -1 into the two
//     words at +0x80 and +0x84 -- so the offset is a 64-bit field 128 bytes
//     in, behind a Darwin mbstate_t, and the whole is 136 bytes returned
//     through a hidden pointer.
//
// What is deliberately *not* here is at the bottom of this function, with the
// reason for each.
bool LibcBridge::libcxxStreams(const std::string& sym, Interpreter& interpreter,
                               ObjCBridge& objc, std::string* err, bool* ok) {
    *ok = true;
    // libc++'s own names and the two thunk spellings that belong to them.
    // Written as four compares of a whole statement rather than as a guard on
    // this function's body, because this chain names what it answers one
    // symbol at a time and falls out of the bottom: a name under these
    // prefixes that is not below is not answered here.
    const bool mine = sym.compare(0, 10, "__ZNSt3__1") == 0 ||
                      sym.compare(0, 11, "__ZNKSt3__1") == 0 ||
                      sym.compare(0, 18, "__ZTv0_n12_NSt3__1") == 0 ||
                      sym.compare(0, 15, "__ZThn8_NSt3__1") == 0;
    if (!mine) return false;

    GuestMemory& memory = *heap_.memory();
    CpuState& cpu = interpreter.cpu();
    Args a(cpu, memory);

    // ---- where the pieces sit. Every one of these is read out of a guest;
    // see the block comment above for which instruction gives which.
    // The six buffer pointers run eback, gptr, egptr, pbase, pptr, epptr from
    // +8; only the four a shim below moves are named, because an unread
    // constant is one nothing checks.
    constexpr uint32_t kSbLoc = 4;
    constexpr uint32_t kSbGptr = 12, kSbEgptr = 16;
    constexpr uint32_t kSbPptr = 24, kSbEpptr = 28;
    constexpr uint32_t kSbSize = 32;
    constexpr uint32_t kIosFlags = 4, kIosPrecision = 8, kIosWidth = 12;
    constexpr uint32_t kIosState = 16, kIosExcept = 20, kIosRdbuf = 24;
    constexpr uint32_t kIosLoc = 28, kIosTie = 72, kIosFill = 76;
    // ios_base ends where __tie_ begins; basic_ios<char> is that and its own
    // two members. The two are kept apart because ios_base::init is
    // ios_base's, and writing over the two fields past it would be writing
    // over whatever follows an ios_base that is not inside a basic_ios.
    constexpr uint32_t kIosBaseSize = kIosTie;
    constexpr uint32_t kIosSize = 80;
    // basic_istream's own field, immediately behind its vptr.
    constexpr uint32_t kIsGcount = 4;
    // The sentry basic_ostream's formatted output functions build: a bool and
    // a reference to the stream. A guest's inlined __put_character_sequence
    // constructs one at sp+0x1c and then reads sp+0x1c as a byte, which is
    // __ok_; __os_ is the other member <ostream> declares.
    constexpr uint32_t kSentryOk = 0, kSentryOs = 4;
    // fpos<mbstate_t>: a Darwin mbstate_t and then the offset.
    constexpr uint32_t kPosSize = 136, kPosOff = 128;
    // The slots a shim dispatches through, from the address point. The order
    // is the one the linker wrote into a guest's own two derived tables.
    constexpr uint32_t kSlotSync = 6, kSlotUnderflow = 9;
    constexpr uint32_t kSlotUflow = 10, kSlotXsputn = 12, kSlotOverflow = 13;
    // The state bits and the format flags, both attested above.
    constexpr uint32_t kBadBit = 1, kEofBit = 2, kFailBit = 4;
    constexpr uint32_t kFmtBoolalpha = 0x0001;
    constexpr uint32_t kFmtDec = 0x0002, kFmtHex = 0x0008, kFmtOct = 0x0040;
    constexpr uint32_t kFmtLeft = 0x0020, kFmtShowbase = 0x0200;
    constexpr uint32_t kFmtSkipws = 0x1000, kFmtUnitbuf = 0x2000;
    constexpr uint32_t kFmtUppercase = 0x4000;
    constexpr uint32_t kEof = 0xFFFFFFFFu;

    // Every read and write below goes through these. Bridge code runs with the
    // guest fault handler disarmed, so an address the guest got wrong has to
    // be turned away here or it takes the host with it.
    auto fits = [&](uint32_t at, uint32_t n) {
        return at && memory.regionEnd(at) >= static_cast<uint64_t>(at) + n;
    };
    auto word = [&](uint32_t at, uint32_t off) -> uint32_t {
        return fits(at, off + 4) ? memory.read<uint32_t>(at + off) : 0;
    };
    // Writable, not merely mapped: see GuestMemory::isWritable and setState in
    // the libstdc++ block below. A guest __TEXT page is mapped and read-only,
    // and a write there is a bus error the disarmed handler cannot turn into a
    // guest fault.
    auto put = [&](uint32_t at, uint32_t off, uint32_t v) {
        if (fits(at, off + 4) && memory.isWritable(at + off) &&
            memory.isWritable(at + off + 3)) {
            memory.write<uint32_t>(at + off, v);
        }
    };
    // The basic_ios behind an ostream or istream `this`, read the way the
    // guest's own inlined code reads it: load the vptr, take the word three
    // words in front of it, add.
    auto iosOf = [&](uint32_t self) -> uint32_t {
        const uint32_t vptr = word(self, 0);
        if (vptr < 12 || !fits(vptr - 12, 4)) return 0;
        const uint32_t at = self + memory.read<uint32_t>(vptr - 12);
        // A vptr that is not a vtable's gives an offset that is not an offset,
        // and every field read below would then be somewhere else entirely.
        // Nothing downstream of here can tell the difference, so it is told
        // here: no basic_ios rather than one at an address arithmetic
        // invented.
        return fits(at, kIosSize) ? at : 0;
    };
    auto rdbufOf = [&](uint32_t ios) { return word(ios, kIosRdbuf); };
    auto stateOf = [&](uint32_t ios) { return word(ios, kIosState); };
    auto goodOf = [&](uint32_t ios) { return ios && stateOf(ios) == 0; };
    auto setstate = [&](uint32_t ios, uint32_t bits) {
        put(ios, kIosState, stateOf(ios) | bits);
    };
    // The fill character, with the rule the guest's own inlined fill() uses:
    // EOF means "not chosen yet", and in the C locale widening a space gives a
    // space.
    auto fillOf = [&](uint32_t ios) -> char {
        const uint32_t f = word(ios, kIosFill);
        return f == kEof ? ' ' : static_cast<char>(f & 0xFF);
    };

    // One of a streambuf's own virtuals, whoever wrote it. A slot holding one
    // of this side's traps is basic_streambuf's own default and is answered
    // here rather than entered; anything else is guest code -- a guest's own
    // stringbuf can override five slots and Realm's File::Streambuf three, and
    // those are the ones that have to be called back into.
    auto guestSlot = [&](uint32_t sb, uint32_t slot) -> uint32_t {
        const uint32_t vptr = word(sb, 0);
        if (!vptr || !fits(vptr, slot * 4 + 4)) return 0;
        const uint32_t fn = memory.read<uint32_t>(vptr + slot * 4);
        return (!fn || Loader::isTrap(fn)) ? 0 : fn;
    };
    auto callSlot = [&](uint32_t fn, std::vector<uint32_t> args,
                        uint32_t* out) -> bool {
        uint64_t r = 0;
        std::string why;
        if (!objc.callGuestPointer(fn, args, {}, &r, &why)) {
            if (err) *err = "a guest streambuf's own virtual: " + why;
            return false;
        }
        *out = static_cast<uint32_t>(r);
        return true;
    };

    // basic_streambuf's own defaults, which are also what a shim answers when
    // the guest's class inherited the slot.
    //
    // uflow() is underflow() and then a bump, and the base's underflow is eof
    // -- so a class that overrode neither can no more be read from here than
    // it could under the real library.
    auto baseUflow = [&](uint32_t sb, uint32_t* out) -> bool {
        *out = kEof;
        if (const uint32_t fn = guestSlot(sb, kSlotUnderflow)) {
            if (!callSlot(fn, {sb}, out)) return false;
        }
        if (*out != kEof) {
            const uint32_t g = word(sb, kSbGptr);
            if (g && g < word(sb, kSbEgptr)) put(sb, kSbGptr, g + 1);
        }
        return true;
    };
    // sbumpc: one character out of the get area, or through the class's own
    // uflow when it has one. Dispatched rather than assumed, because uflow is
    // a slot a guest class may fill -- the stringbuf a guest instantiates
    // leaves it inherited and Realm's File::Streambuf does too, but a class
    // that filled it would otherwise be read past.
    auto sbumpc = [&](uint32_t sb, uint32_t* out) -> bool {
        const uint32_t g = word(sb, kSbGptr), e = word(sb, kSbEgptr);
        if (g && g < e && fits(g, 1)) {
            *out = memory.read<uint8_t>(g);
            put(sb, kSbGptr, g + 1);
            return true;
        }
        if (const uint32_t fn = guestSlot(sb, kSlotUflow)) {
            return callSlot(fn, {sb}, out);
        }
        return baseUflow(sb, out);
    };
    auto defaultXsputn = [&](uint32_t sb, const char* s, size_t n,
                             size_t* wrote) -> bool {
        // Fill the put area while there is room, and hand the rest to
        // overflow() one character at a time. <streambuf>'s own words.
        *wrote = 0;
        while (*wrote < n) {
            const uint32_t p = word(sb, kSbPptr), e = word(sb, kSbEpptr);
            if (p && p < e) {
                size_t room = std::min<size_t>(n - *wrote, e - p);
                if (!fits(p, static_cast<uint32_t>(room))) return true;
                memory.writeBytes(p, s + *wrote, room);
                put(sb, kSbPptr, p + static_cast<uint32_t>(room));
                *wrote += room;
                continue;
            }
            const uint32_t fn = guestSlot(sb, kSlotOverflow);
            if (!fn) return true;  // the base's overflow, which fails
            uint32_t got = 0;
            if (!callSlot(fn, {sb, static_cast<uint8_t>(s[*wrote])}, &got))
                return false;
            if (got == kEof) return true;
            ++*wrote;
        }
        return true;
    };
    auto defaultXsgetn = [&](uint32_t sb, uint32_t dst, size_t n,
                             size_t* got) -> bool {
        *got = 0;
        while (*got < n) {
            const uint32_t g = word(sb, kSbGptr), e = word(sb, kSbEgptr);
            if (g && g < e) {
                size_t have = std::min<size_t>(n - *got, e - g);
                if (!fits(g, static_cast<uint32_t>(have)) ||
                    !fits(dst + static_cast<uint32_t>(*got),
                          static_cast<uint32_t>(have)))
                    return true;
                memory.writeBytes(dst + static_cast<uint32_t>(*got),
                               memory.host(g), have);
                put(sb, kSbGptr, g + static_cast<uint32_t>(have));
                *got += have;
                continue;
            }
            uint32_t c = 0;
            if (!sbumpc(sb, &c)) return false;
            if (c == kEof) return true;
            if (!fits(dst + static_cast<uint32_t>(*got), 1)) return true;
            memory.write<uint8_t>(dst + static_cast<uint32_t>(*got),
                               static_cast<uint8_t>(c));
            ++*got;
        }
        return true;
    };
    // sputn, which goes through the guest's xsputn when it has one. The
    // libstdc++ block above this reaches for the default directly and says so
    // as a limitation; there is no reason to repeat it here, because the slot
    // is in the same place and asking it costs one load.
    auto sputn = [&](uint32_t sb, const std::string& body,
                     size_t* wrote) -> bool {
        *wrote = 0;
        if (!sb || body.empty()) return true;
        // cout, cerr and clog: the host's log, a line at a time.
        if (const auto std_it = cxx_std_bufs_.find(sb); std_it != cxx_std_bufs_.end()) {
            std::string& line = cxx_std_line_[std_it->second];
            for (char c : body) {
                if (c == '\n') {
                    if (++std_stream_lines_ <= 2000)
                        NSLog(@"ios32: guest std::__1 stream %d: %s", std_it->second, line.c_str());
                    line.clear();
                } else if (line.size() < 4096) {
                    line.push_back(c);
                }
            }
            *wrote = body.size();
            return true;
        }
        if (const uint32_t fn = guestSlot(sb, kSlotXsputn)) {
            const uint32_t buf = heap_.alloc(static_cast<uint32_t>(body.size()));
            if (!buf) {
                if (err) *err = "out of guest heap streaming characters out";
                return false;
            }
            memory.writeBytes(buf, body.data(), body.size());
            uint32_t n = 0;
            const bool went =
                callSlot(fn, {sb, buf, static_cast<uint32_t>(body.size())}, &n);
            heap_.free(buf);
            if (!went) return false;
            *wrote = n > body.size() ? body.size() : n;
            return true;
        }
        return defaultXsputn(sb, body.data(), body.size(), wrote);
    };
    // An insertion, with the padding every *formatted* output function owes:
    // pad to width() with fill(), write, and put the width back to zero.
    // write() and put() are unformatted and do none of that, which is why they
    // call sputn directly.
    auto insert = [&](uint32_t self, const std::string& body) -> bool {
        const uint32_t ios = iosOf(self);
        const uint32_t sb = rdbufOf(ios);
        if (!sb) { setstate(ios, kBadBit); return true; }
        const int32_t width = static_cast<int32_t>(word(ios, kIosWidth));
        std::string out = body;
        if (width > 0 && static_cast<size_t>(width) > out.size()) {
            const std::string pad(static_cast<size_t>(width) - out.size(),
                                  fillOf(ios));
            // right is the default; internal, which would put the pad after a
            // sign, is not honoured and a number that asked for it is padded
            // on the left like any other.
            out = (word(ios, kIosFlags) & kFmtLeft) ? out + pad : pad + out;
        }
        if (width) put(ios, kIosWidth, 0);
        size_t wrote = 0;
        if (!sputn(sb, out, &wrote)) return false;
        if (wrote != out.size()) setstate(ios, kBadBit);
        return true;
    };
    // A number in the base the stream is set to. The magnitude and the sign
    // arrive separately because the caller is the half that knows the type's
    // width and whether it was signed at all.
    auto number = [&](uint32_t ios, uint64_t v, bool negative) -> std::string {
        const uint32_t flags = word(ios, kIosFlags);
        const char* digits = (flags & kFmtUppercase) ? "0123456789ABCDEF"
                                                     : "0123456789abcdef";
        unsigned base = (flags & kFmtHex) ? 16 : (flags & kFmtOct) ? 8 : 10;
        std::string out;
        do {
            out.insert(out.begin(), digits[v % base]);
            v /= base;
        } while (v);
        if (flags & kFmtShowbase) {
            if (base == 16) out.insert(0, (flags & kFmtUppercase) ? "0X" : "0x");
            else if (base == 8 && out[0] != '0') out.insert(0, "0");
        }
        if (negative) out.insert(out.begin(), '-');
        return out;
    };
    // clear() and __set_badbit_and_consider_rethrow both end in "and throw if
    // the mask says so". Nothing here can throw an ios_base::failure into the
    // guest, so a mask that would fire is refused by name rather than
    // silently not honoured: a guest that installed one and gets no throw is
    // being answered wrongly, which is the outcome this file exists to avoid.
    auto obeyMask = [&](uint32_t ios, uint32_t state, const char* what) -> bool {
        if (!(state & word(ios, kIosExcept))) return true;
        if (err) {
            *err = std::string(what) +
                   ": the guest set ios_base::exceptions and this side cannot "
                   "throw an ios_base::failure into it";
        }
        return false;
    };

    // ---- basic_streambuf<char>
    if (sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEEC1Ev" ||
        sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEEC2Ev") {
        // Six null buffer pointers and a locale, which is what <streambuf>'s
        // own constructor leaves. The vptr is written too and then overwritten
        // by the derived constructor a few instructions later, so writing it
        // here is what the real one does rather than a claim about the object's
        // class.
        const uint32_t self = a.next();
        if (!fits(self, kSbSize)) {
            if (err) *err = "std::__1::streambuf::streambuf on unmapped memory";
            return true;
        }
        memset(memory.host(self), 0, kSbSize);
        memory.write<uint32_t>(self + kSbLoc, 0);
        return true;
    }
    if (sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEED0Ev" ||
        sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEED1Ev" ||
        sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEED2Ev") {
        const uint32_t self = a.next();
        if (sym[sym.size() - 3] == '0') heap_.free(self);
        return true;
    }
    // The base's imbue and setbuf, which do nothing and answer `this`.
    if (sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE5imbueERKNS_6localeE") {
        a.next();
        return true;
    }
    if (sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE6setbufEPci") {
        const uint32_t self = a.next();
        ret32(cpu, self);
        return true;
    }
    // The buffer behind cout, cerr, clog and wcout, which is this side's own
    // __stdoutbuf: its put area is always empty, so a guest's inline sputc
    // finds no room and calls overflow, and its inline sputn calls xsputn,
    // both through the vtable rather than through anything named above.
    // A logger that writes a character at a time reaches overflow with its
    // first one. The characters join the line sputn keeps for that stream; a
    // wide one is narrowed, a character this log cannot show becoming '?'.
    // "__ZNSt3__111__stdoutbufI", then c or w, then E and the member.
    if (sym.size() > 26 && sym.compare(0, 24, "__ZNSt3__111__stdoutbufI") == 0 && sym[25] == 'E') {
        const bool wide = sym[24] == 'w';
        const std::string member = sym.substr(26);
        auto toLog = [&](uint32_t self, const std::string& text) {
            size_t wrote = 0;
            if (cxx_std_bufs_.count(self)) sputn(self, text, &wrote);
        };
        auto narrow = [](uint32_t c) { return c < 0x80 ? static_cast<char>(c) : '?'; };
        if (member == "8overflowEi") {
            const uint32_t self = a.next(), c = a.next();
            if (c == kEof) {
                ret32(cpu, 0);  // not_eof(eof)
                return true;
            }
            toLog(self, std::string(1, wide ? narrow(c) : static_cast<char>(c)));
            ret32(cpu, c);
            return true;
        }
        if (member == "6xsputnEPKci" || member == "6xsputnEPKwi") {
            const uint32_t self = a.next(), src = a.next();
            const int32_t n = static_cast<int32_t>(a.next());
            const uint32_t width = wide ? 4u : 1u;
            if (n > 0) {
                if (!fits(src, static_cast<uint32_t>(n) * width)) {
                    if (err) *err = "std::__1::__stdoutbuf::xsputn from unmapped memory";
                    *ok = false;
                    return true;
                }
                std::string text;
                text.reserve(static_cast<size_t>(n));
                for (int32_t i = 0; i < n; ++i) {
                    text.push_back(wide ? narrow(memory.read<uint32_t>(src + 4 * i))
                                        : static_cast<char>(memory.read<uint8_t>(src + i)));
                }
                toLog(self, text);
            }
            ret32(cpu, static_cast<uint32_t>(n > 0 ? n : 0));
            return true;
        }
        if (member == "4syncEv") {
            a.next();
            ret32(cpu, 0);
            return true;
        }
        // Destroyed only by a guest that destroys the standard streams, which
        // own them; there is nothing of this side's in one to give back.
        if (member == "D1Ev" || member == "D0Ev") {
            ret32(cpu, a.next());
            return true;
        }
    }
    // sync and showmanyc: zero, which is "nothing to do" and "nothing known
    // to be available".
    if (sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE4syncEv" ||
        sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE9showmanycEv") {
        a.next();
        ret32(cpu, 0);
        return true;
    }
    // underflow, pbackfail and overflow: eof, which is the base's answer and
    // the reason a streambuf with no override can be neither read nor written.
    if (sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE9underflowEv" ||
        sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE9pbackfailEi" ||
        sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE8overflowEi") {
        a.next();
        ret32(cpu, kEof);
        return true;
    }
    if (sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE5uflowEv") {
        const uint32_t self = a.next();
        uint32_t got = 0;
        if (!baseUflow(self, &got)) { *ok = false; return true; }
        ret32(cpu, got);
        return true;
    }
    if (sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE6xsputnEPKci") {
        const uint32_t self = a.next(), src = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        size_t wrote = 0;
        if (n > 0) {
            if (!fits(src, static_cast<uint32_t>(n))) {
                if (err) *err = "std::__1::streambuf::xsputn from unmapped memory";
                *ok = false;
                return true;
            }
            if (!defaultXsputn(self, reinterpret_cast<const char*>(memory.host(src)),
                               static_cast<size_t>(n), &wrote)) {
                *ok = false;
                return true;
            }
        }
        ret32(cpu, static_cast<uint32_t>(wrote));
        return true;
    }
    if (sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE6xsgetnEPci") {
        const uint32_t self = a.next(), dst = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        size_t got = 0;
        if (n > 0 && !defaultXsgetn(self, dst, static_cast<size_t>(n), &got)) {
            *ok = false;
            return true;
        }
        ret32(cpu, static_cast<uint32_t>(got));
        return true;
    }
    // The two seeks, which the base refuses. The answer is a pos_type built
    // from off_type(-1) and returned through the hidden pointer the caller
    // brought: 136 bytes, of which the last two words are the offset.
    if (sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE7seekoffExNS_8ios_base7seekdirEj" ||
        sym == "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE7seekposENS_4fposI11__mbstate_tEEj") {
        const uint32_t out = a.next();
        if (out && fits(out, kPosSize)) {
            memset(memory.host(out), 0, kPosSize);
            memory.write<uint32_t>(out + kPosOff, kEof);
            memory.write<uint32_t>(out + kPosOff + 4, kEof);
        }
        ret32(cpu, out);
        return true;
    }

    // ---- ios_base and basic_ios<char>
    if (sym == "__ZNSt3__18ios_base4initEPv") {
        // <ios>'s own init, field for field. The guest's inlined
        // basic_ios::init writes __tie_ and __fill_ itself immediately after
        // calling this, so those two are deliberately left
        // alone here.
        const uint32_t self = a.next(), sb = a.next();
        if (!fits(self, kIosBaseSize)) {
            if (err) *err = "std::__1::ios_base::init on unmapped memory";
            return true;
        }
        memset(memory.host(self) + 4, 0, kIosBaseSize - 4);
        memory.write<uint32_t>(self + kIosRdbuf, sb);
        memory.write<uint32_t>(self + kIosState, sb ? 0u : kBadBit);
        memory.write<uint32_t>(self + kIosFlags, kFmtSkipws | kFmtDec);
        memory.write<uint32_t>(self + kIosPrecision, 6);
        memory.write<uint32_t>(self + kIosWidth, 0);
        memory.write<uint32_t>(self + kIosLoc, 0);
        return true;
    }
    if (sym == "__ZNSt3__18ios_base5clearEj") {
        const uint32_t self = a.next(), state = a.next();
        const uint32_t whole = word(self, kIosRdbuf) ? state : (state | kBadBit);
        put(self, kIosState, whole);
        if (!obeyMask(self, whole, "std::__1::ios_base::clear")) *ok = false;
        return true;
    }
    if (sym == "__ZNSt3__18ios_base33__set_badbit_and_consider_rethrowEv") {
        const uint32_t self = a.next();
        const uint32_t whole = stateOf(self) | kBadBit;
        put(self, kIosState, whole);
        if (!obeyMask(self, kBadBit,
                      "std::__1::ios_base::__set_badbit_and_consider_rethrow"))
            *ok = false;
        return true;
    }
    if (sym == "__ZNSt3__18ios_base5imbueERKNS_6localeE") {
        // The locale word, kept where the guest can read it back. There is one
        // locale here and its representation is a null word, so this is
        // storage rather than a change of behaviour -- see the refusal note at
        // the bottom.
        const uint32_t out = a.next(), self = a.next(), loc = a.next();
        const uint32_t was = word(self, kIosLoc);
        put(self, kIosLoc, word(loc, 0));
        if (out && fits(out, 4)) memory.write<uint32_t>(out, was);
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNKSt3__18ios_base6getlocEv") {
        const uint32_t out = a.next(), self = a.next();
        if (out && fits(out, 4)) memory.write<uint32_t>(out, word(self, kIosLoc));
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSt3__19basic_iosIcNS_11char_traitsIcEEED0Ev" ||
        sym == "__ZNSt3__19basic_iosIcNS_11char_traitsIcEEED1Ev" ||
        sym == "__ZNSt3__19basic_iosIcNS_11char_traitsIcEEED2Ev" ||
        sym == "__ZNSt3__18ios_baseD0Ev" || sym == "__ZNSt3__18ios_baseD1Ev" ||
        sym == "__ZNSt3__18ios_baseD2Ev") {
        // The callbacks, the iarray and the parray are the only things
        // ~ios_base frees. init() leaves them null and copyfmt makes copies of
        // another stream's; the streambuf belongs to whoever made it.
        const uint32_t self = a.next();
        if (sym.find("8ios_base") != std::string::npos ||
            sym.find("9basic_ios") != std::string::npos) {
            for (const uint32_t at : {32u, 36u, 48u, 60u}) {
                if (const uint32_t block = word(self, at)) {
                    heap_.free(block);
                    put(self, at, 0);
                }
            }
        }
        if (sym[sym.size() - 3] == '0') heap_.free(self);
        return true;
    }

    if (sym == "__ZNKSt3__15ctypeIcE8do_widenEc") {
        // Slot seven of the facet above, which is the one the guest's inlined
        // fill() calls with a space. The C locale's widen is the identity.
        a.next();
        ret32(cpu, a.next() & 0xFF);
        return true;
    }

    // ---- basic_ostream<char>
    //
    // The destructors first. ~basic_ostream has nothing of its own to give up
    // -- the streambuf belongs to whoever made it -- so D1 and D2 differ only
    // in whether the virtual base goes too, which here is nothing either way,
    // and D0 is D1 and a delete out of the guest's own heap.
    if (sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEED0Ev" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEED1Ev" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEED2Ev" ||
        sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEED0Ev" ||
        sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEED1Ev" ||
        sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEED2Ev" ||
        sym == "__ZNSt3__114basic_iostreamIcNS_11char_traitsIcEEED0Ev" ||
        sym == "__ZNSt3__114basic_iostreamIcNS_11char_traitsIcEEED1Ev" ||
        sym == "__ZNSt3__114basic_iostreamIcNS_11char_traitsIcEEED2Ev") {
        const uint32_t self = a.next();
        if (sym[sym.size() - 3] == '0') heap_.free(self);
        return true;
    }
    // The thunks, which exist only as vtable entries. `this` arrives as some
    // other subobject and the thunk's own name says how to get back: v0_n12 is
    // "add the word twelve bytes in front of the vptr", which is the
    // virtual-base offset the tables carry as a negative number; Thn8_ is the
    // plain non-virtual kind, on the ostream half of an iostream.
    if (sym == "__ZTv0_n12_NSt3__113basic_ostreamIcNS_11char_traitsIcEEED1Ev" ||
        sym == "__ZTv0_n12_NSt3__113basic_ostreamIcNS_11char_traitsIcEEED0Ev" ||
        sym == "__ZTv0_n12_NSt3__113basic_istreamIcNS_11char_traitsIcEEED1Ev" ||
        sym == "__ZTv0_n12_NSt3__113basic_istreamIcNS_11char_traitsIcEEED0Ev" ||
        sym == "__ZTv0_n12_NSt3__114basic_iostreamIcNS_11char_traitsIcEEED1Ev" ||
        sym == "__ZTv0_n12_NSt3__114basic_iostreamIcNS_11char_traitsIcEEED0Ev" ||
        sym == "__ZThn8_NSt3__114basic_iostreamIcNS_11char_traitsIcEEED1Ev" ||
        sym == "__ZThn8_NSt3__114basic_iostreamIcNS_11char_traitsIcEEED0Ev") {
        const uint32_t arrived = a.next();
        const bool fixed = sym.compare(0, 8, "__ZThn8_") == 0;
        uint32_t self = arrived;
        if (fixed) {
            self = arrived - 8;
        } else {
            const uint32_t vptr = word(arrived, 0);
            if (vptr >= 12 && fits(vptr - 12, 4))
                self = arrived + memory.read<uint32_t>(vptr - 12);
        }
        if (sym[sym.size() - 3] == '0') heap_.free(self);
        return true;
    }
    if (sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE6sentryC1ERS3_" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE6sentryC2ERS3_") {
        // "If good(), flush the tied stream and record that the insertion may
        // go ahead." <ostream>'s own three lines. init() leaves __tie_ null
        // and neither app sets one, so the flush is written for the case
        // rather than measured in it -- but a tie that was set and never
        // flushed would interleave two streams' characters, which is the one
        // thing tie() exists to prevent.
        const uint32_t self = a.next(), os = a.next();
        const uint32_t ios = iosOf(os);
        const bool good = goodOf(ios);
        if (fits(self, 8)) {
            memory.write<uint8_t>(self + kSentryOk, good ? 1 : 0);
            memory.write<uint32_t>(self + kSentryOs, os);
        }
        if (good) {
            const uint32_t tied_sb = rdbufOf(iosOf(word(ios, kIosTie)));
            if (const uint32_t fn = tied_sb ? guestSlot(tied_sb, kSlotSync) : 0) {
                uint32_t r = 0;
                if (!callSlot(fn, {tied_sb}, &r)) { *ok = false; return true; }
            }
        }
        return true;
    }
    if (sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE6sentryD1Ev" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE6sentryD2Ev") {
        // ~sentry syncs the buffer, but only for a stream that asked for it
        // with unitbuf. Everything else about it -- the uncaught_exception
        // test -- decides whether to *skip* the sync, so not syncing is never
        // the wrong side of it.
        const uint32_t self = a.next();
        const uint32_t os = word(self, kSentryOs);
        const uint32_t ios = iosOf(os);
        const uint32_t sb = rdbufOf(ios);
        if (sb && goodOf(ios) && (word(ios, kIosFlags) & kFmtUnitbuf)) {
            if (const uint32_t fn = guestSlot(sb, kSlotSync)) {
                uint32_t r = 0;
                if (!callSlot(fn, {sb}, &r)) { *ok = false; return true; }
                if (r == kEof) setstate(ios, kBadBit);
            }
        }
        return true;
    }
    if (sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE5writeEPKci") {
        // Unformatted: no padding, and the width is left where it is.
        const uint32_t self = a.next(), src = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        const uint32_t ios = iosOf(self);
        if (goodOf(ios) && n > 0) {
            if (!fits(src, static_cast<uint32_t>(n))) {
                if (err) *err = "std::__1::ostream::write from unmapped memory";
                *ok = false;
                return true;
            }
            size_t wrote = 0;
            const std::string body(reinterpret_cast<const char*>(memory.host(src)),
                                   static_cast<size_t>(n));
            if (!sputn(rdbufOf(ios), body, &wrote)) { *ok = false; return true; }
            if (wrote != body.size()) setstate(ios, kBadBit);
        }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE3putEc") {
        const uint32_t self = a.next();
        const char c = static_cast<char>(a.next() & 0xFF);
        const uint32_t ios = iosOf(self);
        if (goodOf(ios)) {
            size_t wrote = 0;
            if (!sputn(rdbufOf(ios), std::string(1, c), &wrote)) {
                *ok = false;
                return true;
            }
            if (wrote != 1) setstate(ios, kBadBit);
        }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE5flushEv") {
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        const uint32_t sb = rdbufOf(ios);
        if (const auto std_it = cxx_std_bufs_.find(sb); std_it != cxx_std_bufs_.end()) {
            std::string& line = cxx_std_line_[std_it->second];
            if (!line.empty() && ++std_stream_lines_ <= 2000)
                NSLog(@"ios32: guest std::__1 stream %d: %s", std_it->second, line.c_str());
            line.clear();
        } else if (sb) {
            if (const uint32_t fn = guestSlot(sb, kSlotSync)) {
                uint32_t r = 0;
                if (!callSlot(fn, {sb}, &r)) { *ok = false; return true; }
                if (r == kEof) setstate(ios, kBadBit);
            }
        }
        ret32(cpu, self);
        return true;
    }
    // The integer insertions. libc++ writes these through a num_put facet and
    // this side has no facets, so the formatting is done here from the same
    // three pieces of ios_base state the facet would have read: the base
    // field, the width and the fill. A guest that set none of them gets
    // decimal, because init() above writes dec itself.
    if (sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEb" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEs" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEt" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEi" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEj" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEl" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEm" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEx" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEy") {
        // Which type it was is the last letter of the mangling, and the nine
        // are spelled out above rather than matched by prefix so that the
        // list of what this answers is the list of names it names -- which is
        // also what tools/census.py reads.
        const char which = sym[sym.size() - 1];
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        bool known = true;
        uint64_t magnitude = 0;
        bool negative = false;
        std::string body;
        // The magnitude is taken as an unsigned complement rather than by
        // negating: the most negative value of either width has no positive
        // form to negate into.
        switch (which) {
            case 'b': {
                const bool v = (a.next() & 0xFF) != 0;
                const bool words = (word(ios, kIosFlags) & kFmtBoolalpha) != 0;
                body = words ? (v ? "true" : "false") : (v ? "1" : "0");
                break;
            }
            case 's': case 'i': case 'l': {
                const int32_t v = static_cast<int32_t>(a.next());
                negative = v < 0;
                const uint64_t u = static_cast<uint64_t>(static_cast<int64_t>(v));
                magnitude = negative ? ~u + 1 : u;
                break;
            }
            case 't': case 'j': case 'm': magnitude = a.next(); break;
            case 'x': {
                const uint64_t u = a.next64();
                negative = (u >> 63) != 0;
                magnitude = negative ? ~u + 1 : u;
                break;
            }
            case 'y': magnitude = a.next64(); break;
            default: known = false; break;
        }
        (void)known;
        if (body.empty()) body = number(ios, magnitude, negative);
        if (goodOf(ios) && !insert(self, body)) { *ok = false; return true; }
        ret32(cpu, self);
        return true;
    }

    // ---- basic_istream<char>, of which a staged guest names two members
    if (sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE3getEv" ||
        sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE4peekEv") {
        const bool taking = sym.find("3getEv") != std::string::npos;
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        uint32_t c = kEof;
        put(self, kIsGcount, 0);
        if (goodOf(ios)) {
            const uint32_t sb = rdbufOf(ios);
            if (taking) {
                if (!sbumpc(sb, &c)) { *ok = false; return true; }
                if (c == kEof) setstate(ios, kFailBit | kEofBit);
                else put(self, kIsGcount, 1);
            } else {
                const uint32_t g = word(sb, kSbGptr), e = word(sb, kSbEgptr);
                if (g && g < e && fits(g, 1)) {
                    c = memory.read<uint8_t>(g);
                } else if (const uint32_t fn = guestSlot(sb, kSlotUnderflow)) {
                    if (!callSlot(fn, {sb}, &c)) { *ok = false; return true; }
                }
                if (c == kEof) setstate(ios, kEofBit);
            }
        }
        ret32(cpu, c);
        return true;
    }

    // putback(c) and unget(), libc++'s way: eofbit cleared first, a sentry
    // that skips nothing, the character handed back to the buffer -- by
    // stepping gptr back over it where the one behind gptr is that character
    // (unget takes whatever is there), and otherwise through the buffer's
    // pbackfail -- and badbit where neither takes it. gcount is zero after
    // both. A tokenizer that reads one character too far is what calls them.
    if (sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE7putbackEc" ||
        sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE5ungetEv") {
        constexpr uint32_t kSbEback = 8, kSlotPbackfail = 11;
        const bool back = sym.find("7putbackEc") != std::string::npos;
        const uint32_t self = a.next();
        const uint32_t c = back ? (a.next() & 0xFF) : kEof;
        const uint32_t ios = iosOf(self);
        put(self, kIsGcount, 0);
        if (ios) {
            put(ios, kIosState, stateOf(ios) & ~kEofBit);
            if (!goodOf(ios)) {
                setstate(ios, kFailBit);
            } else {
                const uint32_t sb = rdbufOf(ios);
                uint32_t got = kEof;
                if (sb) {
                    const uint32_t eb = word(sb, kSbEback), g = word(sb, kSbGptr);
                    if (eb && eb < g && fits(g - 1, 1) &&
                        (!back || memory.read<uint8_t>(g - 1) == c)) {
                        got = memory.read<uint8_t>(g - 1);
                        put(sb, kSbGptr, g - 1);
                    } else if (const uint32_t fn = guestSlot(sb, kSlotPbackfail)) {
                        if (!callSlot(fn, {sb, c}, &got)) { *ok = false; return true; }
                    }
                }
                if (got == kEof) setstate(ios, kBadBit);
            }
        }
        ret32(cpu, self);
        return true;
    }

    // ---- std::__1::locale, its __imp and its facets
    //
    // A guest never reads a libc++ locale's insides: has_facet and use_facet
    // are the library's own out-of-line members, and so are the constructors,
    // the destructor and assignment. So the word is this side's to define. It
    // is zero or the classic __imp for the classic locale, and otherwise a
    // block of four words -- owners, slot count, the facet array, the name --
    // that __install_ctor and the named constructor make. A facet is counted
    // the way libc++ counts it, __shared_owners_ at +4 from zero for one
    // owner, and released through its own __on_zero_shared.
    const Loader& ld = interpreter.loaderRef();
    auto table = [&](const char* name) { return iostreamTable(name, ld, objc); };
    constexpr uint32_t kSlots = 32;
    auto idIndex = [&](uint32_t id) -> uint32_t {
        if (!fits(id, 8)) return 0xFFFFFFFFu;
        uint32_t n = memory.read<uint32_t>(id + 4);
        if (!n) {
            n = ++cxx_locale_ids_;
            if (memory.isWritable(id + 4)) {
                memory.write<uint32_t>(id + 4, n);
                memory.write<uint32_t>(id, 0xFFFFFFFFu);  // the once_flag, done
            }
        }
        return n - 1;
    };
    auto facetAt = [&](uint32_t impl, uint32_t idx) -> uint32_t {
        const uint32_t n = word(impl, 4), facets = word(impl, 8);
        return idx < n && fits(facets, 4 * (idx + 1)) ? memory.read<uint32_t>(facets + 4 * idx) : 0;
    };
    auto facetRef = [&](uint32_t f, int delta) -> bool {
        if (!fits(f, 8) || !memory.isWritable(f + 4)) return true;
        const int32_t was = static_cast<int32_t>(memory.read<uint32_t>(f + 4));
        memory.write<uint32_t>(f + 4, static_cast<uint32_t>(was + delta));
        if (delta >= 0 || was != 0) return true;
        // The last owner: __on_zero_shared, which the facet may override and
        // whose default is `delete this` through the deleting destructor.
        const uint32_t vptr = word(f, 0);
        uint32_t fn = fits(vptr, 12) ? memory.read<uint32_t>(vptr + 8) : 0;
        if (!fn || Loader::isTrap(fn)) fn = fits(vptr, 8) ? memory.read<uint32_t>(vptr + 4) : 0;
        if (fn && !Loader::isTrap(fn)) {
            uint32_t r = 0;
            return callSlot(fn, {f}, &r);
        }
        return true;  // one of this side's, which nothing gives back
    };
    auto makeImpl = [&](uint32_t from, const std::string& name) -> uint32_t {
        const uint32_t from_n = word(from, 4);
        const uint32_t n = std::max(kSlots, from_n);
        const uint32_t impl = heap_.alloc(16), facets = heap_.alloc(4 * n);
        const uint32_t text = heap_.alloc(static_cast<uint32_t>(name.size()) + 1);
        if (!impl || !facets || !text) return 0;
        memset(memory.host(facets), 0, 4 * n);
        for (uint32_t i = 0; i < from_n; ++i) {
            const uint32_t f = facetAt(from, i);
            memory.write<uint32_t>(facets + 4 * i, f);
            facetRef(f, +1);
        }
        memcpy(memory.host(text), name.c_str(), name.size() + 1);
        memory.write<uint32_t>(impl, 1);
        memory.write<uint32_t>(impl + 4, n);
        memory.write<uint32_t>(impl + 8, facets);
        memory.write<uint32_t>(impl + 12, text);
        return impl;
    };
    auto install = [&](uint32_t impl, uint32_t idx, uint32_t f) -> bool {
        if (!impl || idx == 0xFFFFFFFFu) return true;
        uint32_t n = word(impl, 4);
        if (idx >= n) {
            const uint32_t grown = idx + 8, facets = heap_.alloc(4 * grown);
            if (!facets) return false;
            memset(memory.host(facets), 0, 4 * grown);
            if (const uint32_t old = word(impl, 8)) {
                memcpy(memory.host(facets), memory.host(old), 4 * n);
                heap_.free(old);
            }
            memory.write<uint32_t>(impl + 4, grown);
            memory.write<uint32_t>(impl + 8, facets);
            n = grown;
        }
        facetRef(f, +1);
        const uint32_t slot = word(impl, 8) + 4 * idx;
        const uint32_t old = memory.read<uint32_t>(slot);
        memory.write<uint32_t>(slot, f);
        return facetRef(old, -1);
    };
    auto classicImpl = [&]() -> uint32_t {
        if (cxx_classic_impl_) return cxx_classic_impl_;
        const uint32_t impl = makeImpl(0, "C");
        if (!impl) return 0;
        memory.write<uint32_t>(impl, 0x40000000u);
        static const char* const kFacets[][2] = {
            {"__ZNSt3__15ctypeIcE2idE", "ios32 std::__1::ctype<char>"},
            {"__ZNSt3__17codecvtIcc11__mbstate_tE2idE", "ios32 std::__1::codecvt<char>"},
            {"__ZNSt3__18numpunctIcE2idE", "ios32 std::__1::numpunct<char>"},
            {"__ZNSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE",
             "ios32 std::__1::num_put<char>"},
            {"__ZNSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE2idE",
             "ios32 std::__1::num_put<wchar_t>"},
            {"__ZNSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE",
             "ios32 std::__1::num_get<char>"},
            {"__ZNSt3__15ctypeIwE2idE", "ios32 std::__1::ctype<wchar_t>"},
            {"__ZNSt3__17codecvtIwc11__mbstate_tE2idE", "ios32 std::__1::codecvt<wchar_t>"},
            {"__ZNSt3__17collateIcE2idE", "ios32 std::__1::collate<char>"},
            {"__ZNSt3__17collateIwE2idE", "ios32 std::__1::collate<wchar_t>"},
            {"__ZNSt3__18time_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE",
             "ios32 std::__1::time_put<char>"},
        };
        for (const auto& kv : kFacets)
            if (!install(impl, idIndex(table(kv[0])), table(kv[1]))) return 0;
        cxx_classic_impl_ = impl;
        return impl;
    };
    auto globalImpl = [&]() { return cxx_global_impl_ ? cxx_global_impl_ : classicImpl(); };
    auto implOf = [&](uint32_t loc) -> uint32_t {
        const uint32_t w = word(loc, 0);
        return w ? w : classicImpl();
    };
    auto locRef = [&](uint32_t impl, int delta) -> bool {
        if (!impl || impl == cxx_classic_impl_ || !fits(impl, 16)) return true;
        const int32_t was = static_cast<int32_t>(memory.read<uint32_t>(impl));
        memory.write<uint32_t>(impl, static_cast<uint32_t>(was + delta));
        if (delta >= 0 || was != 1) return true;
        const uint32_t n = word(impl, 4);
        for (uint32_t i = 0; i < n; ++i)
            if (!facetRef(facetAt(impl, i), -1)) return false;
        if (const uint32_t f = word(impl, 8)) heap_.free(f);
        if (const uint32_t t = word(impl, 12)) heap_.free(t);
        heap_.free(impl);
        return true;
    };
    auto implName = [&](uint32_t impl) -> std::string {
        const uint32_t t = word(impl, 12);
        return t ? guestText(memory, t, 256) : std::string("C");
    };
    auto badCast = [&]() -> bool {
        *ok = call(kCxaBadCastName, interpreter, objc, err);
        return true;
    };

    if (sym == "__ZNSt3__16localeC1Ev" || sym == "__ZNSt3__16localeC2Ev") {
        const uint32_t self = a.next();
        const uint32_t impl = globalImpl();
        locRef(impl, +1);
        put(self, 0, impl);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__16localeC1ERKS0_" || sym == "__ZNSt3__16localeC2ERKS0_") {
        const uint32_t self = a.next(), from = a.next();
        const uint32_t impl = word(from, 0);
        locRef(impl, +1);
        put(self, 0, impl);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__16localeC1EPKc" || sym == "__ZNSt3__16localeC2EPKc") {
        // A named locale. Every one of them classifies and converts as the C
        // locale does here -- there is no second set of tables -- but keeps
        // the name it was asked for, which is what name() and == read.
        const uint32_t self = a.next(), name_at = a.next();
        const std::string name = name_at ? guestText(memory, name_at, 256) : std::string("C");
        uint32_t impl = 0;
        if (name == "C" || name == "POSIX") {
            impl = classicImpl();
        } else if (!(impl = makeImpl(classicImpl(), name.empty() ? "C" : name))) {
            if (err) *err = "out of guest heap making a std::__1::locale";
            *ok = false;
            return true;
        }
        put(self, 0, impl);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__16locale7classicEv") {
        if (!cxx_classic_cell_) {
            if ((cxx_classic_cell_ = heap_.alloc(4))) memory.write<uint32_t>(cxx_classic_cell_, classicImpl());
        }
        ret32(cpu, cxx_classic_cell_);
        return true;
    }
    if (sym == "__ZNSt3__16localeD1Ev" || sym == "__ZNSt3__16localeD2Ev") {
        const uint32_t self = a.next();
        if (!locRef(word(self, 0), -1)) *ok = false;
        return true;
    }
    if (sym == "__ZNSt3__16localeaSERKS0_") {
        const uint32_t self = a.next(), from = a.next();
        const uint32_t was = word(self, 0), impl = word(from, 0);
        locRef(impl, +1);
        put(self, 0, impl);
        if (!locRef(was, -1)) *ok = false;
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNKSt3__16locale9use_facetERNS0_2idE" ||
        sym == "__ZNKSt3__16locale9has_facetERNS0_2idE") {
        const bool use = sym.find("9use_facet") != std::string::npos;
        const uint32_t self = a.next(), id = a.next();
        const uint32_t f = facetAt(implOf(self), idIndex(id));
        if (use && !f) return badCast();
        ret32(cpu, use ? f : (f ? 1 : 0));
        return true;
    }
    if (sym == "__ZNKSt3__16localeeqERKS0_") {
        const uint32_t self = a.next(), other = a.next();
        const uint32_t x = implOf(self), y = implOf(other);
        const std::string xn = implName(x);
        ret32(cpu, x == y || (xn != "*" && xn == implName(y)) ? 1 : 0);
        return true;
    }
    if (sym == "__ZNKSt3__16locale4nameEv") {
        const uint32_t out = a.next(), self = a.next();
        GuestLibcxxString<uint8_t> S(memory, heap_);
        if (!fits(out, 12)) { *ok = false; return true; }
        S.initRaw(out);
        const std::string n = implName(implOf(self));
        if (!S.write(out, std::basic_string<uint8_t>(n.begin(), n.end()))) *ok = false;
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSt3__16locale14__install_ctorERKS0_PNS0_5facetEl") {
        // locale(other, facet*): a copy of `other` with the facet in the slot
        // its id names, and the name "*" that libc++ gives every locale made
        // that way. A null facet is a plain copy.
        const uint32_t self = a.next(), other = a.next(), f = a.next(), idx = a.next();
        uint32_t impl = word(other, 0);
        if (f) {
            impl = makeImpl(implOf(other), "*");
            if (!impl || !install(impl, idx, f)) {
                if (err) *err = "out of guest heap installing a facet";
                *ok = false;
                return true;
            }
        } else {
            locRef(impl, +1);
        }
        put(self, 0, impl);
        return true;
    }
    if (sym == "__ZNSt3__16locale2id5__getEv") {
        ret32(cpu, idIndex(a.next()));
        return true;
    }
    if (sym == "__ZNSt3__16locale6globalERKS0_") {
        // The old global, returned by value, and the new one kept.
        const uint32_t out = a.next(), loc = a.next();
        const uint32_t was = globalImpl(), now = implOf(loc);
        locRef(was, +1);
        put(out, 0, was);
        locRef(now, +1);
        if (cxx_global_impl_ && !locRef(cxx_global_impl_, -1)) *ok = false;
        cxx_global_impl_ = now;
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSt3__16locale5facet16__on_zero_sharedEv") {
        // The base's: `delete this`, through the facet's own deleting
        // destructor.
        const uint32_t self = a.next();
        const uint32_t vptr = word(self, 0);
        const uint32_t d0 = fits(vptr, 8) ? memory.read<uint32_t>(vptr + 4) : 0;
        if (d0 && !Loader::isTrap(d0)) {
            uint32_t r = 0;
            if (!callSlot(d0, {self}, &r)) *ok = false;
        }
        return true;
    }
    if (sym == "__ZNSt3__114__shared_count12__add_sharedEv") {
        const uint32_t self = a.next();
        __atomic_add_fetch(reinterpret_cast<uint32_t*>(memory.host(self + 4)), 1, __ATOMIC_ACQ_REL);
        return true;
    }

    // ---- the facets' own members
    //
    // All in the C locale. The destructors are the ones a derived facet's
    // destructor ends in, or this side's own, which nothing ever reaches.
    if (sym == "__ZNSt3__17codecvtIcc11__mbstate_tED1Ev" || sym == "__ZNSt3__17codecvtIcc11__mbstate_tED0Ev" ||
        sym == "__ZNSt3__18numpunctIcED1Ev" || sym == "__ZNSt3__18numpunctIcED0Ev" ||
        sym == "__ZNSt3__18numpunctIcED2Ev" ||
        sym == "__ZNSt3__17codecvtIwc11__mbstate_tED1Ev" || sym == "__ZNSt3__17codecvtIwc11__mbstate_tED0Ev" ||
        sym == "__ZNSt3__17codecvtIwc11__mbstate_tED2Ev" ||
        sym == "__ZNSt3__17codecvtIDsc11__mbstate_tED2Ev" ||
        sym == "__ZNSt3__15ctypeIwED1Ev" || sym == "__ZNSt3__15ctypeIwED0Ev" ||
        sym == "__ZNSt3__17collateIcED1Ev" || sym == "__ZNSt3__17collateIcED0Ev" ||
        sym == "__ZNSt3__17collateIwED1Ev" || sym == "__ZNSt3__17collateIwED0Ev" ||
        sym == "__ZNSt3__15ctypeIcED1Ev" || sym == "__ZNSt3__15ctypeIcED0Ev") {
        const uint32_t self = a.next();
        if (sym.find("8numpunct") != std::string::npos && fits(self, 24)) {
            // The grouping string, which a derived numpunct may have set.
            GuestLibcxxString<uint8_t> S(memory, heap_);
            if (S.isLong(self + 12)) heap_.free(S.data(self + 12));
            S.initRaw(self + 12);
        }
        return true;
    }
    if (sym == "__ZNSt3__18numpunctIcEC1Em" || sym == "__ZNSt3__18numpunctIcEC2Em") {
        const uint32_t self = a.next(), refs = a.next();
        if (!fits(self, 24)) { *ok = false; return true; }
        memset(memory.host(self), 0, 24);
        memory.write<uint32_t>(self, table("__ZTVNSt3__18numpunctIcEE") + 8);
        memory.write<uint32_t>(self + 4, refs - 1);
        memory.write<uint8_t>(self + 8, '.');
        memory.write<uint8_t>(self + 9, ',');
        return true;
    }
    if (sym == "__ZNSt3__17codecvtIwc11__mbstate_tEC1Em" ||
        sym == "__ZNSt3__17codecvtIwc11__mbstate_tEC2Em") {
        const uint32_t self = a.next(), refs = a.next();
        if (!fits(self, 12)) { *ok = false; return true; }
        memory.write<uint32_t>(self, table("__ZTVNSt3__17codecvtIwc11__mbstate_tEE") + 8);
        memory.write<uint32_t>(self + 4, refs - 1);
        memory.write<uint32_t>(self + 8, 0);
        return true;
    }
    if (sym == "__ZNKSt3__18numpunctIcE16do_decimal_pointEv" ||
        sym == "__ZNKSt3__18numpunctIcE16do_thousands_sepEv") {
        const uint32_t self = a.next();
        const uint32_t at = sym.find("decimal") != std::string::npos ? 8 : 9;
        ret32(cpu, fits(self, 12) ? memory.read<uint8_t>(self + at) : (at == 8 ? '.' : ','));
        return true;
    }
    if (sym == "__ZNKSt3__18numpunctIcE11do_groupingEv" ||
        sym == "__ZNKSt3__18numpunctIcE11do_truenameEv" ||
        sym == "__ZNKSt3__18numpunctIcE12do_falsenameEv") {
        const uint32_t out = a.next(), self = a.next();
        GuestLibcxxString<uint8_t> S(memory, heap_);
        if (!fits(out, 12)) { *ok = false; return true; }
        std::basic_string<uint8_t> v;
        if (sym.find("grouping") != std::string::npos) {
            if (fits(self, 24)) v = S.whole(self + 12);
        } else {
            const char* t = sym.find("truename") != std::string::npos ? "true" : "false";
            v.assign(reinterpret_cast<const uint8_t*>(t), strlen(t));
        }
        S.initRaw(out);
        if (!S.write(out, v)) *ok = false;
        ret32(cpu, out);
        return true;
    }
    // codecvt<char, char, mbstate_t>: no conversion at all, which is what
    // lets an inlined basic_filebuf read and write bytes as they are.
    if (sym == "__ZNKSt3__17codecvtIcc11__mbstate_tE6do_outERS1_PKcS5_RS5_PcS7_RS7_" ||
        sym == "__ZNKSt3__17codecvtIcc11__mbstate_tE5do_inERS1_PKcS5_RS5_PcS7_RS7_") {
        a.next();
        a.next();
        const uint32_t from = a.next();
        a.next();
        const uint32_t from_next = a.next(), to = a.next();
        a.next();
        const uint32_t to_next = a.next();
        put(from_next, 0, from);
        put(to_next, 0, to);
        ret32(cpu, 3);  // noconv
        return true;
    }
    if (sym == "__ZNKSt3__17codecvtIcc11__mbstate_tE10do_unshiftERS1_PcS4_RS4_") {
        a.next();
        a.next();
        const uint32_t to = a.next();
        a.next();
        put(a.next(), 0, to);
        ret32(cpu, 3);
        return true;
    }
    if (sym == "__ZNKSt3__17codecvtIcc11__mbstate_tE11do_encodingEv" ||
        sym == "__ZNKSt3__17codecvtIcc11__mbstate_tE16do_always_noconvEv" ||
        sym == "__ZNKSt3__17codecvtIcc11__mbstate_tE13do_max_lengthEv") {
        a.next();
        ret32(cpu, 1);
        return true;
    }
    if (sym == "__ZNKSt3__17codecvtIcc11__mbstate_tE9do_lengthERS1_PKcS5_m") {
        a.next();
        a.next();
        const uint32_t from = a.next(), end = a.next(), max = a.next();
        ret32(cpu, end > from ? std::min(end - from, max) : 0);
        return true;
    }
    // codecvt<wchar_t, char, mbstate_t> and __codecvt_utf8<wchar_t>, as
    // UTF-8. The second keeps its largest code point at +12 and its mode at
    // +16: consume_header is 4, generate_header 2.
    {
        const bool w_out = sym == "__ZNKSt3__17codecvtIwc11__mbstate_tE6do_outERS1_PKwS5_RS5_PcS7_RS7_" ||
                           sym == "__ZNKSt3__114__codecvt_utf8IwE6do_outER11__mbstate_tPKwS5_RS5_PcS7_RS7_";
        const bool w_in = sym == "__ZNKSt3__17codecvtIwc11__mbstate_tE5do_inERS1_PKcS5_RS5_PwS7_RS7_" ||
                          sym == "__ZNKSt3__114__codecvt_utf8IwE5do_inER11__mbstate_tPKcS5_RS5_PwS7_RS7_";
        const bool utf8_class = sym.find("14__codecvt_utf8") != std::string::npos;
        if (w_out || w_in) {
            const uint32_t self = a.next();
            a.next();  // the state, which UTF-8 does not need
            const uint32_t from = a.next(), from_end = a.next(), from_next = a.next();
            const uint32_t to = a.next(), to_end = a.next(), to_next = a.next();
            const uint32_t maxcode = utf8_class && fits(self, 20) ? memory.read<uint32_t>(self + 12) : 0x10FFFF;
            const uint32_t mode = utf8_class && fits(self, 20) ? memory.read<uint32_t>(self + 16) : 0;
            uint32_t f = from, t = to, result = 0;
            if (w_out && (mode & 2)) {  // generate_header: the byte-order mark first
                if (to_end - t < 3) result = 1;
                else if (fits(t, 3)) { memory.write<uint8_t>(t, 0xEF); memory.write<uint8_t>(t + 1, 0xBB); memory.write<uint8_t>(t + 2, 0xBF); t += 3; }
            }
            if (w_in && (mode & 4) && from_end - f >= 3 && fits(f, 3) && memory.read<uint8_t>(f) == 0xEF &&
                memory.read<uint8_t>(f + 1) == 0xBB && memory.read<uint8_t>(f + 2) == 0xBF)
                f += 3;
            while (result == 0 && f < from_end) {
                if (w_in) {
                    if (!fits(f, 1)) { result = 2; break; }
                    const uint8_t b = memory.read<uint8_t>(f);
                    const uint32_t n = b < 0x80 ? 1 : (b >> 5) == 6 ? 2 : (b >> 4) == 14 ? 3 : (b >> 3) == 30 ? 4 : 0;
                    if (!n) { result = 2; break; }
                    if (from_end - f < n) { result = 1; break; }
                    if (to_end - t < 4) { result = 1; break; }
                    uint32_t cp = n == 1 ? b : b & (0x7F >> n);
                    for (uint32_t k = 1; k < n; ++k) {
                        const uint8_t c = memory.read<uint8_t>(f + k);
                        if ((c & 0xC0) != 0x80) { result = 2; break; }
                        cp = (cp << 6) | (c & 0x3F);
                    }
                    if (result) break;
                    if (cp > maxcode) { result = 2; break; }
                    if (!fits(t, 4)) { result = 2; break; }
                    memory.write<uint32_t>(t, cp);
                    f += n;
                    t += 4;
                } else {
                    if (from_end - f < 4 || !fits(f, 4)) break;
                    const uint32_t cp = memory.read<uint32_t>(f);
                    if (cp > maxcode || (cp >= 0xD800 && cp < 0xE000)) { result = 2; break; }
                    uint8_t buf[4];
                    uint32_t n = 0;
                    if (cp < 0x80) buf[n++] = static_cast<uint8_t>(cp);
                    else if (cp < 0x800) { buf[n++] = 0xC0 | (cp >> 6); buf[n++] = 0x80 | (cp & 0x3F); }
                    else if (cp < 0x10000) { buf[n++] = 0xE0 | (cp >> 12); buf[n++] = 0x80 | ((cp >> 6) & 0x3F); buf[n++] = 0x80 | (cp & 0x3F); }
                    else { buf[n++] = 0xF0 | (cp >> 18); buf[n++] = 0x80 | ((cp >> 12) & 0x3F); buf[n++] = 0x80 | ((cp >> 6) & 0x3F); buf[n++] = 0x80 | (cp & 0x3F); }
                    if (to_end - t < n) { result = 1; break; }
                    if (!fits(t, n)) { result = 2; break; }
                    memory.writeBytes(t, buf, n);
                    f += 4;
                    t += n;
                }
            }
            put(from_next, 0, f);
            put(to_next, 0, t);
            ret32(cpu, result);
            return true;
        }
        if (sym == "__ZNKSt3__17codecvtIwc11__mbstate_tE10do_unshiftERS1_PcS4_RS4_" ||
            sym == "__ZNKSt3__114__codecvt_utf8IwE10do_unshiftER11__mbstate_tPcS4_RS4_") {
            a.next();
            a.next();
            const uint32_t to = a.next();
            a.next();
            put(a.next(), 0, to);
            ret32(cpu, 3);  // noconv: UTF-8 has no shift state
            return true;
        }
        if (sym == "__ZNKSt3__17codecvtIwc11__mbstate_tE11do_encodingEv" ||
            sym == "__ZNKSt3__114__codecvt_utf8IwE11do_encodingEv" ||
            sym == "__ZNKSt3__17codecvtIwc11__mbstate_tE16do_always_noconvEv" ||
            sym == "__ZNKSt3__114__codecvt_utf8IwE16do_always_noconvEv") {
            a.next();
            ret32(cpu, 0);  // variable width, and a conversion there is
            return true;
        }
        if (sym == "__ZNKSt3__17codecvtIwc11__mbstate_tE13do_max_lengthEv" ||
            sym == "__ZNKSt3__114__codecvt_utf8IwE13do_max_lengthEv") {
            const uint32_t self = a.next();
            const uint32_t mode = utf8_class && fits(self, 20) ? memory.read<uint32_t>(self + 16) : 0;
            ret32(cpu, (mode & 4) ? 7 : 4);
            return true;
        }
        if (sym == "__ZNKSt3__17codecvtIwc11__mbstate_tE9do_lengthERS1_PKcS5_m" ||
            sym == "__ZNKSt3__114__codecvt_utf8IwE9do_lengthER11__mbstate_tPKcS5_m") {
            a.next();
            a.next();
            const uint32_t from = a.next(), end = a.next(), max = a.next();
            uint32_t at = from, chars = 0;
            while (at < end && chars < max && fits(at, 1)) {
                const uint8_t b = memory.read<uint8_t>(at);
                const uint32_t n = b < 0x80 ? 1 : (b >> 5) == 6 ? 2 : (b >> 4) == 14 ? 3 : (b >> 3) == 30 ? 4 : 0;
                if (!n || end - at < n) break;
                at += n;
                ++chars;
            }
            ret32(cpu, at - from);
            return true;
        }
    }
    // __codecvt_utf8_utf16<char16_t>: UTF-8 outside, UTF-16 inside, the pair
    // wstring_convert<codecvt_utf8_utf16<char16_t>> drives. Its largest code
    // point is at +8 and its mode at +12 -- codecvt<char16_t> carries no
    // locale_t, unlike the wchar_t one above. Answers as libc++ does: partial
    // for a sequence the input or the output ends in the middle of, error for
    // bytes that are not UTF-8 or a lone surrogate.
    if (sym.compare(0, 37, "__ZNKSt3__120__codecvt_utf8_utf16IDsE") == 0) {
        const bool in = sym.find("E5do_in") != std::string::npos;
        const bool out = sym.find("E6do_out") != std::string::npos;
        if (in || out) {
            const uint32_t self = a.next();
            a.next();  // the state: nothing is carried between calls
            const uint32_t from = a.next(), from_end = a.next(), from_next = a.next();
            const uint32_t to = a.next(), to_end = a.next(), to_next = a.next();
            const uint32_t maxcode = fits(self, 16) ? memory.read<uint32_t>(self + 8) : 0x10FFFF;
            const uint32_t mode = fits(self, 16) ? memory.read<uint32_t>(self + 12) : 0;
            uint32_t f = from, t = to, result = 0;
            if (out && (mode & 2)) {  // generate_header
                if (to_end - t < 3) result = 1;
                else if (fits(t, 3)) { memory.write<uint8_t>(t, 0xEF); memory.write<uint8_t>(t + 1, 0xBB); memory.write<uint8_t>(t + 2, 0xBF); t += 3; }
            }
            if (in && (mode & 4) && from_end - f >= 3 && fits(f, 3) && memory.read<uint8_t>(f) == 0xEF &&
                memory.read<uint8_t>(f + 1) == 0xBB && memory.read<uint8_t>(f + 2) == 0xBF)
                f += 3;
            while (result == 0 && f < from_end) {
                if (in) {
                    if (!fits(f, 1)) { result = 2; break; }
                    const uint8_t b = memory.read<uint8_t>(f);
                    const uint32_t n = b < 0x80 ? 1 : (b >> 5) == 6 ? 2 : (b >> 4) == 14 ? 3 : (b >> 3) == 30 ? 4 : 0;
                    if (!n) { result = 2; break; }
                    if (from_end - f < n) { result = 1; break; }
                    uint32_t cp = n == 1 ? b : b & (0x7F >> n);
                    for (uint32_t k = 1; k < n; ++k) {
                        const uint8_t c = memory.read<uint8_t>(f + k);
                        if ((c & 0xC0) != 0x80) { result = 2; break; }
                        cp = (cp << 6) | (c & 0x3F);
                    }
                    if (result) break;
                    if (cp > maxcode || (cp >= 0xD800 && cp < 0xE000)) { result = 2; break; }
                    const uint32_t units = cp >= 0x10000 ? 2 : 1;
                    if (to_end - t < units * 2) { result = 1; break; }
                    if (!fits(t, units * 2)) { result = 2; break; }
                    if (units == 1) {
                        memory.write<uint16_t>(t, static_cast<uint16_t>(cp));
                    } else {
                        const uint32_t v = cp - 0x10000;
                        memory.write<uint16_t>(t, static_cast<uint16_t>(0xD800 | (v >> 10)));
                        memory.write<uint16_t>(t + 2, static_cast<uint16_t>(0xDC00 | (v & 0x3FF)));
                    }
                    f += n;
                    t += units * 2;
                } else {
                    if (from_end - f < 2 || !fits(f, 2)) break;
                    uint32_t cp = memory.read<uint16_t>(f);
                    uint32_t used = 2;
                    if (cp >= 0xD800 && cp < 0xDC00) {
                        if (from_end - f < 4) { result = 1; break; }
                        const uint32_t lo = memory.read<uint16_t>(f + 2);
                        if (lo < 0xDC00 || lo >= 0xE000) { result = 2; break; }
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                        used = 4;
                    } else if (cp >= 0xDC00 && cp < 0xE000) {
                        result = 2;
                        break;
                    }
                    if (cp > maxcode) { result = 2; break; }
                    uint8_t buf[4];
                    uint32_t n = 0;
                    if (cp < 0x80) buf[n++] = static_cast<uint8_t>(cp);
                    else if (cp < 0x800) { buf[n++] = 0xC0 | (cp >> 6); buf[n++] = 0x80 | (cp & 0x3F); }
                    else if (cp < 0x10000) { buf[n++] = 0xE0 | (cp >> 12); buf[n++] = 0x80 | ((cp >> 6) & 0x3F); buf[n++] = 0x80 | (cp & 0x3F); }
                    else { buf[n++] = 0xF0 | (cp >> 18); buf[n++] = 0x80 | ((cp >> 12) & 0x3F); buf[n++] = 0x80 | ((cp >> 6) & 0x3F); buf[n++] = 0x80 | (cp & 0x3F); }
                    if (to_end - t < n) { result = 1; break; }
                    if (!fits(t, n)) { result = 2; break; }
                    memory.writeBytes(t, buf, n);
                    f += used;
                    t += n;
                }
            }
            put(from_next, 0, f);
            put(to_next, 0, t);
            ret32(cpu, result);
            return true;
        }
        if (sym.find("E10do_unshift") != std::string::npos) {
            a.next();
            a.next();
            const uint32_t to = a.next();
            a.next();
            put(a.next(), 0, to);
            ret32(cpu, 3);  // noconv
            return true;
        }
        if (sym.find("E11do_encoding") != std::string::npos ||
            sym.find("E16do_always_noconv") != std::string::npos) {
            a.next();
            ret32(cpu, 0);
            return true;
        }
        if (sym.find("E13do_max_length") != std::string::npos) {
            const uint32_t self = a.next();
            const uint32_t mode = fits(self, 16) ? memory.read<uint32_t>(self + 12) : 0;
            ret32(cpu, (mode & 4) ? 7 : 4);
            return true;
        }
        if (sym.find("E9do_length") != std::string::npos) {
            // How many bytes make up at most `max` UTF-16 units, a character
            // past the BMP counting two.
            a.next();
            a.next();
            const uint32_t from = a.next(), end = a.next(), max = a.next();
            uint32_t at = from, units = 0;
            while (at < end && fits(at, 1)) {
                const uint8_t b = memory.read<uint8_t>(at);
                const uint32_t n = b < 0x80 ? 1 : (b >> 5) == 6 ? 2 : (b >> 4) == 14 ? 3 : (b >> 3) == 30 ? 4 : 0;
                if (!n || end - at < n) break;
                const uint32_t need = n == 4 ? 2 : 1;
                if (units + need > max) break;
                at += n;
                units += need;
            }
            ret32(cpu, at - from);
            return true;
        }
    }
    // ctype<char>'s other slots, beside do_widen(char) below: the C library's
    // case mapping, and the identity for the ranges.
    if (sym == "__ZNKSt3__15ctypeIcE10do_toupperEc" || sym == "__ZNKSt3__15ctypeIcE10do_tolowerEc") {
        a.next();
        const int c = static_cast<int>(a.next() & 0xFF);
        ret32(cpu, static_cast<uint8_t>(sym.find("toupper") != std::string::npos ? ::toupper(c) : ::tolower(c)));
        return true;
    }
    if (sym == "__ZNKSt3__15ctypeIcE10do_toupperEPcPKc" || sym == "__ZNKSt3__15ctypeIcE10do_tolowerEPcPKc") {
        a.next();
        const uint32_t lo = a.next(), hi = a.next();
        const bool up = sym.find("toupper") != std::string::npos;
        if (hi > lo && fits(lo, hi - lo)) {
            uint8_t* p = memory.host(lo);
            for (uint32_t i = 0; i < hi - lo; ++i)
                p[i] = static_cast<uint8_t>(up ? ::toupper(p[i]) : ::tolower(p[i]));
        }
        ret32(cpu, hi);
        return true;
    }
    if (sym == "__ZNKSt3__15ctypeIcE9do_narrowEcc") {
        a.next();
        ret32(cpu, a.next() & 0xFF);
        return true;
    }
    if (sym == "__ZNKSt3__15ctypeIcE8do_widenEPKcS2_Pc" || sym == "__ZNKSt3__15ctypeIcE9do_narrowEPKcS2_cPc") {
        a.next();
        const bool narrow = sym.find("narrow") != std::string::npos;
        const uint32_t lo = a.next(), hi = a.next();
        if (narrow) a.next();
        const uint32_t dst = a.next();
        if (hi > lo && fits(lo, hi - lo) && fits(dst, hi - lo)) memmove(memory.host(dst), memory.host(lo), hi - lo);
        ret32(cpu, hi);
        return true;
    }
    if (sym == "__ZNSt3__15ctypeIcE16__on_zero_sharedEv") {
        a.next();
        return true;
    }
    // ctype<wchar_t>, by the host's wide classification. ctype_base::mask is
    // a 32-bit word of Darwin's _CTYPE_ bits on Apple, which is what the
    // classification below answers in.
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
    if (sym == "__ZNKSt3__15ctypeIwE5do_isEjw") {
        a.next();
        const uint32_t m = a.next(), c = a.next();
        ret32(cpu, (wideMask(c) & m) ? 1 : 0);
        return true;
    }

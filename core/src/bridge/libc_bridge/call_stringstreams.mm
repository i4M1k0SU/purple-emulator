// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: libstdc++'s stringbuf and the string streams.
    auto gsbUnderflow = [&](uint32_t sb) -> uint32_t {
        if (!(gsbMode(sb) & kModeIn)) return kEof;
        gsbUpdateEgptr(sb);
        const uint32_t g = sbWord(sb, kSbGptr), e = sbWord(sb, kSbEgptr);
        return g && g < e && memory.regionEnd(g) > g ? memory.read<uint8_t>(g) : kEof;
    };
    auto gsbPbackfail = [&](uint32_t sb, uint32_t c) -> uint32_t {
        const uint32_t eb = sbWord(sb, kSbEback), g = sbWord(sb, kSbGptr);
        if (!(eb < g) || memory.regionEnd(g - 1) < g) return kEof;
        if (c == kEof) {
            sbSet(sb, kSbGptr, g - 1);
            return 0;
        }
        const bool same = memory.read<uint8_t>(g - 1) == (c & 0xFF);
        if (same || (gsbMode(sb) & kModeOut)) {
            sbSet(sb, kSbGptr, g - 1);
            if (!same && memory.isWritable(g - 1)) memory.write<uint8_t>(g - 1, c & 0xFF);
            return c;
        }
        return kEof;
    };
    // The stringbuf this side's tables describe, built by the guest: it
    // carries this side's vtable and has no record.
    auto isGuestStringbuf = [&](uint32_t sb) -> bool {
        if (!sb || bufState(sb) || memory.regionEnd(sb) < static_cast<uint64_t>(sb) + kBufSize)
            return false;
        const uint32_t vt = iostreamTable("__ZTVSt15basic_stringbufIcSt11char_traitsIcESaIcEE",
                                          interpreter.loaderRef(), objc);
        return vt && memory.read<uint32_t>(sb) == vt + 8;
    };
    // <strstream.cc>'s strstreambuf virtuals. A dynamic buffer is this side's
    // to grow, doubling, until it is frozen; a static one is the caller's
    // array and stops at its end.
    constexpr uint32_t kSsbDynamic = 40, kSsbFrozen = 41, kSsbConstant = 42, kSsbSize = 44;
    auto ssbVirtual = [&](uint32_t sb, uint32_t slot, uint32_t arg, uint32_t* out) -> bool {
        *out = kEof;
        if (memory.regionEnd(sb) < static_cast<uint64_t>(sb) + kSsbSize) return true;
        const bool dynamic = memory.read<uint8_t>(sb + kSsbDynamic) != 0;
        const bool frozen = memory.read<uint8_t>(sb + kSsbFrozen) != 0;
        const bool constant = memory.read<uint8_t>(sb + kSsbConstant) != 0;
        if (slot == kSlotOverflow) {
            if (arg == kEof) {
                *out = 0;
                return true;
            }
            uint32_t pbase = sbWord(sb, kSbPbase), pptr = sbWord(sb, kSbPptr),
                     epptr = sbWord(sb, kSbEpptr);
            if (pptr == epptr && dynamic && !frozen && !constant) {
                const uint32_t old_size = epptr - pbase;
                const uint32_t new_size = std::max<uint32_t>(2 * old_size, 1);
                const uint32_t buf = heap_.alloc(new_size);
                if (!buf) {
                    if (err) *err = "out of guest heap growing a strstreambuf";
                    return false;
                }
                if (old_size) memmove(memory.host(buf), memory.host(pbase), old_size);
                const uint32_t g = sbWord(sb, kSbGptr);
                const uint32_t goff = g ? g - sbWord(sb, kSbEback) : 0;
                sbSet(sb, kSbPbase, buf);
                sbSet(sb, kSbPptr, buf + old_size);
                sbSet(sb, kSbEpptr, buf + new_size);
                if (g) {
                    sbSet(sb, kSbEback, buf);
                    sbSet(sb, kSbGptr, buf + goff);
                    sbSet(sb, kSbEgptr, buf + std::max(goff, old_size));
                }
                if (pbase) heap_.free(pbase);
                pptr = buf + old_size;
                epptr = buf + new_size;
            }
            if (pptr && pptr != epptr && memory.isWritable(pptr)) {
                memory.write<uint8_t>(pptr, static_cast<uint8_t>(arg & 0xFF));
                sbSet(sb, kSbPptr, pptr + 1);
                *out = arg & 0xFF;
            }
            return true;
        }
        if (slot == kSlotUnderflow || slot == kSlotUflow) {
            const uint32_t p = sbWord(sb, kSbPptr);
            if (sbWord(sb, kSbGptr) == sbWord(sb, kSbEgptr) && p && p > sbWord(sb, kSbEgptr))
                sbSet(sb, kSbEgptr, p);
            const uint32_t g = sbWord(sb, kSbGptr);
            if (g != sbWord(sb, kSbEgptr) && memory.regionEnd(g) > g) {
                *out = memory.read<uint8_t>(g);
                if (slot == kSlotUflow) sbSet(sb, kSbGptr, g + 1);
            }
            return true;
        }
        if (slot == 11) {  // pbackfail
            const uint32_t g = sbWord(sb, kSbGptr);
            if (g != sbWord(sb, kSbEback) && memory.regionEnd(g - 1) >= g) {
                if (arg == kEof) {
                    sbSet(sb, kSbGptr, g - 1);
                    *out = 0;
                } else if (memory.read<uint8_t>(g - 1) == (arg & 0xFF)) {
                    sbSet(sb, kSbGptr, g - 1);
                    *out = arg;
                } else if (!constant) {
                    sbSet(sb, kSbGptr, g - 1);
                    memory.write<uint8_t>(g - 1, static_cast<uint8_t>(arg & 0xFF));
                    *out = arg;
                }
            }
            return true;
        }
        if (slot == 3) *out = sb;  // setbuf answers `this`
        return true;
    };
    // A slot that holds one of this side's traps is the base's default --
    // except for the two buffers this side's own tables describe and the
    // guest built, whose overrides are the functions above.
    auto sbHostVirtual = [&](uint32_t sb, uint32_t vptr, uint32_t slot,
                             const std::vector<uint32_t>& args, uint32_t* out,
                             bool* handled) -> bool {
        *handled = false;
        if (isGuestStringbuf(sb)) {
            *handled = true;
            const uint32_t arg = args.empty() ? 0 : args[0];
            switch (slot) {
                case kSlotOverflow: return gsbOverflow(sb, arg, out);
                case kSlotUnderflow: *out = gsbUnderflow(sb); return true;
                case kSlotUflow:
                    *out = gsbUnderflow(sb);
                    if (*out != kEof) sbSet(sb, kSbGptr, sbWord(sb, kSbGptr) + 1);
                    return true;
                case 11: *out = gsbPbackfail(sb, arg); return true;
                case kSlotSync: *out = 0; return true;
                default: *handled = false; return true;
            }
        }
        const uint32_t ssb = iostreamTable("__ZTVSt12strstreambuf", interpreter.loaderRef(), objc);
        if (ssb && vptr == ssb + 8) {
            *handled = true;
            if (slot == kSlotOverflow || slot == kSlotUnderflow || slot == kSlotUflow ||
                slot == 11 || slot == 3)
                return ssbVirtual(sb, slot, args.empty() ? 0 : args[0], out);
            *out = slot == kSlotSync ? 0 : kEof;
            return true;
        }
        return true;
    };

    // One of a streambuf's own virtuals, whoever wrote it.
    //
    // A slot holding one of this side's traps is basic_streambuf's own
    // default, and every default that matters here answers eof and does
    // nothing -- so a guest streambuf that overrides neither overflow nor
    // underflow cannot be written to or read from, which is exactly what
    // libstdc++ says of one. Anything else is guest code, entered the way
    // every other host-to-guest call is.
    auto sbVirtual = [&](uint32_t sb, uint32_t slot, std::vector<uint32_t> args,
                         uint32_t* out) -> bool {
        *out = kEof;
        if (!sb || memory.regionEnd(sb) < static_cast<uint64_t>(sb) + 4) return true;
        const uint32_t vptr = memory.read<uint32_t>(sb);
        if (!vptr || memory.regionEnd(vptr) < static_cast<uint64_t>(vptr) + slot * 4 + 4)
            return true;
        const uint32_t fn = memory.read<uint32_t>(vptr + slot * 4);
        if (fn && Loader::isTrap(fn)) {
            bool handled = false;
            if (!sbHostVirtual(sb, vptr, slot, args, out, &handled)) return false;
            if (handled) return true;
        }
        // Except uflow, whose default is not a do-nothing: libstdc++'s is
        // underflow() and then *gptr() taken and gbump(1) -- and underflow is
        // the one a derived streambuf overrides. A guest's streambuf may
        // override underflow alone and read its archive through the base
        // xsgetn; every refill then came back eof here without its underflow
        // ever being asked.
        if (slot == kSlotUflow && fn && Loader::isTrap(fn)) {
            const uint32_t under = memory.regionEnd(vptr) >= uint64_t(vptr) + kSlotUnderflow * 4 + 4
                                       ? memory.read<uint32_t>(vptr + kSlotUnderflow * 4)
                                       : 0;
            if (!under || Loader::isTrap(under)) return true;
            uint64_t r = 0;
            std::string why;
            if (!objc.callGuestPointer(under, {sb}, {}, &r, &why)) {
                if (err) *err = "a guest streambuf's own underflow: " + why;
                return false;
            }
            if (static_cast<uint32_t>(r) == kEof) return true;
            const uint32_t g = sbWord(sb, kSbGptr), e = sbWord(sb, kSbEgptr);
            if (!g || g >= e || memory.regionEnd(g) <= g) return true;
            *out = memory.read<uint8_t>(g);
            memory.write<uint32_t>(sb + kSbGptr, g + 1);
            return true;
        }
        if (!fn || Loader::isTrap(fn)) return true;
        args.insert(args.begin(), sb);
        uint64_t r = 0;
        std::string why;
        if (!objc.callGuestPointer(fn, args, {}, &r, &why)) {
            if (err) *err = "a guest streambuf's own virtual: " + why;
            return false;
        }
        *out = static_cast<uint32_t>(r);
        return true;
    };

    // Characters into a streambuf. sputn, in other words, with xsputn's
    // default behind it for a streambuf the guest owns: fill the put area
    // while there is room, and hand the rest to overflow() one at a time.
    //
    // It is the *default* and not a dispatch through the xsputn slot, and that
    // is a limitation with a name: a guest class that overrode xsputn would be
    // bypassed by an ostream insertion. None of the four apps does -- a guest's
    // own stringbuf vtable leaves the xsputn and xsgetn slots empty, which is what
    // "inherited" looks like, and the other three bind both as __data for the
    // same reason. A class that did override them would have to be dispatched
    // to from here instead.
    // The put area of a stringbuf this side keeps the text of: the three
    // words a guest can read without asking. pbase is the mirrored text and
    // pptr and epptr are both its end.
    //
    // They used to stay null, which sends an inlined str() to _M_string and
    // is enough for it. It is not enough for code that reads the words
    // themselves: a guest's JSON loader can insert a whole file into an
    // ostringstream with operator<<(streambuf*) and then build
    // string(pbase, pptr - pbase) from the stream's own fields, with no call
    // at all. From null pointers that is the empty string, the document is
    // not an object, and the guest asserts in every frame.
    //
    // pptr is the end of the text and not the write head, because the text
    // is what both readers want: the inlined str() takes
    // string(pbase, max(pptr, egptr)) once pptr is set, and egptr stays
    // null here. And epptr is pptr, so the area has no room: an inlined
    // sputc finds it full and calls overflow(), which is this side's, and
    // every character still arrives through the record. Kept in step with
    // the text by everything that changes it -- mirrorText, and the two
    // members an inlined str(const string&) ends in.
    auto putArea = [&](uint32_t sb, const CxxStreamBuf& st) {
        if (st.file || st.is_file || !(st.mode & kModeOut)) return;
        if (memory.regionEnd(sb) < static_cast<uint64_t>(sb) + kBufSize) return;
        const uint32_t data = memory.read<uint32_t>(sb + kBufString);
        if (!data) return;
        const uint32_t end = data + static_cast<uint32_t>(st.text.size());
        sbSet(sb, kSbPbase, data);
        sbSet(sb, kSbPptr, end);
        sbSet(sb, kSbEpptr, end);
    };
    // The text of a stringbuf this side keeps, copied into the stringbuf's own
    // _M_string from `from` on, so an inlined str() -- <sstream> defines it
    // in the class, and a guest built at -Os inlines it -- finds the
    // characters whichever branch it takes. Ogre turns its window handle into
    // a number with an inlined str(); reading the empty string this used to
    // leave, strtoul made 0 of it and OIS threw "Unable to find a window".
    // Only from where the text changed, in place while the block has room, so
    // building a long string a piece at a time is not quadratic. The put area
    // follows the string: see putArea.
    auto mirrorTextOnly = [&](uint32_t sb, const CxxStreamBuf& st, size_t from) -> bool {
        if (st.file) return true;
        const uint32_t at = sb + kBufString;
        if (memory.regionEnd(at) < static_cast<uint64_t>(at) + 4) return true;
        const uint32_t data = memory.read<uint32_t>(at);
        const size_t n = st.text.size();
        if (data >= 12 && memory.regionEnd(data - 12) >= data) {
            const uint32_t rep = data - 12;
            const uint32_t len = memory.read<uint32_t>(rep), cap = memory.read<uint32_t>(rep + 4);
            const int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(rep + 8));
            if (refs <= 0 && cap && n <= cap && from <= len && from <= n &&
                memory.regionEnd(data) >= static_cast<uint64_t>(data) + cap + 1) {
                memory.writeBytes(data + static_cast<uint32_t>(from), st.text.data() + from, n - from);
                memory.write<uint8_t>(data + static_cast<uint32_t>(n), 0);
                memory.write<uint32_t>(rep, static_cast<uint32_t>(n));
                return true;
            }
        }
        return swrite(at, st.text);
    };
    auto mirrorText = [&](uint32_t sb, const CxxStreamBuf& st, size_t from) -> bool {
        if (!mirrorTextOnly(sb, st, from)) return false;
        putArea(sb, st);
        return true;
    };
    auto sbPut = [&](uint32_t sb, const char* s, size_t n, size_t* wrote) -> bool {
        *wrote = 0;
        if (CxxStreamBuf* st = bufState(sb)) {
            if (!(st->mode & kModeOut)) return true;
            if (st->file) {
                *wrote = ::fwrite(s, 1, n, st->file);
                return true;
            }
            if (st->ppos > st->text.size()) st->ppos = st->text.size();
            const size_t start = st->ppos;
            const size_t over = std::min(n, st->text.size() - st->ppos);
            st->text.replace(st->ppos, over, s, over);
            st->text.append(s + over, n - over);
            st->ppos += n;
            *wrote = n;
            return mirrorText(sb, *st, start);
        }
        while (*wrote < n) {
            uint32_t p = sbWord(sb, kSbPptr), e = sbWord(sb, kSbEpptr);
            if (p && p < e) {
                const size_t room = std::min<size_t>(n - *wrote, e - p);
                if (!range(p, room)) return bail("std::streambuf::sputn");
                memory.writeBytes(p, s + *wrote, room);
                memory.write<uint32_t>(sb + kSbPptr, p + static_cast<uint32_t>(room));
                *wrote += room;
                continue;
            }
            uint32_t got = 0;
            if (!sbVirtual(sb, kSlotOverflow,
                           {static_cast<uint8_t>(s[*wrote])}, &got))
                return false;
            if (got == kEof) return true;
            ++*wrote;
        }
        return true;
    };
    // And back out. sgetn, with xsgetn's default behind it.
    auto sbGet = [&](uint32_t sb, std::string* dst, size_t n) -> bool {
        dst->clear();
        if (CxxStreamBuf* st = bufState(sb)) {
            if (!(st->mode & kModeIn)) return true;
            if (st->file) {
                dst->resize(n);
                dst->resize(::fread(&(*dst)[0], 1, n, st->file));
                // Under the same watch as the opens, and for the same kind of
                // question: a file that opened and read nothing looks exactly
                // like one that was never there by the time the guest turns it
                // into a verdict. Of a small file the first thing anyone needs
                // to know is whether all of it arrived.
                if (errnoWatchOn() && fread_reports_ < kStreamReports) {
                    ++fread_reports_;
                    std::string head;
                    for (size_t i = 0; i < dst->size() && i < 16; ++i) {
                        char b[4];
                        snprintf(b, sizeof b, "%02x", (uint8_t)(*dst)[i]);
                        head += b;
                    }
                    NSLog(@"ios32: fstream::read(%zu) -> %zu [%s]", n,
                          dst->size(), head.c_str());
                }
                return true;
            }
            const size_t have = st->gpos < st->text.size() ? st->text.size() - st->gpos : 0;
            const size_t take = std::min(n, have);
            dst->assign(st->text, st->gpos, take);
            st->gpos += take;
            return true;
        }
        while (dst->size() < n) {
            uint32_t g = sbWord(sb, kSbGptr), e = sbWord(sb, kSbEgptr);
            if (g && g < e) {
                const size_t have = std::min<size_t>(n - dst->size(), e - g);
                const uint8_t* p = range(g, have);
                if (!p) return bail("std::streambuf::sgetn");
                dst->append(reinterpret_cast<const char*>(p), have);
                memory.write<uint32_t>(sb + kSbGptr, g + static_cast<uint32_t>(have));
                continue;
            }
            uint32_t got = 0;
            if (!sbVirtual(sb, kSlotUflow, {}, &got)) return false;
            if (got == kEof) return true;
            dst->push_back(static_cast<char>(got & 0xFF));
        }
        return true;
    };
    // One character, without consuming it, and one with. The two the guest's
    // inlined sgetc and sbumpc fall through to.
    auto sbPeek = [&](uint32_t sb, uint32_t* out) -> bool {
        if (CxxStreamBuf* st = bufState(sb)) {
            if (st->file) {
                const int c = ::fgetc(st->file);
                if (c != EOF) ::ungetc(c, st->file);
                *out = c == EOF ? kEof : static_cast<uint32_t>(c & 0xFF);
                return true;
            }
            *out = st->gpos < st->text.size()
                       ? static_cast<uint32_t>(
                             static_cast<uint8_t>(st->text[st->gpos]))
                       : kEof;
            return true;
        }
        const uint32_t g = sbWord(sb, kSbGptr), e = sbWord(sb, kSbEgptr);
        // memory.regionEnd rather than range(): a get area the guest set to
        // something unmapped is a reason to ask underflow, not to stop, and
        // range() would leave the shared overflow report armed on the way past.
        if (g && g < e && memory.regionEnd(g) > g) {
            *out = memory.read<uint8_t>(g);
            return true;
        }
        return sbVirtual(sb, kSlotUnderflow, {}, out);
    };
    auto sbTake = [&](uint32_t sb, uint32_t* out) -> bool {
        std::string one;
        if (bufState(sb)) {
            if (!sbGet(sb, &one, 1)) return false;
            *out = one.empty() ? kEof
                               : static_cast<uint32_t>(static_cast<uint8_t>(one[0]));
            return true;
        }
        const uint32_t g = sbWord(sb, kSbGptr), e = sbWord(sb, kSbEgptr);
        if (g && g < e && memory.regionEnd(g) > g) {
            *out = memory.read<uint8_t>(g);
            memory.write<uint32_t>(sb + kSbGptr, g + 1);
            return true;
        }
        return sbVirtual(sb, kSlotUflow, {}, out);
    };
    // One character handed back: gptr stepped back over the one behind it --
    // any one for sungetc and unget, the named one for sputbackc and putback
    // -- and the buffer's own pbackfail where there is none to step over or it
    // is another character. A stream this side keeps the characters of steps
    // its record back the same way, and a file its position. EOF in `got`
    // where nothing took the character.
    auto sbBack = [&](uint32_t sb, uint32_t c, bool any, uint32_t* got) -> bool {
        *got = kEof;
        if (CxxStreamBuf* st = bufState(sb)) {
            if (st->file) {
                if (!any) {
                    if (::ungetc(static_cast<int>(c), st->file) != EOF) *got = c;
                } else if (::ftell(st->file) > 0 && ::fseek(st->file, -1, SEEK_CUR) == 0) {
                    const int at = ::fgetc(st->file);
                    if (at != EOF) {
                        ::ungetc(at, st->file);
                        *got = static_cast<uint32_t>(at & 0xFF);
                    }
                }
            } else if (st->gpos > 0 &&
                       (any || static_cast<uint8_t>(st->text[st->gpos - 1]) == c)) {
                --st->gpos;
                *got = static_cast<uint8_t>(st->text[st->gpos]);
            }
            return true;
        }
        if (!sb) return true;
        const uint32_t eb = sbWord(sb, kSbEback), g = sbWord(sb, kSbGptr);
        if (eb && eb < g && memory.regionEnd(g - 1) >= g &&
            (any || memory.read<uint8_t>(g - 1) == c)) {
            *got = memory.read<uint8_t>(g - 1);
            memory.write<uint32_t>(sb + kSbGptr, g - 1);
            return true;
        }
        return sbVirtual(sb, kSlotPbackfail, {any ? kEof : c}, got);
    };

    // What a stream inserts, with the width and fill the guest asked for.
    //
    // The base field is honoured and the rest of _M_flags is not. libstdc++'s
    // fmtflags are bit positions this side has no reading of -- no staged app
    // sets one through an import -- so the only reason they can be relied on
    // at all is that init() below *writes* skipws|dec itself: a guest that
    // never touches the flags always gets decimal, whatever the numbering, and
    // only a guest that does its own setf() depends on <bits/ios_base.h>'s
    // published order (boolalpha 1, dec 2, fixed 4, hex 8 ... showbase 0x200,
    // uppercase 0x4000). Named here rather than left silent because a guest
    // that sets std::hex and gets decimal is a wrong answer, and this says
    // where it would come from.
    // (the constants themselves are beside the ios offsets, at the top)
    auto iosWord = [&](uint32_t ios, uint32_t at) -> uint32_t {
        if (!ios || memory.regionEnd(ios) < static_cast<uint64_t>(ios) + kIosSize) return 0;
        return memory.read<uint32_t>(ios + at);
    };
    // The insertion itself: pad to width() with fill(), write, and reset the
    // width, which is what every formatted output function is required to do.
    // cout, cerr and clog, which have no streambuf and never will: what a
    // guest writes to one goes to the host's log, a line at a time. See
    // LibcBridge::layOutStandardStream.
    auto toStandardStream = [&](uint32_t self, const std::string& body) -> bool {
        const int which = standardStreamIndex(self);
        if (which < 0) return false;
        std::string& line = std_stream_line_[which];
        for (char c : body) {
            if (c == '\n') flushStandardStream(which);
            else if (line.size() < 4096) line.push_back(c);
        }
        return true;
    };
    // What ostream::sentry's destructor does after every insertion: a stream
    // set to unitbuf (_S_unitbuf, 1 << 13) has its buffer synced. The
    // destructor shim does it for a guest that calls the sentry; these
    // inserters stand for the whole of the guest's operator<<, sentry and
    // all, and left it out. One engine's console sets unitbuf on a streambuf
    // of its own whose put area is 3712 bytes and whose overflow() is wrong --
    // it moves pptr back by what sync() already took away -- and on a device
    // that overflow() never ran, because every insertion synced. Unsynced, the
    // area filled, overflow() put pptr 3712 bytes below the area, and the
    // console's next lines were written over the list beside it.
    auto unitbufSync = [&](uint32_t ios, uint32_t sb) -> bool {
        if (!ios || !sb || iosWord(ios, kIosState) != 0 ||
            !(iosWord(ios, kIosFlags) & 0x2000))
            return true;
        if (CxxStreamBuf* st = bufState(sb)) {
            if (st->file) ::fflush(st->file);
            return true;
        }
        uint32_t out = 0;
        if (!sbVirtual(sb, kSlotSync, {}, &out)) return false;
        if (out == kEof) setState(ios, kBadBit);
        return true;
    };
    auto insert = [&](uint32_t self, const std::string& body) -> bool {
        if (toStandardStream(self, body)) return true;
        const uint32_t ios = iosOf(self);
        const uint32_t sb = bufOfIos(ios);
        if (!sb) { setState(ios, kBadBit); return true; }
        const int32_t width = static_cast<int32_t>(iosWord(ios, kIosWidth));
        char fill = ' ';
        if (ios && memory.regionEnd(ios) >= static_cast<uint64_t>(ios) + kIosSize &&
            memory.read<uint8_t>(ios + kIosFillInit)) {
            fill = static_cast<char>(memory.read<uint8_t>(ios + kIosFill));
        }
        std::string out = body;
        if (width > 0 && static_cast<size_t>(width) > out.size()) {
            const std::string pad(static_cast<size_t>(width) - out.size(), fill);
            // right is the default, and internal -- which would put the pad
            // after a sign -- is not honoured; a numeric insertion that asked
            // for it is padded on the left like any other.
            out = (iosWord(ios, kIosFlags) & kFmtLeft) ? out + pad : pad + out;
        }
        if (width) memory.write<uint32_t>(ios + kIosWidth, 0);
        size_t wrote = 0;
        if (!sbPut(sb, out.data(), out.size(), &wrote)) return false;
        if (wrote != out.size()) setState(ios, kBadBit);
        return unitbufSync(ios, sb);
    };
    // A number, in the base the stream is set to. The magnitude and the sign
    // arrive separately because the caller is the half that knows the type's
    // width and whether it was signed at all.
    auto number = [&](uint32_t ios, uint64_t v, bool negative,
                      bool is64) -> std::string {
        const uint32_t flags = iosWord(ios, kIosFlags);
        const char* digits = (flags & kFmtUppercase) ? "0123456789ABCDEF"
                                                     : "0123456789abcdef";
        unsigned base = (flags & kFmtHex) ? 16 : (flags & kFmtOct) ? 8 : 10;
        if (!is64) v &= 0xFFFFFFFFu;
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

    // ---- the streams themselves
    //
    // Three shapes, each read out of a guest. An ostringstream is the ostream
    // vptr, the stringbuf, and basic_ios on the end; an istringstream has
    // basic_istream's extra _M_gcount in front; a stringstream has both
    // vptrs. A guest's own code gives the second and third directly --
    // it reaches the ostream of a stringstream at +8 and its stringbuf at +12.
    //
    // `second` is the extra vptr an iostream has, because basic_iostream
    // inherits basic_ostream non-virtually beside basic_istream: obj[8] gets a
    // secondary address point of its own, and it is the one an insertion
    // arrives on. `ios_at` is the addend of the virtual base's address point,
    // which is thirty-two into a two-sub-table vtable and fifty-two into the
    // three-sub-table one an iostream needs.
    struct StreamShape {
        uint32_t buf, ios, size, second, second_at, ios_at;
    };
    constexpr StreamShape kOss{4, 44, 180, 0, 0, 32};
    constexpr StreamShape kIss{8, 48, 184, 0, 0, 32};
    constexpr StreamShape kSs{12, 52, 188, 8, 32, 52};

    // The stringbuf's own _M_string, which this side must leave a real,
    // destructible std::string in even though the characters live here.
    //
    // A guest's inlined ostringstream destructor reads it -- at obj+40,
    // four in for the stringbuf and thirty-six in for the member -- subtracts
    // twelve to reach the representation, compares that against the shared
    // empty one, and when they differ decrements the reference count at
    // data - 4 with a strex. A null there is a write to 0xfffffffc. So the
    // field gets an empty string out of the guest heap, with a reference count
    // of zero: the guest's own destructor then takes it to -1, decides the
    // representation is dead and calls _Rep::_M_destroy, which is answered a
    // few hundred lines above this and frees exactly that block.
    //
    // It is kept in step with the text -- see mirrorText -- because str() is
    // not always out of line: a guest that inlined it reads this string.
    auto plantString = [&](uint32_t at) -> bool {
        memory.write<uint32_t>(at, 0);
        return swrite(at, std::string());
    };
    // Build one, in the guest's own memory, with the vtables it would have had.
    //
    // `vtt` is the base-object constructor's second argument, and zero for the
    // complete-object one. A class derived from a string stream constructs
    // basic_ios itself, wherever its own layout put the virtual base, and then
    // calls C2 with the slice of its VTT that is this stream's: the stream's
    // own vptr first, the vptr of the virtual base after the pairs of the
    // streams it is made of -- [3] for an istringstream or an ostringstream,
    // [8] and the ostream half's at [9] for a stringstream. Where basic_ios is
    // comes from the first table, three words in front of its address point,
    // as a guest's own code reads it. The C2s used to be read as C1s: the VTT
    // was taken for the string, the string for the mode, and basic_ios was
    // written where the complete object has it, so a derived stream read the
    // bytes of a vtable and its own basic_ios was tied to nothing.
    auto makeStream = [&](uint32_t self, const StreamShape& made,
                          const char* vtable, uint32_t mode,
                          const std::string& initial, uint32_t vtt = 0) -> bool {
        StreamShape shape = made;
        if (vtt) {
            if (!range(vtt, made.second ? 40 : 16))
                return bail("std::stringstream::stringstream (VTT)");
            const uint32_t primary = memory.read<uint32_t>(vtt);
            if (primary < 12 || memory.regionEnd(primary - 12) < static_cast<uint64_t>(primary))
                return bail("std::stringstream::stringstream (VTT)");
            const int32_t off = static_cast<int32_t>(memory.read<uint32_t>(primary - 12));
            if (off < static_cast<int32_t>(made.ios))
                return bail("std::stringstream::stringstream (virtual base)");
            shape.ios = static_cast<uint32_t>(off);
            // What lies between the stream and its virtual base is the derived
            // class's own, and is left alone.
            if (!range(self, made.ios) || !range(self + shape.ios, kIosSize))
                return bail("std::stringstream::stringstream");
            memset(memory.host(self), 0, made.ios);
            memset(memory.host(self + shape.ios), 0, kIosSize);
        } else {
            if (!range(self, shape.size)) return bail("std::stringstream::stringstream");
            memset(memory.host(self), 0, shape.size);
        }
        const uint32_t vt = iostreamTable(vtable, interpreter.loaderRef(), objc);
        const uint32_t sbvt = iostreamTable(
            "__ZTVSt15basic_stringbufIcSt11char_traitsIcESaIcEE",
            interpreter.loaderRef(), objc);
        if (!vt || !sbvt) {
            if (err) *err = "out of guest heap building an iostreams vtable";
            return false;
        }
        // The primary vptr, the streambuf's, and the virtual base's -- in the
        // three places and with the two addends a guest's own inlined
        // constructor uses -- plus the ostream's own if this is an iostream.
        // A base object's are the ones its VTT names, which the derived
        // class's constructor writes its own over next.
        if (vtt) {
            memory.write<uint32_t>(self, memory.read<uint32_t>(vtt));
            memory.write<uint32_t>(self + shape.ios,
                                memory.read<uint32_t>(vtt + (shape.second ? 32 : 12)));
            if (shape.second)
                memory.write<uint32_t>(self + shape.second, memory.read<uint32_t>(vtt + 36));
        } else {
            memory.write<uint32_t>(self, vt + 12);
            memory.write<uint32_t>(self + shape.ios, vt + shape.ios_at);
            if (shape.second)
                memory.write<uint32_t>(self + shape.second, vt + shape.second_at);
        }
        memory.write<uint32_t>(self + shape.buf, sbvt + 8);
        CxxStreamBuf& st = cxx_bufs_[self + shape.buf];
        st = CxxStreamBuf{};
        st.mode = mode;
        st.text = initial;
        // ate seeks the write head to the end and leaves the read head alone,
        // which is the whole of the difference between it and app.
        if (mode & (kModeAte | kModeApp)) st.ppos = st.text.size();
        memory.write<uint32_t>(self + shape.buf + kBufMode, mode);
        if (!plantString(self + shape.buf + kBufString)) return false;
        if (!st.text.empty() && !mirrorText(self + shape.buf, st, 0)) return false;
        putArea(self + shape.buf, st);
        cxx_ios_buf_[self + shape.ios] = self + shape.buf;
        memory.write<uint32_t>(self + shape.ios + kIosStreambuf, self + shape.buf);
        memory.write<uint32_t>(self + shape.ios + kIosFlags, kFmtSkipws | kFmtDec);
        memory.write<uint32_t>(self + shape.ios + kIosPrecision, 6);  // as _M_init sets it
        return true;
    };
    // And the other end of it. Only from the destructors this side answers:
    // when the guest inlined its own instead, it has already run the reference
    // count down and called _Rep::_M_destroy on that same block, and freeing
    // it again here would hand a live block back to the heap twice. The two
    // cases do not overlap -- either the library's destructor is called or it
    // is not -- so which one frees the string is settled by which one ran.
    auto releasePlanted = [&](uint32_t at) {
        if (!at || memory.regionEnd(at) < static_cast<uint64_t>(at) + 4) return;
        const uint32_t data = memory.read<uint32_t>(at);
        if (data >= 12 && memory.regionEnd(data - 12) >= data) {
            const uint32_t rep = data - 12;
            const int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(rep + 8));
            if (refs > 0) memory.write<uint32_t>(rep + 8, static_cast<uint32_t>(refs - 1));
            else heap_.free(rep);
        }
        memory.write<uint32_t>(at, 0);
    };
    auto dropBuf = [&](uint32_t sb) {
        auto it = cxx_bufs_.find(sb);
        if (it == cxx_bufs_.end()) return;
        if (it->second.file) ::fclose(it->second.file);
        cxx_bufs_.erase(it);
        releasePlanted(sb + kBufString);
        // And the vptr a destroyed stringbuf really is left with: its base's,
        // because ~basic_streambuf runs last. Without it the object still
        // reads as a stringbuf the guest built, and a str() on the dead
        // stream would be answered out of whatever its pointers say.
        const uint32_t own = iostreamTable("__ZTVSt15basic_stringbufIcSt11char_traitsIcESaIcEE",
                                           interpreter.loaderRef(), objc);
        const uint32_t base_vt = iostreamTable("__ZTVSt15basic_streambufIcSt11char_traitsIcEE",
                                               interpreter.loaderRef(), objc);
        if (own && base_vt && memory.regionEnd(sb) >= static_cast<uint64_t>(sb) + 4 &&
            memory.read<uint32_t>(sb) == own + 8)
            memory.write<uint32_t>(sb, base_vt + 8);
    };
    auto dropStream = [&](uint32_t self, const StreamShape& shape) {
        dropBuf(self + shape.buf);
        cxx_ios_buf_.erase(self + shape.ios);
    };
    // The base-object destructor, which is handed the VTT its constructor
    // was: basic_ios is where that says, not where a complete object has it.
    auto dropBase = [&](uint32_t self, uint32_t vtt, const StreamShape& shape) {
        uint32_t ios = shape.ios;
        if (vtt && memory.regionEnd(vtt) >= static_cast<uint64_t>(vtt) + 4) {
            const uint32_t primary = memory.read<uint32_t>(vtt);
            if (primary >= 12 && memory.regionEnd(primary - 12) >= static_cast<uint64_t>(primary)) {
                const int32_t off = static_cast<int32_t>(memory.read<uint32_t>(primary - 12));
                if (off >= static_cast<int32_t>(shape.ios)) ios = static_cast<uint32_t>(off);
            }
        }
        dropBuf(self + shape.buf);
        cxx_ios_buf_.erase(self + ios);
    };

    // Every stringbuf entry point that names a whole string, in either
    // direction, arrives on the stringbuf itself. str() returns by value, so
    // the caller brings the room and `this` is the second argument.
    auto bufFor = [&](uint32_t sb, const char* what) -> CxxStreamBuf* {
        CxxStreamBuf* st = bufState(sb);
        if (!st && err) {
            *err = std::string(what) + " on a stream that was never constructed";
        }
        return st;
    };

    if (sym == "__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEEC1ESt13_Ios_Openmode" ||
        sym == "__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEEC2ESt13_Ios_Openmode") {
        const uint32_t self = a.next();
        const uint32_t vtt = sym.find("EEC2E") != std::string_view::npos ? a.next() : 0;
        return makeStream(self, kOss,
                          "__ZTVSt19basic_ostringstreamIcSt11char_traitsIcESaIcEE",
                          a.next() | kModeOut, std::string(), vtt);
    }
    if (sym == "__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEEC1ERKSsSt13_Ios_Openmode" ||
        sym == "__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEEC2ERKSsSt13_Ios_Openmode") {
        const uint32_t self = a.next();
        const uint32_t vtt = sym.find("EEC2E") != std::string_view::npos ? a.next() : 0;
        const uint32_t from = a.next();
        return makeStream(self, kOss,
                          "__ZTVSt19basic_ostringstreamIcSt11char_traitsIcESaIcEE",
                          a.next() | kModeOut, stext(from), vtt);
    }
    if (sym == "__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED2Ev") {
        const uint32_t self = a.next();
        dropBase(self, a.next(), kOss);
        return true;
    }
    if (sym == "__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED1Ev" ||
        sym == "__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED0Ev") {
        const uint32_t self = a.next();
        dropStream(self, kOss);
        return true;
    }
    if (sym == "__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEEC1ERKSsSt13_Ios_Openmode" ||
        sym == "__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEEC2ERKSsSt13_Ios_Openmode") {
        const uint32_t self = a.next();
        const uint32_t vtt = sym.find("EEC2E") != std::string_view::npos ? a.next() : 0;
        const uint32_t from = a.next();
        return makeStream(self, kIss,
                          "__ZTVSt19basic_istringstreamIcSt11char_traitsIcESaIcEE",
                          a.next() | kModeIn, stext(from), vtt);
    }
    if (sym == "__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEEC1ESt13_Ios_Openmode" ||
        sym == "__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEEC2ESt13_Ios_Openmode") {
        const uint32_t self = a.next();
        const uint32_t vtt = sym.find("EEC2E") != std::string_view::npos ? a.next() : 0;
        return makeStream(self, kIss,
                          "__ZTVSt19basic_istringstreamIcSt11char_traitsIcESaIcEE",
                          a.next() | kModeIn, std::string(), vtt);
    }
    if (sym == "__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEED2Ev") {
        const uint32_t self = a.next();
        dropBase(self, a.next(), kIss);
        return true;
    }
    if (sym == "__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEED1Ev" ||
        sym == "__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEED0Ev") {
        dropStream(a.next(), kIss);
        return true;
    }
    if (sym == "__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC1ESt13_Ios_Openmode" ||
        sym == "__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC2ESt13_Ios_Openmode") {
        const uint32_t self = a.next();
        const uint32_t vtt = sym.find("EEC2E") != std::string_view::npos ? a.next() : 0;
        return makeStream(self, kSs,
                          "__ZTVSt18basic_stringstreamIcSt11char_traitsIcESaIcEE",
                          a.next(), std::string(), vtt);
    }
    if (sym == "__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC1ERKSsSt13_Ios_Openmode" ||
        sym == "__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEEC2ERKSsSt13_Ios_Openmode") {
        const uint32_t self = a.next();
        const uint32_t vtt = sym.find("EEC2E") != std::string_view::npos ? a.next() : 0;
        const uint32_t from = a.next();
        return makeStream(self, kSs,
                          "__ZTVSt18basic_stringstreamIcSt11char_traitsIcESaIcEE",
                          a.next(), stext(from), vtt);
    }
    if (sym == "__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED2Ev") {
        const uint32_t self = a.next();
        dropBase(self, a.next(), kSs);
        return true;
    }
    if (sym == "__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev" ||
        sym == "__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED0Ev") {
        dropStream(a.next(), kSs);
        return true;
    }
    // A stringbuf on its own, which is what the stream constructors above
    // build inline and what a guest may also build by hand.
    if (sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEEC1ESt13_Ios_Openmode" ||
        sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEEC2ESt13_Ios_Openmode" ||
        sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEEC1ERKSsSt13_Ios_Openmode" ||
        sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEEC2ERKSsSt13_Ios_Openmode") {
        const bool from_string = sym.find("RKSs") != std::string_view::npos;
        const uint32_t self = a.next();
        const uint32_t from = from_string ? a.next() : 0;
        const uint32_t mode = a.next();
        if (!range(self, kBufSize)) return bail("std::stringbuf::stringbuf");
        memset(memory.host(self), 0, kBufSize);
        const uint32_t vt = iostreamTable(
            "__ZTVSt15basic_stringbufIcSt11char_traitsIcESaIcEE",
            interpreter.loaderRef(), objc);
        if (!vt) {
            if (err) *err = "out of guest heap building a stringbuf vtable";
            return false;
        }
        memory.write<uint32_t>(self, vt + 8);
        memory.write<uint32_t>(self + kBufMode, mode);
        if (!plantString(self + kBufString)) return false;
        CxxStreamBuf& st = cxx_bufs_[self];
        st = CxxStreamBuf{};
        st.mode = mode;
        if (from_string) st.text = stext(from);
        if (mode & (kModeAte | kModeApp)) st.ppos = st.text.size();
        if (!st.text.empty() && !mirrorText(self, st, 0)) return false;
        putArea(self, st);
        return true;
    }
    if (sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEED1Ev" ||
        sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEED2Ev" ||
        sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEED0Ev") {
        dropBuf(a.next());
        return true;
    }
    // The characters out, as a std::string built in room the caller brought --
    // so `this` is the second argument. Both spellings: on the stringbuf, and
    // on the stream, which forwards to its own buffer.
    if (sym == "__ZNKSt15basic_stringbufIcSt11char_traitsIcESaIcEE3strEv" ||
        sym == "__ZNKSt19basic_ostringstreamIcSt11char_traitsIcESaIcEE3strEv" ||
        sym == "__ZNKSt19basic_istringstreamIcSt11char_traitsIcESaIcEE3strEv" ||
        sym == "__ZNKSt18basic_stringstreamIcSt11char_traitsIcESaIcEE3strEv") {
        const uint32_t out = a.next(), self = a.next();
        const bool on_buf = sym.find("15basic_stringbuf") != std::string_view::npos;
        const uint32_t sb = on_buf ? self : bufOfStream(self);
        if (!bufState(sb) && isGuestStringbuf(sb)) {
            // The inline str() of <sstream>: the put area when there is one --
            // to whichever of pptr and egptr is further -- and the string
            // itself when there is not.
            std::string text;
            const uint32_t pptr = sbWord(sb, kSbPptr);
            if (pptr) {
                const uint32_t from = sbWord(sb, kSbPbase);
                const uint32_t to = std::max(pptr, sbWord(sb, kSbEgptr));
                if (to > from) {
                    const uint8_t* p = range(from, to - from);
                    if (!p) return bail("std::stringbuf::str");
                    text.assign(reinterpret_cast<const char*>(p), to - from);
                }
            } else {
                text = stext(sb + kBufString);
            }
            if (!range(out, 4)) return bail("std::stringbuf::str");
            memory.write<uint32_t>(out, 0);
            if (!swrite(out, text)) return false;
            ret32(cpu, out);
            return true;
        }
        CxxStreamBuf* st = bufFor(sb, "std::stringbuf::str");
        if (!st) return false;
        if (!range(out, 4)) return bail("std::stringbuf::str");
        memory.write<uint32_t>(out, 0);
        if (!swrite(out, st->text)) return false;
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE3strERKSs" ||
        sym == "__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEE3strERKSs" ||
        sym == "__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEE3strERKSs" ||
        sym == "__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEE3strERKSs") {
        const uint32_t self = a.next(), from = a.next();
        const bool on_buf = sym.find("15basic_stringbuf") != std::string_view::npos;
        const uint32_t sb = on_buf ? self : bufOfStream(self);
        if (!bufState(sb) && isGuestStringbuf(sb)) {
            // _M_string.assign(s), then _M_stringbuf_init over the new text.
            if (!swrite(sb + kBufString, stext(from))) return false;
            const uint32_t data = memory.read<uint32_t>(sb + kBufString);
            const uint32_t mode = gsbMode(sb);
            gsbSync(sb, data, 0, (mode & (kModeAte | kModeApp)) ? gsbSize(data) : 0);
            return true;
        }
        CxxStreamBuf* st = bufFor(sb, "std::stringbuf::str");
        if (!st) return false;
        st->text = stext(from);
        // Both heads go back to the start, except that ate and app keep the
        // write head at the end -- the same rule the constructor follows.
        st->gpos = 0;
        st->ppos = (st->mode & (kModeAte | kModeApp)) ? st->text.size() : 0;
        return mirrorText(sb, *st, 0);
    }

    // ---- basic_streambuf: the base, its accessors and its virtuals
    //
    // Two apps construct one inside their own stringbuf, so the
    // constructor has to leave exactly what libstdc++'s leaves: six null
    // pointers and a default locale. The locale is a single word and this side
    // has no facets to put behind it, so it is left null -- see the refusals
    // at the head of this block.
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEEC1Ev" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEEC2Ev") {
        const uint32_t self = a.next();
        if (!range(self, kSbSize)) return bail("std::streambuf::streambuf");
        memset(memory.host(self), 0, kSbSize);
        const uint32_t vt = iostreamTable("__ZTVSt15basic_streambufIcSt11char_traitsIcEE",
                                          interpreter.loaderRef(), objc);
        if (vt) memory.write<uint32_t>(self, vt + 8);
        // The locale, spelled out rather than left to the memset: it is the
        // one field a derived class's destructor reaches for by itself --
        // a guest's inlined one calls locale::~locale on it -- so
        // whether it is a null word here is a fact and not an accident.
        memory.write<uint32_t>(self + kSbLocale, 0);
        return true;
    }
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEED0Ev" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEED1Ev" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEED2Ev") {
        cxx_bufs_.erase(a.next());
        return true;
    }
    // The six accessors, which are the whole of what a derived class reaches
    // its own buffer through. A guest's stringbuf calls every one of them out
    // of line -- its underflow is four calls to gptr and egptr
    // and nothing else -- so these are the only place the offsets are read,
    // and a guest streambuf never touches the fields itself.
    if (sym == "__ZNKSt15basic_streambufIcSt11char_traitsIcEE5ebackEv" ||
        sym == "__ZNKSt15basic_streambufIcSt11char_traitsIcEE4gptrEv" ||
        sym == "__ZNKSt15basic_streambufIcSt11char_traitsIcEE5egptrEv" ||
        sym == "__ZNKSt15basic_streambufIcSt11char_traitsIcEE5pbaseEv" ||
        sym == "__ZNKSt15basic_streambufIcSt11char_traitsIcEE4pptrEv" ||
        sym == "__ZNKSt15basic_streambufIcSt11char_traitsIcEE5epptrEv") {
        const uint32_t self = a.next();
        const uint32_t at = sym.find("5eback") != std::string_view::npos ? kSbEback
                          : sym.find("4gptr") != std::string_view::npos  ? kSbGptr
                          : sym.find("5egptr") != std::string_view::npos ? kSbEgptr
                          : sym.find("5pbase") != std::string_view::npos ? kSbPbase
                          : sym.find("4pptr") != std::string_view::npos  ? kSbPptr
                                                                        : kSbEpptr;
        ret32(cpu, sbWord(self, at));
        return true;
    }
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE4setgEPcS3_S3_" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE4setpEPcS3_") {
        const bool get = sym.find("4setg") != std::string_view::npos;
        const uint32_t self = a.next(), first = a.next(), second = a.next();
        const uint32_t third = get ? a.next() : second;
        if (!range(self, kSbSize)) return bail("std::streambuf::setg");
        memory.write<uint32_t>(self + (get ? kSbEback : kSbPbase), first);
        memory.write<uint32_t>(self + (get ? kSbGptr : kSbPptr), get ? second : first);
        memory.write<uint32_t>(self + (get ? kSbEgptr : kSbEpptr), third);
        return true;
    }
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE5gbumpEi" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE5pbumpEi") {
        const bool get = sym.find("5gbump") != std::string_view::npos;
        const uint32_t self = a.next();
        const int32_t by = static_cast<int32_t>(a.next());
        if (!range(self, kSbSize)) return bail("std::streambuf::gbump");
        const uint32_t at = self + (get ? kSbGptr : kSbPptr);
        memory.write<uint32_t>(at, memory.read<uint32_t>(at) + static_cast<uint32_t>(by));
        return true;
    }
    // The five basic_streambuf virtuals a derived class inherits, which is why
    // four of the staged apps all bind them in __data: a
    // __data bind of a member function is a vtable slot. Two of them are the
    // defaults libstdc++ specifies as doing nothing; the other three are the
    // buffer-and-virtual protocol above.
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE5imbueERKSt6locale") {
        a.next();
        return true;  // "does nothing", which is the whole of the base's imbue
    }
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE4syncEv" ||
        sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE4syncEv") {
        const uint32_t self = a.next();
        if (CxxStreamBuf* st = bufState(self)) {
            if (st->file) ::fflush(st->file);
        }
        ret32(cpu, 0);
        return true;
    }
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE6xsputnEPKci") {
        const uint32_t self = a.next(), src = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        size_t wrote = 0;
        if (n > 0) {
            const uint8_t* p = range(src, static_cast<uint32_t>(n));
            if (!p) return bail("std::streambuf::xsputn");
            if (!sbPut(self, reinterpret_cast<const char*>(p),
                       static_cast<size_t>(n), &wrote))
                return false;
        }
        ret32(cpu, static_cast<uint32_t>(wrote));
        return true;
    }
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE6xsgetnEPci") {
        const uint32_t self = a.next(), dst = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        std::string got;
        if (n > 0 && !sbGet(self, &got, static_cast<size_t>(n))) return false;
        if (!got.empty()) {
            if (!range(dst, got.size())) return bail("std::streambuf::xsgetn");
            memory.writeBytes(dst, got.data(), got.size());
        }
        ret32(cpu, static_cast<uint32_t>(got.size()));
        return true;
    }
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE5uflowEv") {
        // The base's uflow is underflow() followed by gbump(1) -- a fetch that
        // consumes. Written that way rather than as a read of the buffer,
        // because for a guest streambuf the character only exists once
        // underflow has put it there.
        const uint32_t self = a.next();
        uint32_t c = kEof;
        if (!sbPeek(self, &c)) return false;
        if (c != kEof) {
            if (CxxStreamBuf* st = bufState(self)) {
                if (st->file) ::fgetc(st->file);
                else ++st->gpos;
            } else {
                const uint32_t g = sbWord(self, kSbGptr);
                if (g && g < sbWord(self, kSbEgptr))
                    memory.write<uint32_t>(self + kSbGptr, g + 1);
            }
        }
        ret32(cpu, c);
        return true;
    }
    // And the base's own defaults for the nine a derived class overrides.
    // Every one of them is specified to fail, which is what a streambuf with
    // no buffer and no override can honestly do.
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE9underflowEv" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE9pbackfailEi" ||
        sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE8overflowEi") {
        a.next();
        ret32(cpu, kEof);
        return true;
    }
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE9showmanycEv" ||
        sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE9showmanycEv") {
        const uint32_t self = a.next();
        CxxStreamBuf* st = bufState(self);
        if (!st && isGuestStringbuf(self)) {
            // -1 for a buffer that is not open for reading, which is the
            // base's "nothing will ever be available".
            if (!(gsbMode(self) & kModeIn)) { ret32(cpu, kEof); return true; }
            gsbUpdateEgptr(self);
            ret32(cpu, sbWord(self, kSbEgptr) - sbWord(self, kSbGptr));
            return true;
        }
        ret32(cpu, st && !st->file && st->gpos < st->text.size()
                       ? static_cast<uint32_t>(st->text.size() - st->gpos)
                       : 0);
        return true;
    }
    if (sym == "__ZNSt15basic_streambufIcSt11char_traitsIcEE6setbufEPci" ||
        sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE6setbufEPci") {
        const uint32_t self = a.next(), s_arr = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        // "Returns this" is the base's whole contract, and a stringbuf whose
        // characters are on this side has no external buffer to be given one.
        // One the guest built takes the array as its buffer, which is
        // <sstream.tcc>'s implementation-defined reading.
        if (sym.find("15basic_stringbuf") != std::string_view::npos && !bufState(self) &&
            isGuestStringbuf(self) && s_arr && n >= 0) {
            if (!swrite(self + kBufString, std::string())) return false;
            gsbSync(self, s_arr, static_cast<uint32_t>(n), 0);
        }
        ret32(cpu, self);
        return true;
    }

    // ---- basic_stringbuf's own virtuals, for the objects this side builds
    if (sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE9underflowEv") {
        const uint32_t self = a.next();
        uint32_t c = kEof;
        CxxStreamBuf* st = bufState(self);
        if (!st) c = gsbUnderflow(self);
        else if ((st->mode & kModeIn) && !sbPeek(self, &c)) return false;
        ret32(cpu, c);
        return true;
    }
    if (sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE5uflowEv") {
        const uint32_t self = a.next();
        uint32_t c = kEof;
        CxxStreamBuf* st = bufState(self);
        if (!st) {
            c = gsbUnderflow(self);
            if (c != kEof) sbSet(self, kSbGptr, sbWord(self, kSbGptr) + 1);
        } else if ((st->mode & kModeIn) && !sbTake(self, &c)) {
            return false;
        }
        ret32(cpu, c);
        return true;
    }
    if (sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE8overflowEi") {
        const uint32_t self = a.next(), c = a.next();
        CxxStreamBuf* st = bufState(self);
        if (!st) {
            uint32_t r = kEof;
            if (!gsbOverflow(self, c, &r)) return false;
            ret32(cpu, r);
            return true;
        }
        if (!(st->mode & kModeOut) || c == kEof) { ret32(cpu, kEof); return true; }
        const char ch = static_cast<char>(c & 0xFF);
        size_t wrote = 0;
        if (!sbPut(self, &ch, 1, &wrote)) return false;
        ret32(cpu, wrote ? c : kEof);
        return true;
    }
    if (sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE9pbackfailEi") {
        const uint32_t self = a.next(), c = a.next();
        CxxStreamBuf* st = bufState(self);
        if (!st) { ret32(cpu, gsbPbackfail(self, c)); return true; }
        if (!st->gpos) { ret32(cpu, kEof); return true; }
        --st->gpos;
        if (c != kEof) st->text[st->gpos] = static_cast<char>(c & 0xFF);
        if (c != kEof && !mirrorText(self, *st, st->gpos)) return false;
        ret32(cpu, c == kEof ? 0 : c);
        return true;
    }
    // seekoff and seekpos, which are where a stringstream's two heads are
    // moved. The direction enum is the one the ifstream shim above already
    // uses: beg 0, cur 1, end 2.
    if (sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE7seekoffExSt12_Ios_SeekdirSt13_Ios_Openmode" ||
        sym == "__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE7seekposESt4fposI11__mbstate_tESt13_Ios_Openmode") {
        // Both return a streampos by value, so the return buffer is r0 and
        // `this` is r1. Only the offset in the first word of that buffer is
        // written: a caller reads a streampos back by converting it to an
        // off_type, and how many bytes of mbstate sit behind it is the Darwin
        // ABI number this side refuses to guess at elsewhere.
        //
        // Which is also why seekpos does not read its second argument. A fpos
        // carries a whole mbstate_t by value, so the openmode sits an unknown
        // distance behind it on the stack, and a word read from the wrong
        // place there would silently move the wrong head. Its declared default
        // is in|out -- seek both -- and that is what it gets; the two callers
        // that would pass something narrower, istream::seekg and
        // ostream::seekp, are answered directly a few hundred lines below and
        // never come through here.
        const bool by_offset = sym.find("7seekoff") != std::string_view::npos;
        const uint32_t out = a.next(), self = a.next();
        int64_t off = 0;
        uint32_t dir = 0, which = kModeIn | kModeOut;
        if (by_offset) {
            off = static_cast<int64_t>(a.next64());
            dir = a.next();
            which = a.next();
        } else {
            // The fpos's own first word, which is the low half of its
            // streamoff -- 64-bit types are four-byte aligned on iOS, so
            // nothing is skipped in front of it.
            off = static_cast<int32_t>(a.next());
        }
        CxxStreamBuf* st = bufState(self);
        int64_t at = -1;
        if (!st && isGuestStringbuf(self)) {
            // <sstream.tcc>'s seekoff, over the guest's own pointers.
            const uint32_t mode = gsbMode(self);
            bool tin = (kModeIn & mode & which) != 0;
            bool tout = (kModeOut & mode & which) != 0;
            const bool both = tin && tout && dir != 1;
            tin &= !(which & kModeOut);
            tout &= !(which & kModeIn);
            const uint32_t beg = tin ? sbWord(self, kSbEback) : sbWord(self, kSbPbase);
            if ((beg || !off) && (tin || tout || both)) {
                gsbUpdateEgptr(self);
                int64_t newi = off, newo = off;
                if (!by_offset) {
                    // seekpos: an absolute position for whichever heads move.
                } else if (dir == 1) {
                    newi += static_cast<int64_t>(sbWord(self, kSbGptr)) - beg;
                    newo += static_cast<int64_t>(sbWord(self, kSbPptr)) - beg;
                } else if (dir == 2) {
                    newo = newi += static_cast<int64_t>(sbWord(self, kSbEgptr)) - beg;
                }
                const int64_t limit = static_cast<int64_t>(sbWord(self, kSbEgptr)) - beg;
                if ((tin || both) && newi >= 0 && limit >= newi) {
                    sbSet(self, kSbGptr, beg + static_cast<uint32_t>(newi));
                    at = newi;
                }
                if ((tout || both) && newo >= 0 && limit >= newo) {
                    sbSet(self, kSbPptr, beg + static_cast<uint32_t>(newo));
                    at = newo;
                }
            }
        } else if (st) {
            const size_t size = st->text.size();
            const bool put = (which & kModeOut) != 0;
            const size_t here = put ? st->ppos : st->gpos;
            const int64_t base = dir == 1 ? static_cast<int64_t>(here)
                               : dir == 2 ? static_cast<int64_t>(size)
                                          : 0;
            const int64_t want = base + off;
            if (want >= 0 && static_cast<size_t>(want) <= size) {
                at = want;
                if (which & kModeIn) st->gpos = static_cast<size_t>(want);
                if (put) st->ppos = static_cast<size_t>(want);
            }
        }
        if (out) {
            if (!range(out, 24)) return bail("std::stringbuf::seekoff");
            memset(memory.host(out), 0, 24);
            memory.write<uint32_t>(out, static_cast<uint32_t>(at));
            memory.write<uint32_t>(out + 4, static_cast<uint32_t>(static_cast<uint64_t>(at) >> 32));
        }
        ret32(cpu, out);
        return true;
    }

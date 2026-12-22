// Part of core/src/bridge/libc_bridge.mm: LibcBridge::wideIostream(), the rest: the objects built and taken apart, and the wide facets.
    // ---- the objects, built and taken apart
    //
    // Each stream's own vtable and VTT come out of the table group, and a
    // stream this side builds is laid out as its inlined constructor would
    // lay it: the vptrs, the buffer, basic_ios::init over it.
    struct Shape {
        uint32_t buf, ios, second;
    };
    auto shapeOf = [&](int c) -> Shape {
        switch (c) {
        case kClsISS: return {8, 48, 0};
        case kClsOSS: return {4, 44, 0};
        case kClsSS: return {12, 52, 8};
        default: return {0, 0, 0};
        }
    };
    auto vtOf = [&](int c) -> uint32_t {
        return table("__ZTV" + *kNames[c]);
    };
    auto makeStringStream = [&](uint32_t self, int c, uint32_t mode,
                                const std::vector<uint32_t>& text) -> bool {
        const Shape sh = shapeOf(c);
        const uint32_t vt = vtOf(c);
        if (!vt) return false;
        if (!fits(self, sh.ios + kWIosSize)) return false;
        zero(self, sh.ios);
        wr(self, vt + 12);
        if (sh.second) wr(self + sh.second, vt + 32);
        if (!makeStringbuf(self + sh.buf, mode, text)) return false;
        iosMake(self + sh.ios, vt + (sh.second ? 52 : 32), self + sh.buf);
        return true;
    };
    // ~basic_ios: the locale word given up. Zero is the classic locale and
    // nothing to give; a guest that imbued its own is answered by the narrow
    // side's locale shims through the same word.
    auto unmakeIos = [&](uint32_t ios) {
        if (!ios) return;
        wr(ios + kRdbuf, 0);
    };
    // Where a file stream's filebuf and basic_ios are. The filebuf is 516
    // bytes and eight-aligned under clang; an ifstream or ofstream has eight
    // bytes in front of it either way, an fstream twelve under gcc and sixteen
    // under clang. See kFileStreamIos and the narrow fstream.
    const bool gcc_files = fileStreamLayout(objc) == 1;
    auto fileBufAt = [&](int c) -> uint32_t {
        return c == kClsFS ? (gcc_files ? 12u : 16u) : kFileStreamBuf;
    };
    auto fileIosAt = [&](int c) -> uint32_t {
        return c == kClsFS ? (gcc_files ? 528u : 536u)
                           : (gcc_files ? kFileStreamIosGcc : kFileStreamIos);
    };
    // A stream's whole destructor, by class: the buffer it owns, and the
    // virtual base unless this is the base-object destructor.
    auto destroy = [&](uint32_t self, int c, bool whole) {
        switch (c) {
        case kClsISS: case kClsOSS: case kClsSS:
            unmakeStringbuf(self + shapeOf(c).buf);
            break;
        case kClsIFS: case kClsOFS: case kClsFS:
            fileClose(self + fileBufAt(c));
            wr(self + fileBufAt(c), vt_sb + 8);
            break;
        default:
            break;
        }
        if (whole) unmakeIos(iosOf(self));
    };
    // A file stream laid out whole: its vptrs, a filebuf of this side's, and
    // basic_ios over that, opened if it was given a name. An fstream is an
    // iostream, with the ostream's vptr eight bytes in.
    auto makeFileStream = [&](uint32_t self, int c, const std::string& path,
                              uint32_t mode, bool open) -> bool {
        const uint32_t vb = fileIosAt(c);
        const char* const key = c == kClsIFS ? "ios32 wifstream " : c == kClsOFS ? "ios32 wofstream "
                                                                                 : "ios32 wfstream ";
        const uint32_t vt = table(key + std::to_string(vb));
        if (!vt || !fits(self, vb + kWIosSize)) return false;
        zero(self, vb);
        wr(self, vt + 12);
        if (c == kClsFS) wr(self + 8, vt + 32);
        const uint32_t fb = self + fileBufAt(c);
        makeBase(fb);
        wr(fb, vt_fb + 8);
        iosMake(self + vb, vt + (c == kClsFS ? 52 : 32), fb);
        const uint32_t implied = c == kClsIFS ? kModeIn : c == kClsOFS ? kModeOut : 0;
        if (open && !fileOpen(fb, path, mode | implied)) setstate(self + vb, kFailBit);
        return true;
    };

    // A narrow shim this one leans on -- the locale's own constructor and
    // assignment, which keep the reference counts the locale word implies --
    // entered as a guest call would enter it, with the registers put back.
    auto sub = [&](const char* name, std::initializer_list<uint32_t> regs) -> bool {
        uint32_t saved[4];
        for (int i = 0; i < 4; ++i) saved[i] = cpu.r[i];
        int i = 0;
        for (uint32_t v : regs) cpu.r[i++] = v;
        const bool done = call(name, interpreter, objc, err);
        for (int k = 0; k < 4; ++k) cpu.r[k] = saved[k];
        return done;
    };
    auto answer = [&](uint32_t v) {
        cpu.r[0] = v;
        return true;
    };
    auto isD = [&](const char* which) { return m == which; };
    const bool dtor = isD("D0Ev") || isD("D1Ev") || isD("D2Ev");
    const bool deleting = isD("D0Ev");

    // ---- the destructor thunks, which arrive on a subobject
    if (thunk && cls != kClsNone && dtor) {
        const uint32_t arrived = a.next();
        const uint32_t self = thunk == 2 ? arrived - 8
                                         : arrived + static_cast<uint32_t>(vbase(arrived));
        destroy(self, cls, true);
        if (deleting) heap_.free(self);
        return true;
    }
    if (thunk) return false;

    // ---- the virtuals, by name, for a guest that dispatched straight to a
    // trap in one of this side's tables -- or called the base's from its own
    // override, which is what a derived streambuf does.
    auto slotOf = [&](const std::string& mm) -> int {
        static const std::pair<const char*, int> kSlots[] = {
            {"5imbueERKSt6locale", kSImbue},
            {"6setbufEPwi", kSSetbuf},
            {"7seekoffExSt12_Ios_SeekdirSt13_Ios_Openmode", kSSeekoff},
            {"7seekposESt4fposI11__mbstate_tESt13_Ios_Openmode", kSSeekpos},
            {"4syncEv", kSSync},
            {"9showmanycEv", kSShowmanyc},
            {"6xsgetnEPwi", kSXsgetn},
            {"9underflowEv", kSUnderflow},
            {"5uflowEv", kSUflow},
            {"9pbackfailEi", kSPbackfail},
            {"6xsputnEPKwi", kSXsputn},
            {"8overflowEi", kSOverflow},
        };
        for (const auto& [name, slot] : kSlots)
            if (mm == name) return slot;
        return -1;
    };
    if (cls == kClsSB || cls == kClsSTRB || cls == kClsFB) {
        const int slot = slotOf(m);
        if (slot >= 0) {
            const int kind = cls == kClsSB ? kKindBase : cls == kClsSTRB ? kKindString : kKindFile;
            std::vector<uint32_t> w;
            uint32_t self = 0;
            if (slot == kSSeekoff || slot == kSSeekpos) {
                w.push_back(a.next());  // the caller's room
                self = a.next();
                w.push_back(a.next());  // the offset, two words
                w.push_back(a.next());
                const int rest = slot == kSSeekoff ? 2 : 33;
                for (int i = 0; i < rest; ++i) w.push_back(a.next());
            } else {
                self = a.next();
                const int n = (slot == kSSetbuf || slot == kSXsgetn || slot == kSXsputn) ? 2
                              : (slot == kSImbue || slot == kSPbackfail || slot == kSOverflow) ? 1
                                                                                             : 0;
                for (int i = 0; i < n; ++i) w.push_back(a.next());
            }
            uint64_t out = 0;
            if (!own(kind, static_cast<uint32_t>(slot), self, w, &out)) {
                *ok = false;
                return true;
            }
            return answer(static_cast<uint32_t>(out));
        }
    }

    switch (cls) {
    case kClsSB: {
        const uint32_t self = a.next();
        if (m == "C1Ev" || m == "C2Ev") {
            if (!fits(self, kSbSize)) return refuse("std::wstreambuf::wstreambuf: no room");
            makeBase(self);
            return true;
        }
        if (dtor) {
            if (deleting) heap_.free(self);
            return true;
        }
        // The accessors and the public half, for a guest that did not inline them.
        if (m == "5ebackEv") return answer(rd(self + kEback));
        if (m == "4gptrEv") return answer(rd(self + kGptr));
        if (m == "5egptrEv") return answer(rd(self + kEgptr));
        if (m == "5pbaseEv") return answer(rd(self + kPbase));
        if (m == "4pptrEv") return answer(rd(self + kPptr));
        if (m == "5epptrEv") return answer(rd(self + kEpptr));
        if (m == "4setgEPwS3_S3_") {
            const uint32_t b = a.next(), g = a.next(), e = a.next();
            wr(self + kEback, b);
            wr(self + kGptr, g);
            wr(self + kEgptr, e);
            return true;
        }
        if (m == "4setpEPwS3_") {
            const uint32_t b = a.next(), e = a.next();
            wr(self + kPbase, b);
            wr(self + kPptr, b);
            wr(self + kEpptr, e);
            return true;
        }
        if (m == "5gbumpEi") {
            wr(self + kGptr, rd(self + kGptr) + 4 * a.next());
            return true;
        }
        if (m == "5pbumpEi") {
            wr(self + kPptr, rd(self + kPptr) + 4 * a.next());
            return true;
        }
        uint32_t c = kEof;
        if (m == "5sgetcEv") return sgetc(self, &c) ? answer(c) : (*ok = false, true);
        if (m == "6sbumpcEv") return sbumpc(self, &c) ? answer(c) : (*ok = false, true);
        if (m == "6snextcEv") {
            if (!sbumpc(self, &c)) return *ok = false, true;
            if (c == kEof) return answer(kEof);
            return sgetc(self, &c) ? answer(c) : (*ok = false, true);
        }
        if (m == "5sputcEw") return sputc(self, a.next(), &c) ? answer(c) : (*ok = false, true);
        // sungetc is seven letters. It was spelled 9sungetcEv here, a name no
        // compiler emits, so a guest's call never arrived.
        if (m == "7sungetcEv") return sputbackc(self, 0, true, &c) ? answer(c) : (*ok = false, true);
        if (m == "9sputbackcEw") return sputbackc(self, a.next(), false, &c) ? answer(c) : (*ok = false, true);
        if (m == "5sputnEPKwi" || m == "5sgetnEPwi") {
            const uint32_t s = a.next(), n = a.next();
            uint64_t out = 0;
            if (!vcall(self, m == "5sputnEPKwi" ? kSXsputn : kSXsgetn, {s, n}, &out)) return *ok = false, true;
            return answer(static_cast<uint32_t>(out));
        }
        if (m == "7pubsyncEv") {
            bool failed = false;
            if (!pubsync(self, &failed)) return *ok = false, true;
            return answer(failed ? kEof : 0);
        }
        if (m == "8in_availEv") {
            const uint32_t g = rd(self + kGptr), e = rd(self + kEgptr);
            if (g && g < e) return answer((e - g) / 4);
            uint64_t out = 0;
            if (!vcall(self, kSShowmanyc, {}, &out)) return *ok = false, true;
            return answer(static_cast<uint32_t>(out));
        }
        if (m == "9pubsetbufEPwi") {
            const uint32_t s = a.next(), n = a.next();
            uint64_t out = 0;
            if (!vcall(self, kSSetbuf, {s, n}, &out)) return *ok = false, true;
            return answer(static_cast<uint32_t>(out));
        }
        return false;
    }
    case kClsSTRB: {
        if (m == "3strEv") {
            const uint32_t out = a.next(), self = a.next();
            if (!giveWstr(out, sbtext(self))) return refuse("std::wstringbuf::str: no room");
            return answer(out);
        }
        const uint32_t self = a.next();
        if (m == "C1ESt13_Ios_Openmode" || m == "C2ESt13_Ios_Openmode") {
            if (!makeStringbuf(self, a.next(), {})) return refuse("std::wstringbuf::wstringbuf: no room");
            return true;
        }
        if (m == "C1ERKSbIwS1_S2_ESt13_Ios_Openmode" || m == "C2ERKSbIwS1_S2_ESt13_Ios_Openmode") {
            const std::vector<uint32_t> text = wstrOf(a.next());
            if (!makeStringbuf(self, a.next(), text)) return refuse("std::wstringbuf::wstringbuf: no room");
            return true;
        }
        if (dtor) {
            unmakeStringbuf(self);
            if (deleting) heap_.free(self);
            return true;
        }
        if (m == "3strERKSbIwS1_S2_E") {
            if (!setWstr(self + kStr, wstrOf(a.next()))) return refuse("std::wstringbuf::str: no room");
            sbinit(self, sbmode(self));
            return true;
        }
        if (m == "7_M_syncEPwmm") {
            const uint32_t base = a.next(), i = a.next(), o = a.next();
            msync(self, base, i, o);
            return true;
        }
        if (m == "17_M_stringbuf_initESt13_Ios_Openmode") {
            sbinit(self, a.next());
            return true;
        }
        return false;
    }
    case kClsFB: {
        const uint32_t self = a.next();
        if (m == "C1Ev" || m == "C2Ev") {
            if (!fits(self, kSbSize)) return refuse("std::wfilebuf::wfilebuf: no room");
            makeBase(self);
            wr(self, vt_fb + 8);
            return true;
        }
        if (dtor) {
            fileClose(self);
            if (deleting) heap_.free(self);
            return true;
        }
        if (m == "4openEPKcSt13_Ios_Openmode") {
            const std::string path = guestText(memory, a.next(), 4096);
            return answer(fileOpen(self, path, a.next()) ? self : 0);
        }
        if (m == "5closeEv") return answer(fileClose(self) ? self : 0);
        if (m == "7is_openEv") return answer(fileOf(self) ? 1 : 0);
        return false;
    }
    case kClsIOS: {
        if (m == "5imbueERKSt6locale") {
            // The locale it replaced, by value into the caller's room, then
            // the new one copied in and handed to the buffer.
            const uint32_t room = a.next(), self = a.next(), loc = a.next();
            if (room && fits(room, 4)) memory.write<uint32_t>(room, rd(self + kIosLoc));
            if (!sub("__ZNSt6localeC1ERKS_", {self + kIosLoc, loc})) return *ok = false, true;
            if (const uint32_t sb = rd(self + kRdbuf)) {
                uint64_t ignored = 0;
                if (!vcall(sb, kSImbue, {loc}, &ignored)) return *ok = false, true;
            }
            return answer(room);
        }
        const uint32_t self = a.next();
        if (m == "C1Ev" || m == "C2Ev") {
            if (!fits(self, kWIosSize)) return refuse("std::wios::wios: no room");
            const uint32_t vp = rd(self);
            zero(self, kWIosSize);
            wr(self, vp);
            wr(self + kFlags, kFmtSkipws | kFmtDec);
            wr(self + kPrec, 6);
            return true;
        }
        if (dtor) {
            unmakeIos(self);
            if (deleting) heap_.free(self);
            return true;
        }
        if (m == "4initEPSt15basic_streambufIwS1_E") {
            iosInit(self, a.next());
            return true;
        }
        // clear and setstate. An exception mask is honoured as far as the
        // state goes; the throw it would make is not, and is logged.
        if (m == "5clearESt12_Ios_Iostate" || m == "8setstateESt12_Ios_Iostate") {
            uint32_t s = a.next();
            if (m == "8setstateESt12_Ios_Iostate") s |= rd(self + kState);
            if (!rd(self + kRdbuf)) s |= kBadBit;
            wr(self + kState, s);
            if (s & rd(self + kExcept))
                NSLog(@"ios32: a wide stream's state %#x is in its exception mask; not thrown", s);
            return true;
        }
        if (m == "7copyfmtERKS2_") {
            const uint32_t from = a.next();
            if (from != self && fits(from, kWIosSize) && fits(self, kWIosSize)) {
                for (uint32_t off : {kPrec, kWidth, kFlags, kTie, kFill}) wr(self + off, rd(from + off));
                wr8(self + kFillInit, rd8(from + kFillInit));
                if (!sub("__ZNSt6localeaSERKS_", {self + kIosLoc, from + kIosLoc})) return *ok = false, true;
                wr(self + kExcept, rd(from + kExcept));
            }
            return answer(self);
        }
        if (m == "5widenEc") return answer(a.next() & 0xFF);
        if (m == "6narrowEwc") {
            const uint32_t w = a.next(), dfault = a.next() & 0xFF;
            return answer(w < 0x100 ? w : dfault);
        }
        // fill() with no argument: the fill, widened from a space the first
        // time it is asked and remembered, which is what _M_fill_init is for.
        if (m == "4fillEv") return answer(fillOf(self));
        if (m == "4fillEw") {
            const uint32_t was = fillOf(self);
            wr(self + kFill, a.next());
            wr8(self + kFillInit, 1);
            return answer(was);
        }
        // The const readers, out of line: the buffer, the state, and what
        // the state says. operator void* answers the stream itself while
        // neither failbit nor badbit is set, as libstdc++'s does.
        if (m == "5rdbufEv") return answer(rd(self + kRdbuf));
        if (m == "7rdstateEv") return answer(rd(self + kState));
        if (m == "4goodEv") return answer(rd(self + kState) == 0);
        if (m == "3eofEv") return answer((rd(self + kState) & kEofBit) != 0);
        if (m == "3badEv") return answer((rd(self + kState) & kBadBit) != 0);
        if (m == "4failEv" || m == "ntEv")
            return answer((rd(self + kState) & (kBadBit | kFailBit)) != 0);
        if (m == "cvPvEv") return answer((rd(self + kState) & (kBadBit | kFailBit)) ? 0u : self);
        if (m == "5rdbufEPSt15basic_streambufIwS1_E") {
            const uint32_t was = rd(self + kRdbuf), sb = a.next();
            wr(self + kRdbuf, sb);
            wr(self + kState, sb ? 0u : kBadBit);
            return answer(was);
        }
        if (m == "10exceptionsESt12_Ios_Iostate") {
            wr(self + kExcept, a.next());
            return true;
        }
        if (m == "3tieEPSt13basic_ostreamIwS1_E") {
            const uint32_t was = rd(self + kTie);
            wr(self + kTie, a.next());
            return answer(was);
        }
        return false;
    }
    default:
        break;
    }

    // ---- basic_istream<wchar_t>
    if (cls == kClsIS || cls == kClsIOST) {
        const bool io = cls == kClsIOST;
        if (m == "5tellgEv") {
            const uint32_t room = a.next(), self = a.next();
            const uint32_t ios = iosOf(self);
            putPos(room, -1);
            if (!(rd(ios + kState) & (kFailBit | kBadBit)) && rd(ios + kRdbuf)) {
                uint64_t ignored = 0;
                if (!vcall(rd(ios + kRdbuf), kSSeekoff, {room, 0, 0, 1, kModeIn}, &ignored))
                    return *ok = false, true;
            }
            return answer(room);
        }
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        const uint32_t sb = ios ? rd(ios + kRdbuf) : 0;
        auto gcount = [&](uint32_t n) { wr(self + kGcount, n); };
        if (m == "C1EPSt15basic_streambufIwS1_E") {
            const uint32_t vt = vtOf(cls);
            const uint32_t vb = io ? 12 : 8;
            if (!vt || !fits(self, vb + kWIosSize)) return refuse("std::wistream::wistream: no room");
            zero(self, vb);
            wr(self, vt + 12);
            if (io) wr(self + 8, vt + 32);
            iosMake(self + vb, vt + (io ? 52 : 32), a.next());
            return true;
        }
        if (m == "C2EPSt15basic_streambufIwS1_E") {
            // The base-object constructor: the vptrs the VTT names, and init.
            const uint32_t vtt = a.next(), buf = a.next();
            // An iostream's VTT names the virtual base's vptr before the
            // ostream half's, as every VTT here does: see the table group.
            wr(self, rd(vtt));
            if (io) wr(self + 8, rd(vtt + 24));
            const uint32_t at = iosOf(self);
            wr(at, rd(vtt + (io ? 20 : 4)));
            gcount(0);
            iosInit(at, buf);
            return true;
        }
        if (dtor) {
            destroy(self, cls, !isD("D2Ev"));
            if (deleting) heap_.free(self);
            return true;
        }
        if (m == "6gcountEv") return answer(rd(self + kGcount));
        // The extractions, which take the type from the name.
        static const std::pair<const char*, char> kExtract[] = {
            {"rsERi", 'i'}, {"rsERj", 'j'}, {"rsERs", 's'}, {"rsERt", 't'},
            {"rsERl", 'l'}, {"rsERm", 'm'}, {"rsERx", 'x'}, {"rsERy", 'y'},
            {"rsERb", 'b'}, {"rsERf", 'f'}, {"rsERd", 'd'}, {"rsERe", 'e'},
            {"10_M_extractIlEERS2_RT_", 'l'}, {"10_M_extractImEERS2_RT_", 'm'},
            {"10_M_extractIjEERS2_RT_", 'j'}, {"10_M_extractItEERS2_RT_", 't'},
            {"10_M_extractIxEERS2_RT_", 'x'}, {"10_M_extractIyEERS2_RT_", 'y'},
            {"10_M_extractIbEERS2_RT_", 'b'}, {"10_M_extractIfEERS2_RT_", 'f'},
            {"10_M_extractIdEERS2_RT_", 'd'}, {"10_M_extractIeEERS2_RT_", 'e'},
            {"10_M_extractIPvEERS2_RT_", 'p'}, {"rsERPv", 'p'},
        };
        for (const auto& [name, kind] : kExtract) {
            if (m != name) continue;
            const uint32_t out = a.next();
            bool ran = true;
            switch (kind) {
            case 'i': ran = extractInt(self, out, true, 4); break;
            case 'l': ran = extractInt(self, out, true, 4); break;
            case 's': ran = extractInt(self, out, true, 2); break;
            case 'x': ran = extractInt(self, out, true, 8); break;
            case 'j': case 'm': case 'p': ran = extractInt(self, out, false, 4); break;
            case 't': ran = extractInt(self, out, false, 2); break;
            case 'y': ran = extractInt(self, out, false, 8); break;
            case 'b': ran = extractBool(self, out); break;
            case 'f': ran = extractReal(self, out, 4); break;
            default: ran = extractReal(self, out, 8); break;  // a long double is a double here
            }
            if (!ran) return *ok = false, true;
            return answer(self);
        }
        // The unformatted reads: a sentry that skips nothing, the count kept.
        uint32_t c = kEof;
        if (m == "3getEv" || m == "3getERw") {
            const uint32_t out = m == "3getERw" ? a.next() : 0;
            gcount(0);
            bool good = false;
            if (!sentry(self, true, &good)) return *ok = false, true;
            if (good) {
                if (!sbumpc(sb, &c)) return *ok = false, true;
                if (c == kEof) setstate(ios, kEofBit | kFailBit);
                else {
                    gcount(1);
                    if (out) wr(out, c);
                }
            }
            return answer(m == "3getEv" ? c : self);
        }
        if (m == "4peekEv") {
            gcount(0);
            bool good = false;
            if (!sentry(self, true, &good)) return *ok = false, true;
            if (good) {
                if (!sgetc(sb, &c)) return *ok = false, true;
                if (c == kEof) setstate(ios, kEofBit);
            }
            return answer(c);
        }
        if (m == "7putbackEw" || m == "5ungetEv") {
            const bool back = m == "7putbackEw";
            const uint32_t want = back ? a.next() : 0;
            gcount(0);
            bool good = false;
            if (!sentry(self, true, &good)) return *ok = false, true;
            if (good) {
                uint32_t got = kEof;
                if (!sb || !sputbackc(sb, want, !back, &got)) {
                    if (sb) return *ok = false, true;
                }
                if (!sb || got == kEof) setstate(ios, kBadBit);
            }
            return answer(self);
        }
        if (m == "4syncEv") {
            if (!sb) return answer(kEof);
            bool failed = false;
            if (!pubsync(sb, &failed)) return *ok = false, true;
            if (failed) setstate(ios, kBadBit);
            return answer(failed ? kEof : 0);
        }
        if (m == "4readEPwi" || m == "8readsomeEPwi") {
            const uint32_t s = a.next();
            const int32_t n = static_cast<int32_t>(a.next());
            gcount(0);
            bool good = false;
            if (!sentry(self, true, &good)) return *ok = false, true;
            if (good && n > 0) {
                int32_t want = n;
                if (m == "8readsomeEPwi") {
                    const uint32_t g = rd(sb + kGptr), e = rd(sb + kEgptr);
                    int32_t avail = g && g < e ? static_cast<int32_t>((e - g) / 4) : 0;
                    if (!avail) {
                        uint64_t more = 0;
                        if (!vcall(sb, kSShowmanyc, {}, &more)) return *ok = false, true;
                        avail = static_cast<int32_t>(more);
                    }
                    if (avail < 0) setstate(ios, kEofBit);
                    want = std::max<int32_t>(0, std::min<int32_t>(avail, n));
                }
                uint64_t got = 0;
                if (want && !vcall(sb, kSXsgetn, {s, static_cast<uint32_t>(want)}, &got))
                    return *ok = false, true;
                gcount(static_cast<uint32_t>(got));
                if (m == "4readEPwi" && static_cast<int32_t>(got) != n)
                    setstate(ios, kEofBit | kFailBit);
            }
            return answer(m == "4readEPwi" ? self : rd(self + kGcount));
        }
        // getline and get into an array, as gcc 4.2's <istream.tcc>: up to
        // n - 1 characters and a terminator, stopping at the delimiter --
        // which getline takes and counts and get leaves -- with failbit when
        // nothing at all was taken, and for getline when the array filled
        // before the line ended.
        if (m == "7getlineEPwiw" || m == "7getlineEPwi" || m == "3getEPwiw" || m == "3getEPwi") {
            const bool line = m[0] == '7';
            const uint32_t s = a.next();
            const int32_t n = static_cast<int32_t>(a.next());
            const uint32_t delim = (m == "7getlineEPwiw" || m == "3getEPwiw") ? a.next() : '\n';
            uint32_t count = 0, stored = 0, bits = 0;
            gcount(0);
            bool good = false;
            if (!sentry(self, true, &good)) return *ok = false, true;
            if (good) {
                if (!sgetc(sb, &c)) return *ok = false, true;
                while (static_cast<int32_t>(count) + 1 < n && c != kEof && c != delim) {
                    wr(s + 4 * stored, c);
                    ++stored;
                    ++count;
                    uint32_t gone = 0;
                    if (!sbumpc(sb, &gone) || !sgetc(sb, &c)) return *ok = false, true;
                }
                if (c == kEof) {
                    bits |= kEofBit;
                } else if (line && c == delim) {
                    uint32_t gone = 0;
                    if (!sbumpc(sb, &gone)) return *ok = false, true;
                    ++count;
                } else if (line) {
                    bits |= kFailBit;
                }
            }
            if (n > 0) wr(s + 4 * stored, 0);
            gcount(count);
            if (!count) bits |= kFailBit;
            if (bits) setstate(ios, bits);
            return answer(self);
        }
        if (m == "6ignoreEii" || m == "6ignoreEi" || m == "6ignoreEv") {
            const int32_t n = m == "6ignoreEv" ? 1 : static_cast<int32_t>(a.next());
            const uint32_t delim = m == "6ignoreEii" ? a.next() : kEof;
            gcount(0);
            bool good = false;
            if (!sentry(self, true, &good)) return *ok = false, true;
            if (good && n > 0) {
                uint32_t done = 0;
                while (n == INT32_MAX || static_cast<int32_t>(done) < n) {
                    if (!sbumpc(sb, &c)) return *ok = false, true;
                    if (c == kEof) {
                        setstate(ios, kEofBit);
                        break;
                    }
                    ++done;
                    if (delim != kEof && c == delim) break;
                }
                gcount(done);
            }
            return answer(self);
        }
        if (m == "5seekgExSt12_Ios_Seekdir" || m == "5seekgESt4fposI11__mbstate_tE") {
            const bool rel = m == "5seekgExSt12_Ios_Seekdir";
            const uint32_t lo = a.next(), hi = a.next();
            std::vector<uint32_t> w = {0, lo, hi};
            if (rel) {
                w.push_back(a.next());
                w.push_back(kModeIn);
            } else {
                for (int i = 0; i < 32; ++i) w.push_back(0);
                w.push_back(kModeIn);
            }
            if (!(rd(ios + kState) & (kFailBit | kBadBit)) && sb) {
                const uint32_t room = heap_.alloc(16);
                if (!room) return refuse("std::wistream::seekg: no room");
                w[0] = room;
                uint64_t ignored = 0;
                const bool ran = vcall(sb, rel ? kSSeekoff : kSSeekpos, w, &ignored);
                const int64_t at = static_cast<int64_t>(memory.read<uint64_t>(room));
                heap_.free(room);
                if (!ran) return *ok = false, true;
                if (at == -1) setstate(ios, kFailBit);
            }
            return answer(self);
        }
        if (m == "rsEPFRS2_S3_E" || m == "rsEPFRSt8ios_baseS4_E" ||
            m == "rsEPFRSt9basic_iosIwS1_ES5_E") {
            const uint32_t fn = a.next();
            if (fn) {
                std::string why;
                if (!objc.callGuestPointer(fn, {m == "rsEPFRS2_S3_E" ? self : ios}, {}, nullptr, &why))
                    return refuse("a wide stream manipulator: " + why);
            }
            return answer(self);
        }
        if (!io) return false;
    }
    // ---- basic_ostream<wchar_t>
    if (cls == kClsOS || cls == kClsIOST) {
        const bool io = cls == kClsIOST;
        if (m == "5tellpEv") {
            const uint32_t room = a.next(), self = a.next();
            const uint32_t ios = iosOf(self);
            putPos(room, -1);
            if (!(rd(ios + kState) & (kFailBit | kBadBit)) && rd(ios + kRdbuf)) {
                uint64_t ignored = 0;
                if (!vcall(rd(ios + kRdbuf), kSSeekoff, {room, 0, 0, 1, kModeOut}, &ignored))
                    return *ok = false, true;
            }
            return answer(room);
        }
        // An insertion arrives on the ostream, which for an iostream is the
        // half eight bytes in: what it was handed is what it hands back.
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        const uint32_t sb = ios ? rd(ios + kRdbuf) : 0;
        if (!io && m == "C1EPSt15basic_streambufIwS1_E") {
            const uint32_t vt = vtOf(cls);
            if (!vt || !fits(self, 4 + kWIosSize)) return refuse("std::wostream::wostream: no room");
            wr(self, vt + 12);
            iosMake(self + 4, vt + 32, a.next());
            return true;
        }
        if (!io && m == "C2EPSt15basic_streambufIwS1_E") {
            const uint32_t vtt = a.next(), buf = a.next();
            wr(self, rd(vtt));
            const uint32_t at = iosOf(self);
            wr(at, rd(vtt + 4));
            iosInit(at, buf);
            return true;
        }
        if (!io && dtor) {
            destroy(self, cls, !isD("D2Ev"));
            if (deleting) heap_.free(self);
            return true;
        }
        static const std::pair<const char*, char> kInsert[] = {
            {"lsEi", 'i'}, {"lsEj", 'j'}, {"lsEs", 's'}, {"lsEt", 't'},
            {"lsEl", 'l'}, {"lsEm", 'm'}, {"lsEx", 'x'}, {"lsEy", 'y'},
            {"lsEb", 'b'}, {"lsEf", 'f'}, {"lsEd", 'd'}, {"lsEe", 'd'}, {"lsEPKv", 'p'},
            {"9_M_insertIlEERS2_T_", 'l'}, {"9_M_insertImEERS2_T_", 'm'},
            {"9_M_insertIxEERS2_T_", 'x'}, {"9_M_insertIyEERS2_T_", 'y'},
            {"9_M_insertIbEERS2_T_", 'b'}, {"9_M_insertIdEERS2_T_", 'd'},
            {"9_M_insertIeEERS2_T_", 'd'}, {"9_M_insertIPKvEERS2_T_", 'p'},
        };
        for (const auto& [name, kind] : kInsert) {
            if (m != name) continue;
            std::string body;
            const uint32_t basef = rd(ios + kFlags) & (kFmtHex | kFmtOct);
            switch (kind) {
            case 'i': case 'l': {
                const uint32_t v = a.next();
                // A negative int in hexadecimal or octal is its pattern.
                body = intText(ios, v, basef == 0, false);
                break;
            }
            case 's': {
                const uint32_t v = a.next();
                body = basef ? intText(ios, v & 0xFFFF, false, false)
                             : intText(ios, static_cast<uint32_t>(static_cast<int16_t>(v)), true, false);
                break;
            }
            case 'j': case 'm': body = intText(ios, a.next(), false, false); break;
            case 't': body = intText(ios, a.next() & 0xFFFF, false, false); break;
            case 'x': body = intText(ios, a.next64(), basef == 0, true); break;
            case 'y': body = intText(ios, a.next64(), false, true); break;
            case 'b': body = boolText(ios, (a.next() & 0xFF) != 0); break;
            case 'f': body = realText(ios, static_cast<double>(a.nextf())); break;
            case 'd': body = realText(ios, a.nextd()); break;
            default: {
                // A pointer is hexadecimal with its base, num_put's do_put(const void*).
                const uint32_t v = a.next();
                const uint32_t flags = rd(ios + kFlags);
                wr(ios + kFlags, (flags & ~(kFmtHex | kFmtOct | kFmtDec | kFmtUppercase)) |
                                     kFmtHex | kFmtShowbase);
                body = intText(ios, v, false, false);
                wr(ios + kFlags, flags);
                break;
            }
            }
            if (!insert(self, widen(body), true)) return *ok = false, true;
            return answer(self);
        }
        uint32_t c = kEof;
        if (m == "3putEw") {
            const uint32_t ch = a.next();
            if (rd(ios + kState) == 0) {
                if (!sb || !sputc(sb, ch, &c)) {
                    if (sb) return *ok = false, true;
                }
                if (!sb || c == kEof) setstate(ios, kBadBit);
            } else {
                setstate(ios, kFailBit);
            }
            return answer(self);
        }
        if (m == "5writeEPKwi") {
            const uint32_t s = a.next();
            const int32_t n = static_cast<int32_t>(a.next());
            if (rd(ios + kState) == 0 && n > 0) {
                uint32_t wrote = 0;
                if (sb && !sputn(sb, chars(s, static_cast<uint32_t>(n)), &wrote)) return *ok = false, true;
                if (!sb || wrote != static_cast<uint32_t>(n)) setstate(ios, kBadBit);
            }
            return answer(self);
        }
        if (m == "5flushEv") {
            if (!flushIos(ios)) return *ok = false, true;
            return answer(self);
        }
        if (m == "5seekpExSt12_Ios_Seekdir" || m == "5seekpESt4fposI11__mbstate_tE") {
            const bool rel = m == "5seekpExSt12_Ios_Seekdir";
            const uint32_t lo = a.next(), hi = a.next();
            std::vector<uint32_t> w = {0, lo, hi};
            if (rel) w.push_back(a.next());
            else for (int i = 0; i < 32; ++i) w.push_back(0);
            w.push_back(kModeOut);
            if (!(rd(ios + kState) & (kFailBit | kBadBit)) && sb) {
                const uint32_t room = heap_.alloc(16);
                if (!room) return refuse("std::wostream::seekp: no room");
                w[0] = room;
                uint64_t ignored = 0;
                const bool ran = vcall(sb, rel ? kSSeekoff : kSSeekpos, w, &ignored);
                const int64_t at = static_cast<int64_t>(memory.read<uint64_t>(room));
                heap_.free(room);
                if (!ran) return *ok = false, true;
                if (at == -1) setstate(ios, kFailBit);
            }
            return answer(self);
        }
        if (m == "lsEPFRS2_S3_E" || m == "lsEPFRSt8ios_baseS4_E" ||
            m == "lsEPFRSt9basic_iosIwS1_ES5_E") {
            const uint32_t fn = a.next();
            if (fn) {
                std::string why;
                if (!objc.callGuestPointer(fn, {m == "lsEPFRS2_S3_E" ? self : ios}, {}, nullptr, &why))
                    return refuse("a wide stream manipulator: " + why);
            }
            return answer(self);
        }
        return false;
    }
    // ---- the string streams
    if (cls == kClsISS || cls == kClsOSS || cls == kClsSS) {
        const uint32_t implied = cls == kClsISS ? kModeIn : cls == kClsOSS ? kModeOut : 0;
        if (m == "3strEv") {
            const uint32_t out = a.next(), self = a.next();
            if (!giveWstr(out, sbtext(self + shapeOf(cls).buf)))
                return refuse("std::wstringstream::str: no room");
            return answer(out);
        }
        const uint32_t self = a.next();
        const bool c2 = m.compare(0, 2, "C2") == 0;
        if (m == "C1ESt13_Ios_Openmode" || m == "C2ESt13_Ios_Openmode") {
            if (c2) a.next();  // the VTT, whose vptrs the derived class writes after
            if (!makeStringStream(self, cls, a.next() | implied, {}))
                return refuse("a wide string stream's constructor: no room");
            return true;
        }
        if (m == "C1ERKSbIwS1_S2_ESt13_Ios_Openmode" || m == "C2ERKSbIwS1_S2_ESt13_Ios_Openmode" ||
            m == "C1ERKSbIwSt11char_traitsIwESaIwEESt13_Ios_Openmode" ||
            m == "C2ERKSbIwSt11char_traitsIwESaIwEESt13_Ios_Openmode") {
            if (c2) a.next();
            const std::vector<uint32_t> text = wstrOf(a.next());
            if (!makeStringStream(self, cls, a.next() | implied, text))
                return refuse("a wide string stream's constructor: no room");
            return true;
        }
        if (dtor) {
            destroy(self, cls, !isD("D2Ev"));
            if (deleting) heap_.free(self);
            return true;
        }
        if (m == "3strERKSbIwS1_S2_E") {
            const uint32_t sb = self + shapeOf(cls).buf;
            if (!setWstr(sb + kStr, wstrOf(a.next()))) return refuse("std::wstringstream::str: no room");
            sbinit(sb, sbmode(sb));
            return true;
        }
        if (m == "5rdbufEv") return answer(self + shapeOf(cls).buf);
        return false;
    }
    // ---- the file streams
    if (cls == kClsIFS || cls == kClsOFS || cls == kClsFS) {
        const uint32_t implied = cls == kClsIFS ? kModeIn : cls == kClsOFS ? kModeOut : 0;
        const uint32_t self = a.next();
        const uint32_t fb = self + fileBufAt(cls);
        if (m == "C1Ev" || m == "C2Ev") {
            if (m == "C2Ev") a.next();
            if (!makeFileStream(self, cls, std::string(), 0, false))
                return refuse("a wide file stream's constructor: no room");
            return true;
        }
        if (m == "C1EPKcSt13_Ios_Openmode" || m == "C2EPKcSt13_Ios_Openmode") {
            if (m[1] == '2') a.next();
            const std::string path = guestText(memory, a.next(), 4096);
            if (!makeFileStream(self, cls, path, a.next(), true))
                return refuse("a wide file stream's constructor: no room");
            return true;
        }
        if (dtor) {
            destroy(self, cls, !isD("D2Ev"));
            if (deleting) heap_.free(self);
            return true;
        }
        if (m == "4openEPKcSt13_Ios_Openmode") {
            const std::string path = guestText(memory, a.next(), 4096);
            const uint32_t mode = a.next() | implied;
            if (!fileOpen(fb, path, mode)) setstate(iosOf(self), kFailBit);
            else wr(iosOf(self) + kState, 0);
            return true;
        }
        if (m == "5closeEv") {
            if (!fileClose(fb)) setstate(iosOf(self), kFailBit);
            return true;
        }
        if (m == "7is_openEv") return answer(fileOf(fb) ? 1 : 0);
        if (m == "5rdbufEv") return answer(fb);
        return false;
    }

    // ---- numpunct<wchar_t>'s members: the classic locale's punctuation
    if (sym == "__ZNKSt8numpunctIwE16do_decimal_pointEv") { a.next(); return answer('.'); }
    if (sym == "__ZNKSt8numpunctIwE16do_thousands_sepEv") { a.next(); return answer(','); }
    if (sym == "__ZNKSt8numpunctIwE11do_groupingEv") {
        // A narrow std::string, empty: no grouping.
        const uint32_t room = a.next();
        const uint32_t rep = heap_.alloc(16);
        if (!rep || !fits(room, 4)) return refuse("numpunct<wchar_t>::do_grouping: no room");
        memory.write<uint32_t>(rep, 0);
        memory.write<uint32_t>(rep + 4, 1);
        memory.write<uint32_t>(rep + 8, 0);
        memory.write<uint32_t>(rep + 12, 0);
        memory.write<uint32_t>(room, rep + 12);
        return answer(room);
    }
    if (sym == "__ZNKSt8numpunctIwE11do_truenameEv" || sym == "__ZNKSt8numpunctIwE12do_falsenameEv") {
        const uint32_t room = a.next();
        if (!giveWstr(room, widen(sym.find("truename") != std::string::npos ? "true" : "false")))
            return refuse("numpunct<wchar_t>::do_truename: no room");
        return answer(room);
    }
    if (sym == "__ZNSt8numpunctIwED0Ev" || sym == "__ZNSt8numpunctIwED1Ev" ||
        sym == "__ZNSt8numpunctIwED2Ev") {
        return true;  // the classic facet is never released
    }

    // ---- the free functions
    if (sym.compare(0, 5, "__ZSt") != 0) return false;
    auto stringArg = [&](uint32_t s) { return wstrOf(s); };
    if (sym == "__ZSt16__ostream_insertIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_PKS3_i") {
        const uint32_t os = a.next(), s = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        if (!insert(os, n > 0 ? chars(s, static_cast<uint32_t>(n)) : std::vector<uint32_t>(), false))
            return *ok = false, true;
        return answer(os);
    }
    if (sym == "__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_PKS3_") {
        const uint32_t os = a.next(), s = a.next();
        if (!s) {
            setstate(iosOf(os), kBadBit);
            return answer(os);
        }
        std::vector<uint32_t> v;
        for (uint32_t p = s; fits(p, 4) && v.size() < (1u << 20); p += 4) {
            const uint32_t ch = memory.read<uint32_t>(p);
            if (!ch) break;
            v.push_back(ch);
        }
        if (!insert(os, v, false)) return *ok = false, true;
        return answer(os);
    }
    if (sym == "__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_PKc") {
        const uint32_t os = a.next(), s = a.next();
        if (!s) {
            setstate(iosOf(os), kBadBit);
            return answer(os);
        }
        if (!insert(os, widen(guestText(memory, s, 1u << 20)), false)) return *ok = false, true;
        return answer(os);
    }
    if (sym == "__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_c" ||
        sym == "__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_S3_") {
        const uint32_t os = a.next();
        const uint32_t ch = sym.back() == 'c' ? (a.next() & 0xFF) : a.next();
        if (!insert(os, {ch}, false)) return *ok = false, true;
        return answer(os);
    }
    if (sym == "__ZStlsIwSt11char_traitsIwESaIwEERSt13basic_ostreamIT_T0_ES7_RKSbIS4_S5_T1_E") {
        const uint32_t os = a.next(), s = a.next();
        if (!insert(os, stringArg(s), false)) return *ok = false, true;
        return answer(os);
    }
    if (sym == "__ZSt4endlIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_" ||
        sym == "__ZSt4endsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_" ||
        sym == "__ZSt5flushIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_") {
        const uint32_t os = a.next();
        const uint32_t ios = iosOf(os);
        const bool endl = sym.find("4endl") != std::string::npos;
        const bool ends = sym.find("4ends") != std::string::npos;
        if (endl || ends) {
            const uint32_t sb = rd(ios + kRdbuf);
            uint32_t got = kEof;
            if (rd(ios + kState) != 0) setstate(ios, kFailBit);
            else if (!sb) setstate(ios, kBadBit);
            else {
                if (!sputc(sb, endl ? '\n' : 0, &got)) return *ok = false, true;
                if (got == kEof) setstate(ios, kBadBit);
            }
        }
        if (!ends && !flushIos(ios)) return *ok = false, true;
        return answer(os);
    }
    if (sym == "__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_St5_Setw" ||
        sym == "__ZStrsIwSt11char_traitsIwEERSt13basic_istreamIT_T0_ES6_St5_Setw") {
        const uint32_t s = a.next();
        wr(iosOf(s) + kWidth, a.next());
        return answer(s);
    }
    // setbase: the basefield, set as libstdc++'s inline operator does -- 8,
    // 10 and 16 name a base and anything else clears the field, which lets
    // an extraction read the base off the number's own prefix. A guest reads
    // hexadecimal colours from a wistringstream with it.
    if (sym == "__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_St8_Setbase" ||
        sym == "__ZStrsIwSt11char_traitsIwEERSt13basic_istreamIT_T0_ES6_St8_Setbase") {
        const uint32_t s = a.next();
        const uint32_t base = a.next();
        const uint32_t field = base == 8 ? kFmtOct : base == 10 ? kFmtDec : base == 16 ? kFmtHex : 0;
        const uint32_t ios = iosOf(s);
        wr(ios + kFlags, (rd(ios + kFlags) & ~(kFmtDec | kFmtOct | kFmtHex)) | field);
        return answer(s);
    }
    if (sym == "__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_St12_Setprecision") {
        const uint32_t s = a.next();
        wr(iosOf(s) + kPrec, a.next());
        return answer(s);
    }
    if (sym == "__ZStlsIwSt11char_traitsIwEERSt13basic_ostreamIT_T0_ES6_St8_SetfillIS3_E") {
        const uint32_t s = a.next();
        wr(iosOf(s) + kFill, a.next());
        wr8(iosOf(s) + kFillInit, 1);
        return answer(s);
    }
    if (sym == "__ZSt2wsIwSt11char_traitsIwEERSt13basic_istreamIT_T0_ES6_") {
        const uint32_t is = a.next();
        const uint32_t ios = iosOf(is), sb = rd(ios + kRdbuf);
        uint32_t c = kEof;
        while (sb) {
            if (!sgetc(sb, &c)) return *ok = false, true;
            if (c == kEof || !cspace(c)) break;
            uint32_t gone = 0;
            if (!sbumpc(sb, &gone)) return *ok = false, true;
        }
        if (c == kEof) setstate(ios, kEofBit);
        return answer(is);
    }
    // operator>> into one character, an array, or a wstring: a word, which
    // whitespace or the stream's width ends.
    if (sym == "__ZStrsIwSt11char_traitsIwEERSt13basic_istreamIT_T0_ES6_RS3_" ||
        sym == "__ZStrsIwSt11char_traitsIwEERSt13basic_istreamIT_T0_ES6_PS3_" ||
        sym == "__ZStrsIwSt11char_traitsIwESaIwEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_E") {
        const uint32_t is = a.next(), out = a.next();
        const uint32_t ios = iosOf(is);
        bool good = false;
        if (!sentry(is, false, &good)) return *ok = false, true;
        if (!good) return answer(is);
        const uint32_t sb = rd(ios + kRdbuf);
        const bool one = sym.find("ES6_RS3_") != std::string::npos;
        const bool array = sym.find("ES6_PS3_") != std::string::npos;
        uint32_t c = kEof;
        if (one) {
            if (!sbumpc(sb, &c)) return *ok = false, true;
            if (c == kEof) setstate(ios, kEofBit | kFailBit);
            else wr(out, c);
            return answer(is);
        }
        const int32_t width = static_cast<int32_t>(rd(ios + kWidth));
        const uint32_t most = width > 0 ? static_cast<uint32_t>(width) - (array ? 1 : 0)
                                        : (array ? 0x7FFFFFFFu : 0x3FFFFFFu);
        std::vector<uint32_t> word;
        if (!sgetc(sb, &c)) return *ok = false, true;
        while (word.size() < most && c != kEof && !cspace(c)) {
            word.push_back(c);
            uint32_t gone = 0;
            if (!sbumpc(sb, &gone) || !sgetc(sb, &c)) return *ok = false, true;
        }
        wr(ios + kWidth, 0);
        uint32_t bits = c == kEof ? kEofBit : 0;
        if (word.empty()) bits |= kFailBit;
        if (array) {
            for (size_t i = 0; i < word.size(); ++i) wr(out + 4 * static_cast<uint32_t>(i), word[i]);
            wr(out + 4 * static_cast<uint32_t>(word.size()), 0);
        } else if (!word.empty() && !setWstr(out, word)) {
            return refuse("operator>>(wistream&, wstring&): no room");
        }
        if (bits) setstate(ios, bits);
        return answer(is);
    }
    if (sym == "__ZSt7getlineIwSt11char_traitsIwESaIwEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_ES4_" ||
        sym == "__ZSt7getlineIwSt11char_traitsIwESaIwEERSt13basic_istreamIT_T0_ES7_RSbIS4_S5_T1_E") {
        const uint32_t is = a.next(), out = a.next();
        const uint32_t delim = sym.back() == '_' ? a.next() : '\n';
        const uint32_t ios = iosOf(is);
        bool good = false;
        if (!sentry(is, true, &good)) return *ok = false, true;
        if (!good) return answer(is);
        const uint32_t sb = rd(ios + kRdbuf);
        std::vector<uint32_t> line;
        uint32_t c = kEof, taken = 0, bits = 0;
        for (;;) {
            if (!sbumpc(sb, &c)) return *ok = false, true;
            if (c == kEof) {
                bits |= kEofBit;
                break;
            }
            ++taken;
            if (c == delim) break;
            line.push_back(c);
        }
        if (!setWstr(out, line)) return refuse("std::getline(wistream&, wstring&): no room");
        if (!taken) bits |= kFailBit;
        if (bits) setstate(ios, bits);
        return answer(is);
    }
    return false;
}

// Part of core/src/bridge/libc_bridge.mm: LibcBridge::libcxxStreams(), the rest: locales, facets and the wide streams.
    if (sym == "__ZNKSt3__15ctypeIwE5do_isEPKwS3_Pj") {
        a.next();
        const uint32_t lo = a.next(), hi = a.next(), vec = a.next();
        for (uint32_t p = lo, i = 0; p + 4 <= hi; p += 4, ++i)
            if (fits(p, 4)) put(vec, i * 4, wideMask(memory.read<uint32_t>(p)));
        ret32(cpu, hi);
        return true;
    }
    if (sym == "__ZNKSt3__15ctypeIwE10do_scan_isEjPKwS3_" ||
        sym == "__ZNKSt3__15ctypeIwE11do_scan_notEjPKwS3_") {
        a.next();
        const bool want = sym.find("scan_is") != std::string::npos;
        const uint32_t m = a.next(), lo = a.next(), hi = a.next();
        uint32_t p = lo;
        while (p + 4 <= hi && fits(p, 4) && ((wideMask(memory.read<uint32_t>(p)) & m) != 0) != want) p += 4;
        ret32(cpu, p);
        return true;
    }
    if (sym == "__ZNKSt3__15ctypeIwE10do_toupperEw" || sym == "__ZNKSt3__15ctypeIwE10do_tolowerEw") {
        a.next();
        const wint_t c = static_cast<wint_t>(a.next());
        ret32(cpu, static_cast<uint32_t>(sym.find("toupper") != std::string::npos ? ::towupper(c) : ::towlower(c)));
        return true;
    }
    if (sym == "__ZNKSt3__15ctypeIwE10do_toupperEPwPKw" || sym == "__ZNKSt3__15ctypeIwE10do_tolowerEPwPKw") {
        a.next();
        const bool up = sym.find("toupper") != std::string::npos;
        const uint32_t lo = a.next(), hi = a.next();
        for (uint32_t p = lo; p + 4 <= hi; p += 4) {
            if (!fits(p, 4)) break;
            const wint_t c = static_cast<wint_t>(memory.read<uint32_t>(p));
            put(p, 0, static_cast<uint32_t>(up ? ::towupper(c) : ::towlower(c)));
        }
        ret32(cpu, hi);
        return true;
    }
    if (sym == "__ZNKSt3__15ctypeIwE8do_widenEc") {
        a.next();
        ret32(cpu, a.next() & 0xFF);
        return true;
    }
    if (sym == "__ZNKSt3__15ctypeIwE9do_narrowEwc") {
        a.next();
        const uint32_t c = a.next(), dfault = a.next() & 0xFF;
        ret32(cpu, c < 0x80 ? c : dfault);
        return true;
    }
    if (sym == "__ZNKSt3__15ctypeIwE8do_widenEPKcS3_Pw" ||
        sym == "__ZNKSt3__15ctypeIwE9do_narrowEPKwS3_cPc") {
        a.next();
        const bool narrow = sym.find("narrow") != std::string::npos;
        const uint32_t lo = a.next(), hi = a.next();
        const uint32_t dfault = narrow ? (a.next() & 0xFF) : 0;
        const uint32_t dst = a.next();
        if (narrow) {
            for (uint32_t p = lo, i = 0; p + 4 <= hi; p += 4, ++i) {
                const uint32_t c = fits(p, 4) ? memory.read<uint32_t>(p) : 0;
                if (fits(dst + i, 1)) memory.write<uint8_t>(dst + i, static_cast<uint8_t>(c < 0x80 ? c : dfault));
            }
        } else {
            for (uint32_t p = lo, i = 0; p < hi; ++p, ++i)
                if (fits(p, 1)) put(dst, i * 4, memory.read<uint8_t>(p));
        }
        ret32(cpu, hi);
        return true;
    }
    // collate: byte order, which is what the C locale collates by, a copy for
    // transform, and libc++'s own hash -- the PJW one -- so that two equal
    // strings hash alike whichever side hashed them.
    {
        const bool c_cmp = sym == "__ZNKSt3__17collateIcE10do_compareEPKcS3_S3_S3_";
        const bool w_cmp = sym == "__ZNKSt3__17collateIwE10do_compareEPKwS3_S3_S3_";
        const bool c_hash = sym == "__ZNKSt3__17collateIcE7do_hashEPKcS3_";
        const bool w_hash = sym == "__ZNKSt3__17collateIwE7do_hashEPKwS3_";
        const bool c_tr = sym == "__ZNKSt3__17collateIcE12do_transformEPKcS3_";
        const bool w_tr = sym == "__ZNKSt3__17collateIwE12do_transformEPKwS3_";
        if (c_cmp || w_cmp || c_hash || w_hash || c_tr || w_tr) {
            const uint32_t step = (w_cmp || w_hash || w_tr) ? 4 : 1;
            auto readRun = [&](uint32_t lo, uint32_t hi) {
                std::vector<uint32_t> v;
                for (uint32_t p = lo; p + step <= hi && fits(p, step); p += step)
                    v.push_back(step == 4 ? memory.read<uint32_t>(p) : memory.read<uint8_t>(p));
                return v;
            };
            if (c_cmp || w_cmp) {
                a.next();
                const uint32_t lo1 = a.next(), hi1 = a.next(), lo2 = a.next(), hi2 = a.next();
                const std::vector<uint32_t> x = readRun(lo1, hi1), y = readRun(lo2, hi2);
                ret32(cpu, x < y ? 0xFFFFFFFFu : y < x ? 1 : 0);
                return true;
            }
            if (c_hash || w_hash) {
                a.next();
                const uint32_t lo = a.next(), hi = a.next();
                uint32_t h = 0;
                for (uint32_t c : readRun(lo, hi)) {
                    h = (h << 4) + c;
                    const uint32_t g = h & 0xF0000000u;
                    h ^= g | (g >> 24);
                }
                ret32(cpu, h);
                return true;
            }
            const uint32_t out = a.next();
            a.next();
            const uint32_t lo = a.next(), hi = a.next();
            const std::vector<uint32_t> v = readRun(lo, hi);
            if (!fits(out, 12)) { *ok = false; return true; }
            bool wrote = false;
            if (step == 1) {
                GuestLibcxxString<uint8_t> S(memory, heap_);
                S.initRaw(out);
                wrote = S.write(out, std::basic_string<uint8_t>(v.begin(), v.end()));
            } else {
                GuestLibcxxString<uint32_t> S(memory, heap_);
                S.initRaw(out);
                wrote = S.write(out, std::basic_string<uint32_t>(v.begin(), v.end()));
            }
            if (!wrote) *ok = false;
            ret32(cpu, out);
            return true;
        }
    }

    // ---- num_put and num_get, over a streambuf iterator
    //
    // An ostreambuf_iterator or istreambuf_iterator is one word, the
    // streambuf, passed and returned by value. num_put's do_put formats the
    // way <locale> specifies for the C locale -- base, showbase, showpos,
    // uppercase, the float field and precision, then the fill to width at the
    // adjustment the flags choose, and width back to zero -- and writes
    // through the buffer. num_get's do_get reads what the grammar takes and
    // stops on the first character it does not, setting eofbit if it ran out
    // and failbit if there was no number; a value out of range is failbit and
    // the nearest limit, which is C++11's rule and libc++'s.
    constexpr uint32_t kFmtFixed = 0x4, kFmtInternal = 0x10, kFmtScientific = 0x100;
    constexpr uint32_t kFmtShowpoint = 0x400, kFmtShowpos = 0x800;
    auto formatNumber = [&](uint32_t ios, char kind, uint64_t bits) -> std::string {
        const uint32_t flags = word(ios, kIosFlags);
        char spec[32] = "%";
        size_t n = 1;
        if (kind == 'd' || kind == 'e' || kind == 'f') {
            if (flags & kFmtShowpos) spec[n++] = '+';
            if (flags & kFmtShowpoint) spec[n++] = '#';
            const uint32_t field = flags & (kFmtFixed | kFmtScientific);
            int precision = static_cast<int32_t>(word(ios, kIosPrecision));
            char conv = field == kFmtFixed ? 'f' : field == kFmtScientific ? 'e'
                      : field == (kFmtFixed | kFmtScientific) ? 'a' : 'g';
            if (flags & kFmtUppercase) conv = static_cast<char>(::toupper(conv));
            double v;
            if (kind == 'f') {
                float f;
                const uint32_t b32 = static_cast<uint32_t>(bits);
                memcpy(&f, &b32, 4);
                v = f;
            } else {
                memcpy(&v, &bits, 8);
            }
            char buf[512];
            if (conv == 'a' || conv == 'A') {
                spec[n++] = conv;
                spec[n] = 0;
                snprintf(buf, sizeof buf, spec, v);
            } else {
                spec[n++] = '.';
                spec[n++] = '*';
                spec[n++] = conv;
                spec[n] = 0;
                snprintf(buf, sizeof buf, spec, precision < 0 ? 6 : std::min(precision, 100), v);
            }
            return buf;
        }
        if (kind == 'p') {
            char buf[24];
            snprintf(buf, sizeof buf, "0x%x", static_cast<uint32_t>(bits));
            return buf;
        }
        const bool is_signed = kind == 'l' || kind == 'x';
        const bool wide = kind == 'x' || kind == 'y';
        const int64_t sv = wide ? static_cast<int64_t>(bits) : static_cast<int64_t>(static_cast<int32_t>(bits));
        const uint32_t base_field = flags & (kFmtHex | kFmtOct);
        const bool negative = is_signed && sv < 0 && !base_field;
        uint64_t mag = negative ? static_cast<uint64_t>(-(sv + 1)) + 1 : (wide ? bits : (bits & 0xFFFFFFFFu));
        if (is_signed && base_field && !wide) mag = bits & 0xFFFFFFFFu;
        std::string body = number(ios, mag, negative);
        if (!negative && is_signed && !base_field && (flags & kFmtShowpos)) body.insert(body.begin(), '+');
        return body;
    };
    // The fill to width, with internal padding going after a sign or a base
    // prefix; and width back to zero, which every formatted output owes.
    auto pad = [&](uint32_t ios, const std::string& body, uint32_t fill_c) -> std::vector<uint32_t> {
        const int32_t width = static_cast<int32_t>(word(ios, kIosWidth));
        const uint32_t flags = word(ios, kIosFlags);
        std::vector<uint32_t> out(body.begin(), body.end());
        for (uint32_t& c : out) c &= 0xFF;
        if (width > 0 && static_cast<size_t>(width) > out.size()) {
            const size_t extra = static_cast<size_t>(width) - out.size();
            const uint32_t adjust = flags & (kFmtLeft | kFmtInternal | 0x80);
            size_t at = 0;
            if (adjust == kFmtLeft) {
                at = out.size();
            } else if (adjust == kFmtInternal) {
                if (!out.empty() && (out[0] == '-' || out[0] == '+')) at = 1;
                else if (out.size() >= 2 && out[0] == '0' && (out[1] == 'x' || out[1] == 'X')) at = 2;
            }
            out.insert(out.begin() + static_cast<long>(at), extra, fill_c);
        }
        put(ios, kIosWidth, 0);
        return out;
    };
    // Characters out through a streambuf of either width, by its own xsputn
    // when the guest gave it one and by the put area and overflow otherwise.
    // A null streambuf, or one that took fewer than it was given, is a failed
    // iterator, which is a null one.
    auto putChars = [&](uint32_t sb, const std::vector<uint32_t>& chars, bool wide) -> uint32_t {
        if (!sb) return 0;
        if (const auto std_it = cxx_std_bufs_.find(sb); std_it != cxx_std_bufs_.end()) {
            std::string& line = cxx_std_line_[std_it->second];
            for (uint32_t c : chars) {
                if (c == '\n') {
                    if (++std_stream_lines_ <= 2000) NSLog(@"ios32: guest std::__1 stream %d: %s", std_it->second, line.c_str());
                    line.clear();
                } else if (line.size() < 4096) {
                    if (c < 0x80) line.push_back(static_cast<char>(c));
                    else line += "?";
                }
            }
            return sb;
        }
        const uint32_t step = wide ? 4 : 1;
        if (const uint32_t fn = guestSlot(sb, kSlotXsputn)) {
            const uint32_t n = static_cast<uint32_t>(chars.size());
            const uint32_t buf = heap_.alloc(n * step + 4);
            if (!buf) return 0;
            for (uint32_t i = 0; i < n; ++i) {
                if (wide) memory.write<uint32_t>(buf + i * 4, chars[i]);
                else memory.write<uint8_t>(buf + i, static_cast<uint8_t>(chars[i]));
            }
            uint32_t got = 0;
            const bool went = callSlot(fn, {sb, buf, n}, &got);
            heap_.free(buf);
            return went && got == n ? sb : 0;
        }
        for (uint32_t c : chars) {
            const uint32_t p = word(sb, kSbPptr), e = word(sb, kSbEpptr);
            if (p && p < e && fits(p, step) && memory.isWritable(p)) {
                if (wide) memory.write<uint32_t>(p, c);
                else memory.write<uint8_t>(p, static_cast<uint8_t>(c));
                put(sb, kSbPptr, p + step);
                continue;
            }
            const uint32_t fn = guestSlot(sb, kSlotOverflow);
            uint32_t r = kEof;
            if (!fn || !callSlot(fn, {sb, c}, &r) || r == kEof) return 0;
        }
        return sb;
    };
    {
        // do_put(iterator, ios_base&, fill, value): this in r0, the iterator
        // in r1, the ios_base in r2, the fill in r3, the value on the stack.
        static const struct { const char* sym; char kind; bool wide; } kPuts[] = {
            {"__ZNKSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_putES4_RNS_8ios_baseEcb", 'b', false},
            {"__ZNKSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_putES4_RNS_8ios_baseEcl", 'l', false},
            {"__ZNKSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_putES4_RNS_8ios_baseEcx", 'x', false},
            {"__ZNKSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_putES4_RNS_8ios_baseEcm", 'm', false},
            {"__ZNKSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_putES4_RNS_8ios_baseEcy", 'y', false},
            {"__ZNKSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_putES4_RNS_8ios_baseEcd", 'd', false},
            {"__ZNKSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_putES4_RNS_8ios_baseEce", 'e', false},
            {"__ZNKSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_putES4_RNS_8ios_baseEcPKv", 'p', false},
            {"__ZNKSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE6do_putES4_RNS_8ios_baseEwb", 'b', true},
            {"__ZNKSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE6do_putES4_RNS_8ios_baseEwl", 'l', true},
            {"__ZNKSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE6do_putES4_RNS_8ios_baseEwx", 'x', true},
            {"__ZNKSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE6do_putES4_RNS_8ios_baseEwm", 'm', true},
            {"__ZNKSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE6do_putES4_RNS_8ios_baseEwy", 'y', true},
            {"__ZNKSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE6do_putES4_RNS_8ios_baseEwd", 'd', true},
            {"__ZNKSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE6do_putES4_RNS_8ios_baseEwe", 'e', true},
            {"__ZNKSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE6do_putES4_RNS_8ios_baseEwPKv", 'p', true},
        };
        for (const auto& p : kPuts) {
            if (sym != p.sym) continue;
            a.next();
            const uint32_t sb = a.next(), ios = a.next(), fill_c = a.next();
            const bool two = p.kind == 'x' || p.kind == 'y' || p.kind == 'd' || p.kind == 'e';
            const uint64_t bits = two ? a.next64() : a.next();
            std::string body;
            if (p.kind == 'b') {
                const bool v = (bits & 0xFF) != 0;
                body = (word(ios, kIosFlags) & kFmtBoolalpha) ? (v ? "true" : "false") : (v ? "1" : "0");
            } else {
                body = formatNumber(ios, p.kind, bits);
            }
            ret32(cpu, putChars(sb, pad(ios, body, p.wide ? fill_c : (fill_c & 0xFF)), p.wide));
            return true;
        }
    }
    // Characters in through an istreambuf_iterator's streambuf. A wide
    // stream's are four bytes each in its get area; reading_wide says which,
    // for the extractions below that serve both.
    bool reading_wide = false;
    auto peekChar = [&](uint32_t sb, uint32_t* c) -> bool {
        *c = kEof;
        if (!sb || cxx_std_bufs_.count(sb)) return true;
        const uint32_t g = word(sb, kSbGptr), e = word(sb, kSbEgptr);
        const uint32_t width = reading_wide ? 4 : 1;
        if (g && g + width <= e && fits(g, width)) {
            *c = reading_wide ? memory.read<uint32_t>(g) : memory.read<uint8_t>(g);
            return true;
        }
        if (const uint32_t fn = guestSlot(sb, kSlotUnderflow)) return callSlot(fn, {sb}, c);
        return true;
    };
    auto takeChar = [&](uint32_t sb, uint32_t* c) -> bool {
        *c = kEof;
        if (!sb || cxx_std_bufs_.count(sb)) return true;
        if (!reading_wide) return sbumpc(sb, c);
        const uint32_t g = word(sb, kSbGptr), e = word(sb, kSbEgptr);
        if (g && g + 4 <= e && fits(g, 4)) {
            *c = memory.read<uint32_t>(g);
            put(sb, kSbGptr, g + 4);
            return true;
        }
        if (const uint32_t fn = guestSlot(sb, kSlotUflow)) return callSlot(fn, {sb}, c);
        return true;
    };
    // The longest run the grammar could take, read a character at a time.
    auto gatherNumber = [&](uint32_t sb, char kind, uint32_t base, bool* at_eof) -> std::string {
        std::string text;
        *at_eof = false;
        const bool real = kind == 'f' || kind == 'd' || kind == 'e';
        for (;;) {
            uint32_t c = kEof;
            if (!peekChar(sb, &c)) break;
            if (c == kEof) { *at_eof = true; break; }
            // A wide character past ASCII is no digit, whatever its low byte.
            if (reading_wide && c > 0x7F) break;
            const char ch = static_cast<char>(c & 0xFF);
            bool takes = false;
            if ((ch == '+' || ch == '-') && (text.empty() || (real && (text.back() == 'e' || text.back() == 'E'))))
                takes = true;
            else if (isdigit(static_cast<unsigned char>(ch)))
                takes = real || base != 8 || ch < '8';
            else if (real && (ch == '.' || ch == 'e' || ch == 'E'))
                takes = true;
            else if ((base == 16 || base == 0 || kind == 'p') && (ch == 'x' || ch == 'X'))
                takes = text == "0" || text == "+0" || text == "-0";
            else if ((base == 16 || (base == 0 && text.find_first_of("xX") != std::string::npos) || kind == 'p') &&
                     isxdigit(static_cast<unsigned char>(ch)))
                takes = true;
            if (!takes) break;
            if (!takeChar(sb, &c)) break;
            text.push_back(ch);
        }
        return text;
    };
    // A number of one kind out of a buffer into the guest's slot, as num_get
    // reads it: *bits gets eofbit if the characters ran out and failbit if
    // there was no number or it did not fit, in which case the slot holds 0
    // or the nearest limit.
    auto parseInto = [&](uint32_t sb, uint32_t ios, char kind, uint32_t slot, uint32_t* bits) -> bool {
        *bits = 0;
        const uint32_t flags = word(ios, kIosFlags);
        const uint32_t field = flags & (kFmtHex | kFmtOct | kFmtDec);
        uint32_t base = field == kFmtHex ? 16 : field == kFmtOct ? 8 : field == kFmtDec ? 10 : 0;
        if (kind == 'p') base = 16;
        auto store = [&](uint64_t v, uint32_t size) {
            if (!fits(slot, size) || !memory.isWritable(slot)) return;
            if (size == 1) memory.write<uint8_t>(slot, static_cast<uint8_t>(v));
            else if (size == 2) memory.write<uint16_t>(slot, static_cast<uint16_t>(v));
            else if (size == 4) memory.write<uint32_t>(slot, static_cast<uint32_t>(v));
            else memory.writeBytes(slot, &v, 8);
        };
        if (kind == 'b' && (flags & kFmtBoolalpha)) {
            // "true" or "false", taken while what has been read is still the
            // front of one of them.
            std::string got;
            bool at_eof = false;
            for (;;) {
                uint32_t c = kEof;
                if (!peekChar(sb, &c) || c == kEof) { at_eof = c == kEof; break; }
                if (reading_wide && c > 0x7F) break;
                const std::string next = got + static_cast<char>(c & 0xFF);
                if (std::string("true").compare(0, next.size(), next) != 0 &&
                    std::string("false").compare(0, next.size(), next) != 0)
                    break;
                takeChar(sb, &c);
                got = next;
                if (got == "true" || got == "false") break;
            }
            if (at_eof) *bits |= kEofBit;
            if (got == "true") store(1, 1);
            else if (got == "false") store(0, 1);
            else { store(0, 1); *bits |= kFailBit; }
            return true;
        }
        bool at_eof = false;
        const std::string text = gatherNumber(sb, kind, base, &at_eof);
        if (at_eof) *bits |= kEofBit;
        char* end = nullptr;
        errno = 0;
        const bool real = kind == 'f' || kind == 'd' || kind == 'e';
        if (real) {
            const double v = text.empty() ? 0.0 : ::strtod(text.c_str(), &end);
            const bool bad = text.empty() || end != text.c_str() + text.size();
            if (bad) *bits |= kFailBit;
            if (kind == 'f') {
                const float f = bad ? 0.0f : static_cast<float>(v);
                if (!bad && (errno == ERANGE || std::isinf(f) != std::isinf(v))) *bits |= kFailBit;
                uint32_t fb;
                memcpy(&fb, &f, 4);
                store(fb, 4);
            } else {
                if (errno == ERANGE) *bits |= kFailBit;
                uint64_t db;
                const double dv = bad ? 0.0 : v;
                memcpy(&db, &dv, 8);
                store(db, 8);
            }
            return true;
        }
        const bool is_unsigned = kind == 't' || kind == 'j' || kind == 'm' || kind == 'y' || kind == 'p';
        const uint32_t size = kind == 'b' ? 1 : (kind == 's' || kind == 't') ? 2
                            : (kind == 'x' || kind == 'y') ? 8 : 4;
        if (text.empty()) {
            store(0, size);
            *bits |= kFailBit;
            return true;
        }
        if (is_unsigned) {
            unsigned long long v = ::strtoull(text.c_str(), &end, static_cast<int>(base));
            if (end != text.c_str() + text.size()) { store(0, size); *bits |= kFailBit; return true; }
            const unsigned long long max = size == 2 ? 0xFFFFull : size == 4 ? 0xFFFFFFFFull : ~0ull;
            if (errno == ERANGE || (v > max && text[0] != '-')) { v = max; *bits |= kFailBit; }
            store(v, size);
            return true;
        }
        long long v = ::strtoll(text.c_str(), &end, static_cast<int>(base));
        if (end != text.c_str() + text.size()) { store(0, size); *bits |= kFailBit; return true; }
        const long long lo = size == 1 ? 0 : size == 2 ? -32768 : size == 4 ? INT32_MIN : INT64_MIN;
        const long long hi = size == 1 ? 1 : size == 2 ? 32767 : size == 4 ? INT32_MAX : INT64_MAX;
        if (kind == 'b') {
            // Anything but 0 or 1 is failbit, and true.
            if (v != 0 && v != 1) { *bits |= kFailBit; v = 1; }
        } else if (errno == ERANGE || v < lo || v > hi) {
            v = v < lo || (errno == ERANGE && text[0] == '-') ? lo : hi;
            *bits |= kFailBit;
        }
        store(static_cast<uint64_t>(v), size);
        return true;
    };
    {
        // do_get(in, end, ios_base&, iostate&, value&): this in r0, the two
        // iterators in r1 and r2, the ios_base in r3, then the state and the
        // value on the stack.
        static const struct { const char* sym; char kind; } kGets[] = {
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRb", 'b'},
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRl", 'l'},
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRx", 'x'},
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRt", 't'},
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjS8_", 'j'},
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRm", 'm'},
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRy", 'y'},
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRf", 'f'},
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRd", 'd'},
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRe", 'e'},
            {"__ZNKSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_getES4_S4_RNS_8ios_baseERjRPv", 'p'},
        };
        for (const auto& g : kGets) {
            if (sym != g.sym) continue;
            a.next();
            const uint32_t sb = a.next();
            a.next();  // end, which is the end of the same buffer
            const uint32_t ios = a.next(), state = a.next(), slot = a.next();
            uint32_t bits = 0;
            const bool ok_value = parseInto(sb, ios, g.kind, slot, &bits);
            (void)ok_value;
            put(state, 0, bits);
            uint32_t c = kEof;
            peekChar(sb, &c);
            ret32(cpu, c == kEof ? 0 : sb);
            return true;
        }
    }
    // time_put: strftime over the guest's struct tm, which on this ABI is
    // nine ints, a long and a pointer -- the guest's strftime, whose
    // conversions that read a zone are written out from the guest's tm and
    // zone (guestTimeFormat), as libc++'s strftime_l would have them.
    struct GuestTimeOf {
        struct tm host;
        tz::Tm guest;
        uint32_t zone_at = 0;
    };
    auto hostTm = [&](uint32_t at, GuestTimeOf* t) -> bool {
        memset(&t->host, 0, sizeof t->host);
        if (!fits(at, 36) || !readGuestTm(at, &t->guest, &t->zone_at)) return false;
        struct tm& h = t->host;
        int* f[] = {&h.tm_sec, &h.tm_min, &h.tm_hour, &h.tm_mday, &h.tm_mon,
                    &h.tm_year, &h.tm_wday, &h.tm_yday, &h.tm_isdst};
        const int32_t g[] = {t->guest.sec, t->guest.min, t->guest.hour, t->guest.mday, t->guest.mon,
                             t->guest.year, t->guest.wday, t->guest.yday, t->guest.isdst};
        for (int i = 0; i < 9; ++i) *f[i] = g[i];
        h.tm_gmtoff = t->guest.gmtoff;
        return true;
    };
    auto strftimeChars = [&](const GuestTimeOf& t, const std::string& spec) -> std::vector<uint32_t> {
        char buf[256];
        const std::string fmt = guestTimeFormat(spec, t.guest, t.zone_at);
        const size_t n = strftime(buf, sizeof buf, fmt.c_str(), &t.host);
        return std::vector<uint32_t>(buf, buf + n);
    };
    if (sym == "__ZNKSt3__18time_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE6do_putES4_RNS_8ios_baseEcPK2tmcc") {
        a.next();
        const uint32_t sb = a.next();
        a.next();  // the ios_base
        a.next();  // the fill, which strftime has no use for
        const uint32_t tm_at = a.next();
        const char fmt = static_cast<char>(a.next() & 0xFF), mod = static_cast<char>(a.next() & 0xFF);
        GuestTimeOf t;
        hostTm(tm_at, &t);
        std::string spec = "%";
        if (mod) spec.push_back(mod);
        spec.push_back(fmt);
        std::vector<uint32_t> chars = strftimeChars(t, spec);
        for (uint32_t& c : chars) c &= 0xFF;
        ret32(cpu, putChars(sb, chars, false));
        return true;
    }
    if (sym == "__ZNKSt3__18time_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE3putES4_RNS_8ios_baseEcPK2tmPKcSC_") {
        // The pattern walked: a conversion, with its modifier, goes to
        // strftime; anything else is copied.
        a.next();
        uint32_t sb = a.next();
        a.next();
        a.next();
        const uint32_t tm_at = a.next(), pb = a.next(), pe = a.next();
        GuestTimeOf t;
        hostTm(tm_at, &t);
        std::vector<uint32_t> chars;
        for (uint32_t p = pb; p < pe && fits(p, 1); ++p) {
            const char ch = static_cast<char>(memory.read<uint8_t>(p));
            if (ch != '%' || p + 1 >= pe) {
                chars.push_back(static_cast<uint8_t>(ch));
                continue;
            }
            std::string spec = "%";
            char next = static_cast<char>(memory.read<uint8_t>(++p));
            if ((next == 'E' || next == 'O') && p + 1 < pe) {
                spec.push_back(next);
                next = static_cast<char>(memory.read<uint8_t>(++p));
            }
            spec.push_back(next);
            for (uint32_t c : strftimeChars(t, spec)) chars.push_back(c & 0xFF);
        }
        ret32(cpu, putChars(sb, chars, false));
        return true;
    }

    // ---- basic_istream<char>'s extractions and reads
    //
    // libc++ keeps every one of these out of line, so between them they see
    // everything a guest extracts. The sentry is the one <istream> declares:
    // flush the tie, skip whitespace unless told not to, and say whether the
    // extraction may go ahead.
    auto sentryIn = [&](uint32_t self, bool noskipws) -> bool {
        const uint32_t ios = iosOf(self);
        if (!goodOf(ios)) {
            setstate(ios, kFailBit);
            return false;
        }
        if (const uint32_t tie = word(ios, kIosTie)) {
            const uint32_t tsb = rdbufOf(iosOf(tie));
            if (const uint32_t fn = tsb ? guestSlot(tsb, kSlotSync) : 0) {
                uint32_t r = 0;
                callSlot(fn, {tsb}, &r);
            }
        }
        if (!noskipws && (word(ios, kIosFlags) & kFmtSkipws)) {
            const uint32_t sb = rdbufOf(ios);
            for (;;) {
                uint32_t c = kEof;
                if (!peekChar(sb, &c)) break;
                if (c == kEof) {
                    setstate(ios, kFailBit | kEofBit);
                    return false;
                }
                if (!isspace(static_cast<int>(c & 0xFF))) break;
                takeChar(sb, &c);
            }
        }
        return goodOf(ios);
    };
    if (sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE6sentryC1ERS3_b" ||
        sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE6sentryC2ERS3_b") {
        const uint32_t self = a.next(), is = a.next();
        const bool noskip = (a.next() & 0xFF) != 0;
        const bool good = sentryIn(is, noskip);
        if (fits(self, 1)) memory.write<uint8_t>(self, good ? 1 : 0);
        return true;
    }
    {
        static const struct { const char* sym; char kind; } kExtract[] = {
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERb", 'b'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERs", 's'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERt", 't'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERi", 'i'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERj", 'j'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERl", 'l'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERm", 'm'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERx", 'x'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERy", 'y'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERf", 'f'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERd", 'd'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERe", 'e'},
            {"__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEErsERPv", 'p'},
        };
        for (const auto& x : kExtract) {
            if (sym != x.sym) continue;
            const uint32_t self = a.next(), slot = a.next();
            const uint32_t ios = iosOf(self);
            if (sentryIn(self, false)) {
                uint32_t bits = 0;
                parseInto(rdbufOf(ios), ios, x.kind, slot, &bits);
                setstate(ios, bits);
            }
            ret32(cpu, self);
            return true;
        }
    }
    if (sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE4readEPci") {
        const uint32_t self = a.next(), dst = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        const uint32_t ios = iosOf(self);
        size_t got = 0;
        put(self, kIsGcount, 0);
        if (sentryIn(self, true) && n > 0) {
            if (!defaultXsgetn(rdbufOf(ios), dst, static_cast<size_t>(n), &got)) { *ok = false; return true; }
            if (got < static_cast<size_t>(n)) setstate(ios, kFailBit | kEofBit);
        }
        put(self, kIsGcount, static_cast<uint32_t>(got));
        ret32(cpu, self);
        return true;
    }
    // getline and get over a character array: at most n - 1 characters and a
    // terminator. getline takes the delimiter and counts it; get leaves it in
    // the stream. Filling the array first is failbit for getline only.
    if (sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE7getlineEPcic" ||
        sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE3getEPcic") {
        const bool getline = sym.find("7getline") != std::string::npos;
        const uint32_t self = a.next(), dst = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        const uint8_t delim = static_cast<uint8_t>(a.next() & 0xFF);
        const uint32_t ios = iosOf(self);
        uint32_t count = 0, stored = 0;
        bool hit_delim = false, hit_eof = false;
        if (sentryIn(self, true)) {
            const uint32_t sb = rdbufOf(ios);
            while (true) {
                uint32_t c = kEof;
                if (!peekChar(sb, &c)) break;
                if (c == kEof) { hit_eof = true; break; }
                if ((c & 0xFF) == delim) {
                    hit_delim = true;
                    if (getline) {
                        takeChar(sb, &c);
                        ++count;
                    }
                    break;
                }
                if (n <= 0 || stored + 1 >= static_cast<uint32_t>(n)) break;
                takeChar(sb, &c);
                if (fits(dst + stored, 1)) memory.write<uint8_t>(dst + stored, static_cast<uint8_t>(c));
                ++stored;
                ++count;
            }
            uint32_t bits = hit_eof ? kEofBit : 0;
            if (!count) bits |= kFailBit;
            if (getline && !hit_delim && !hit_eof && n > 0 && stored + 1 >= static_cast<uint32_t>(n))
                bits |= kFailBit;
            if (bits) setstate(ios, bits);
        }
        if (n > 0 && fits(dst + stored, 1)) memory.write<uint8_t>(dst + stored, 0);
        put(self, kIsGcount, count);
        ret32(cpu, self);
        return true;
    }
    // get(streambuf&, delim): characters into another streambuf up to the
    // delimiter, which stays in this stream, or the end, or the first one the
    // other buffer will not take. Nothing moved is failbit.
    if (sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE3getERNS_15basic_streambufIcS2_EEc") {
        const uint32_t self = a.next(), dest = a.next();
        const uint8_t delim = static_cast<uint8_t>(a.next() & 0xFF);
        const uint32_t ios = iosOf(self);
        uint32_t count = 0, bits = 0;
        if (sentryIn(self, true)) {
            const uint32_t sb = rdbufOf(ios);
            for (;;) {
                uint32_t c = kEof;
                if (!peekChar(sb, &c)) { *ok = false; return true; }
                if (c == kEof) { bits |= kEofBit; break; }
                if ((c & 0xFF) == delim) break;
                if (!putChars(dest, {c & 0xFF}, false)) break;
                if (!takeChar(sb, &c)) { *ok = false; return true; }
                ++count;
            }
        }
        if (!count) bits |= kFailBit;
        if (bits) setstate(ios, bits);
        put(self, kIsGcount, count);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE6ignoreEii") {
        // Up to n characters, or until the delimiter, which is taken too. The
        // largest streamsize means no limit at all.
        const uint32_t self = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        const uint32_t delim = a.next();
        const uint32_t ios = iosOf(self);
        uint32_t count = 0;
        if (sentryIn(self, true)) {
            const uint32_t sb = rdbufOf(ios);
            while (n == 0x7FFFFFFF || static_cast<int32_t>(count) < n) {
                uint32_t c = kEof;
                if (!takeChar(sb, &c)) break;
                if (c == kEof) { setstate(ios, kEofBit); break; }
                ++count;
                if (delim != kEof && (c & 0xFF) == (delim & 0xFF)) break;
            }
        }
        put(self, kIsGcount, count);
        ret32(cpu, self);
        return true;
    }
    // seekg and tellg go through the buffer's own seekoff -- which is the
    // guest's, for the stringbufs and filebufs these apps instantiate -- and
    // a pos_type comes back through a hidden pointer: an mbstate_t and then
    // the 64-bit offset at +128.
    auto seekoffVia = [&](uint32_t sb, uint64_t off, uint32_t dir, uint32_t which, int64_t* at) -> bool {
        *at = -1;
        const uint32_t fn = guestSlot(sb, 4);
        if (!fn) return true;
        const uint32_t pos = heap_.alloc(kPosSize);
        if (!pos) return false;
        memset(memory.host(pos), 0, kPosSize);
        uint32_t r = 0;
        const bool went = callSlot(fn, {pos, sb, static_cast<uint32_t>(off),
                                        static_cast<uint32_t>(off >> 32), dir, which}, &r);
        *at = static_cast<int64_t>(static_cast<uint64_t>(memory.read<uint32_t>(pos + kPosOff)) |
                                   (static_cast<uint64_t>(memory.read<uint32_t>(pos + kPosOff + 4)) << 32));
        heap_.free(pos);
        return went;
    };
    if (sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE5seekgExNS_8ios_base7seekdirE") {
        const uint32_t self = a.next();
        const uint64_t off = a.next64();
        const uint32_t dir = a.next();
        const uint32_t ios = iosOf(self);
        put(ios, kIosState, stateOf(ios) & ~kEofBit);
        int64_t at = -1;
        if (stateOf(ios) == 0) {
            if (!seekoffVia(rdbufOf(ios), off, dir, 0x08, &at)) { *ok = false; return true; }
            if (at == -1) setstate(ios, kFailBit);
        }
        ret32(cpu, self);
        return true;
    }
    // seekg to a pos_type, which arrives by value: 136 bytes of mbstate_t and
    // offset, the first twelve in r1..r3 and the rest on the stack, so the
    // offset is the 33rd and 34th words. An absolute seek is seekoff from the
    // beginning; a guest may rewind its archives this way.
    if (sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE5seekgENS_4fposI11__mbstate_tEE") {
        const uint32_t self = a.next();
        for (int i = 0; i < 32; ++i) a.next();  // the state, and the offset's place in it
        const uint64_t off = a.next64();
        const uint32_t ios = iosOf(self);
        put(ios, kIosState, stateOf(ios) & ~kEofBit);
        int64_t at = -1;
        if (stateOf(ios) == 0) {
            if (!seekoffVia(rdbufOf(ios), off, 0, 0x08, &at)) { *ok = false; return true; }
            if (at == -1) setstate(ios, kFailBit);
        }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEE5tellgEv") {
        const uint32_t out = a.next(), self = a.next();
        const uint32_t ios = iosOf(self);
        int64_t at = -1;
        if (stateOf(ios) == 0 && !seekoffVia(rdbufOf(ios), 0, 1, 0x08, &at)) { *ok = false; return true; }
        if (fits(out, kPosSize)) {
            memset(memory.host(out), 0, kPosSize);
            memory.write<uint32_t>(out + kPosOff, static_cast<uint32_t>(at));
            memory.write<uint32_t>(out + kPosOff + 4, static_cast<uint32_t>(static_cast<uint64_t>(at) >> 32));
        }
        ret32(cpu, out);
        return true;
    }

    // ---- basic_ostream<char>'s remaining insertions
    if (sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEd" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEf" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEe" ||
        sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEPKv") {
        const char kind = sym.find("lsEPKv") != std::string::npos ? 'p' : sym[sym.size() - 1];
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        uint64_t bits = 0;
        if (kind == 'f') {
            // A float arrives as one word under softfp, and is printed as the
            // double it is promoted to.
            bits = a.next();
        } else if (kind == 'p') {
            bits = a.next();
        } else {
            bits = a.next64();
        }
        const std::string body = formatNumber(ios, kind == 'e' ? 'd' : kind, bits);
        if (goodOf(ios) && !insert(self, body)) { *ok = false; return true; }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEPNS_15basic_streambufIcS2_EE") {
        // Everything the source has, until it runs out or this stream will
        // take no more. A null source is badbit; nothing inserted is failbit.
        const uint32_t self = a.next(), in = a.next();
        const uint32_t ios = iosOf(self);
        if (!in) {
            setstate(ios, kBadBit);
        } else if (goodOf(ios)) {
            uint32_t copied = 0;
            const uint32_t out_sb = rdbufOf(ios);
            for (;;) {
                uint32_t c = kEof;
                if (!peekChar(in, &c) || c == kEof) break;
                if (!putChars(out_sb, {c & 0xFF}, false)) break;
                takeChar(in, &c);
                ++copied;
            }
            if (!copied) setstate(ios, kFailBit);
        }
        ret32(cpu, self);
        return true;
    }

    // ---- ios_base's remaining members
    if (sym == "__ZNSt3__18ios_base16__call_callbacksENS0_5eventE") {
        // Each registered callback, last first: (event, ios_base&, index).
        const uint32_t self = a.next(), ev = a.next();
        const uint32_t fns = word(self, 32), idx = word(self, 36), n = word(self, 40);
        for (uint32_t i = n; i-- > 0;) {
            const uint32_t fn = fits(fns, 4 * (i + 1)) ? memory.read<uint32_t>(fns + 4 * i) : 0;
            const uint32_t index = fits(idx, 4 * (i + 1)) ? memory.read<uint32_t>(idx + 4 * i) : 0;
            uint32_t r = 0;
            if (fn && !callSlot(fn, {ev, self, index}, &r)) { *ok = false; return true; }
        }
        return true;
    }
    if (sym == "__ZNSt3__18ios_base7copyfmtERKS0_") {
        // Everything but the state and the buffer: the format, the locale,
        // and copies of the callback and storage arrays, which ~ios_base will
        // free as its own.
        const uint32_t self = a.next(), from = a.next();
        if (!fits(self, kIosBaseSize) || !fits(from, kIosBaseSize)) { *ok = false; return true; }
        put(self, kIosFlags, word(from, kIosFlags));
        put(self, kIosPrecision, word(from, kIosPrecision));
        put(self, kIosWidth, word(from, kIosWidth));
        const uint32_t loc = word(from, kIosLoc), was = word(self, kIosLoc);
        locRef(loc, +1);
        put(self, kIosLoc, loc);
        locRef(was, -1);
        auto copyArray = [&](uint32_t src_at, uint32_t n, uint32_t elem) -> uint32_t {
            if (!src_at || !n) return 0;
            const uint32_t dst = heap_.alloc(n * elem);
            if (dst && fits(src_at, n * elem)) memcpy(memory.host(dst), memory.host(src_at), n * elem);
            return dst;
        };
        for (const uint32_t at : {32u, 36u, 48u, 60u}) {
            if (const uint32_t old = word(self, at)) heap_.free(old);
        }
        const uint32_t ne = word(from, 40), ni = word(from, 52), np = word(from, 64);
        put(self, 32, copyArray(word(from, 32), ne, 4));
        put(self, 36, copyArray(word(from, 36), ne, 4));
        put(self, 40, ne);
        put(self, 44, ne);
        put(self, 48, copyArray(word(from, 48), ni, 4));
        put(self, 52, ni);
        put(self, 56, ni);
        put(self, 60, copyArray(word(from, 60), np, 4));
        put(self, 64, np);
        put(self, 68, np);
        return true;
    }
    if (sym == "__ZNSt3__18ios_base6xallocEv") {
        ret32(cpu, cxx_xalloc_++);
        return true;
    }

    // ---- <system_error>, <future> and <regex>'s exceptions, and the
    //      categories
    //
    // A libc++ exception with a message keeps it as a __libcpp_refstring four
    // bytes in: the characters, with a length, a capacity and a count in the
    // twelve bytes in front of them, the count zero for one owner -- the same
    // representation the std ones above use. system_error and future_error
    // keep their error_code, a value and a category, behind it.
    auto refstring = [&](const std::string& text) -> uint32_t {
        const uint32_t n = static_cast<uint32_t>(text.size());
        const uint32_t rep = heap_.alloc(12 + n + 1);
        if (!rep) return 0;
        memory.write<uint32_t>(rep, n);
        memory.write<uint32_t>(rep + 4, n);
        memory.write<uint32_t>(rep + 8, 0);
        memory.writeBytes(rep + 12, text.data(), n);
        memory.write<uint8_t>(rep + 12 + n, 0);
        return rep + 12;
    };
    auto dropRefstring = [&](uint32_t data) {
        if (data < 12 || !fits(data - 12, 12)) return;
        const int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(data - 4));
        if (refs > 0) memory.write<uint32_t>(data - 4, static_cast<uint32_t>(refs - 1));
        else heap_.free(data - 12);
    };
    auto futureMessage = [](uint32_t ev) -> std::string {
        // Both numberings: the one these apps were compiled against starts at
        // zero with broken_promise, and the later one starts at one and puts
        // broken_promise fourth, with zero kept for the old meaning.
        switch (ev) {
            case 0: case 4:
                return "The associated promise has been destructed prior to the associated "
                       "state becoming ready.";
            case 1: return "The future has already been retrieved from the promise or packaged_task.";
            case 2: return "The state of the promise has already been set.";
            case 3: return "Operation not permitted on an object without an associated state.";
            default: return "unspecified future_errc value\n";
        }
    };
    const uint32_t cat_generic = table("ios32 std::__1::generic_category");
    const uint32_t cat_system = table("ios32 std::__1::system_category");
    const uint32_t cat_future = table("ios32 std::__1::future_category");
    // A category's message, from this side's three or through a guest's own
    // virtual -- slot 6, returning a string by value.
    auto categoryMessage = [&](uint32_t cat, uint32_t ev, std::string* text) -> bool {
        if (cat == cat_generic || cat == cat_system) {
            *text = strerror(static_cast<int>(ev));
            return true;
        }
        if (cat == cat_future) {
            *text = futureMessage(ev);
            return true;
        }
        const uint32_t vptr = word(cat, 0);
        const uint32_t fn = fits(vptr, 28) ? memory.read<uint32_t>(vptr + 24) : 0;
        text->clear();
        if (!fn || Loader::isTrap(fn)) return true;
        const uint32_t out = heap_.alloc(12);
        if (!out) return false;
        GuestLibcxxString<uint8_t> S(memory, heap_);
        S.initRaw(out);
        uint32_t r = 0;
        if (!callSlot(fn, {out, cat, ev}, &r)) return false;
        const std::basic_string<uint8_t> got = S.whole(out);
        text->assign(got.begin(), got.end());
        if (S.isLong(out)) heap_.free(S.data(out));
        heap_.free(out);
        return true;
    };
    auto plantMessage = [&](uint32_t self, const std::string& vtable, const std::string& msg) -> bool {
        const uint32_t vt = objc.cxxRuntimeSymbol(vtable);
        const uint32_t text = refstring(msg);
        if (!vt || !text || !fits(self, 8)) {
            if (err) *err = "out of guest heap building a " + vtable.substr(5) + " message";
            return false;
        }
        memory.write<uint32_t>(self, vt + 8);
        memory.write<uint32_t>(self + 4, text);
        return true;
    };
    if (sym == "__ZNSt3__112system_errorC1EiRKNS_14error_categoryEPKc" ||
        sym == "__ZNSt3__112system_errorC2EiRKNS_14error_categoryEPKc") {
        // The message is what_arg, ": ", and the category's text for the
        // value -- or what_arg alone when the value is zero.
        const uint32_t self = a.next(), ev = a.next(), cat = a.next(), what = a.next();
        std::string msg = what ? guestText(memory, what, 1u << 16) : std::string();
        if (ev) {
            std::string tail;
            if (!categoryMessage(cat, ev, &tail)) { *ok = false; return true; }
            if (!msg.empty()) msg += ": ";
            msg += tail;
        }
        if (!plantMessage(self, "__ZTVNSt3__112system_errorE", msg) || !fits(self, 16)) {
            *ok = false;
            return true;
        }
        memory.write<uint32_t>(self + 8, ev);
        memory.write<uint32_t>(self + 12, cat);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__112future_errorC1ENS_10error_codeE" ||
        sym == "__ZNSt3__112future_errorC2ENS_10error_codeE") {
        // The error_code by value: its value and its category in r1 and r2.
        const uint32_t self = a.next(), ev = a.next(), cat = a.next();
        std::string msg;
        if (!categoryMessage(cat, ev, &msg) ||
            !plantMessage(self, "__ZTVNSt3__112future_errorE", msg) || !fits(self, 16)) {
            *ok = false;
            return true;
        }
        memory.write<uint32_t>(self + 8, ev);
        memory.write<uint32_t>(self + 12, cat);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__111regex_errorC1ENS_15regex_constants10error_typeE" ||
        sym == "__ZNSt3__111regex_errorC2ENS_15regex_constants10error_typeE") {
        static const char* const kRegex[] = {
            "Unknown error type",
            "The expression contained an invalid collating element name.",
            "The expression contained an invalid character class name.",
            "The expression contained an invalid escaped character, or a trailing escape.",
            "The expression contained an invalid back reference.",
            "The expression contained mismatched [ and ].",
            "The expression contained mismatched ( and ).",
            "The expression contained mismatched { and }.",
            "The expression contained an invalid range in a {} expression.",
            "The expression contained an invalid character range, such as [b-a] in most "
            "encodings.",
            "There was insufficient memory to convert the expression into a finite state "
            "machine.",
            "One of *?+{ was not preceded by a valid regular expression.",
            "The complexity of an attempted match against a regular expression exceeded a "
            "pre-set level.",
            "There was insufficient memory to determine whether the regular expression could "
            "match the specified character sequence.",
            "An invalid regex grammar has been requested.",
            "An empty regex is not allowed in the POSIX grammar.",
        };
        const uint32_t self = a.next(), code = a.next();
        const char* msg = code < sizeof kRegex / sizeof kRegex[0] ? kRegex[code] : kRegex[0];
        if (!plantMessage(self, "__ZTVNSt3__111regex_errorE", msg) || !fits(self, 12)) {
            *ok = false;
            return true;
        }
        memory.write<uint32_t>(self + 8, code);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__112system_errorD1Ev" || sym == "__ZNSt3__112system_errorD2Ev" ||
        sym == "__ZNSt3__112system_errorD0Ev" || sym == "__ZNSt3__112future_errorD1Ev" ||
        sym == "__ZNSt3__112future_errorD2Ev" || sym == "__ZNSt3__112future_errorD0Ev" ||
        sym == "__ZNSt3__111regex_errorD1Ev" || sym == "__ZNSt3__111regex_errorD2Ev" ||
        sym == "__ZNSt3__111regex_errorD0Ev" || sym == "__ZNSt3__18ios_base7failureD1Ev" ||
        sym == "__ZNSt3__18ios_base7failureD2Ev" || sym == "__ZNSt3__18ios_base7failureD0Ev" ||
        sym == "__ZNSt3__112bad_weak_ptrD1Ev" || sym == "__ZNSt3__112bad_weak_ptrD2Ev" ||
        sym == "__ZNSt3__112bad_weak_ptrD0Ev") {
        const uint32_t self = a.next();
        if (sym.find("12bad_weak_ptr") == std::string::npos) {
            dropRefstring(word(self, 4));
            put(self, 4, 0);
        }
        if (sym[sym.size() - 3] == '0') heap_.free(self);
        return true;
    }
    if (sym == "__ZNKSt3__112bad_weak_ptr4whatEv") {
        static const char kWhat[] = "bad_weak_ptr";
        uint32_t& cell = cxx_iostream_tables_["ios32 bad_weak_ptr::what"];
        if (!cell && (cell = heap_.alloc(sizeof kWhat))) memcpy(memory.host(cell), kWhat, sizeof kWhat);
        a.next();
        ret32(cpu, cell);
        return true;
    }
    // The categories by reference, and their members.
    if (sym == "__ZNSt3__116generic_categoryEv" || sym == "__ZNSt3__115system_categoryEv" ||
        sym == "__ZNSt3__115future_categoryEv") {
        ret32(cpu, sym.find("generic") != std::string::npos ? cat_generic
                   : sym.find("system") != std::string::npos ? cat_system
                                                              : cat_future);
        return true;
    }
    if (sym == "__ZNKSt3__124__generic_error_category4nameEv" ||
        sym == "__ZNKSt3__123__system_error_category4nameEv" ||
        sym == "__ZNKSt3__123__future_error_category4nameEv") {
        const char* n = sym.find("generic") != std::string::npos ? "generic"
                      : sym.find("system") != std::string::npos ? "system"
                                                                 : "future";
        uint32_t& cell = cxx_iostream_tables_[std::string("ios32 category name ") + n];
        if (!cell && (cell = heap_.alloc(static_cast<uint32_t>(strlen(n)) + 1)))
            memcpy(memory.host(cell), n, strlen(n) + 1);
        a.next();
        ret32(cpu, cell);
        return true;
    }
    if (sym == "__ZNKSt3__124__generic_error_category7messageEi" ||
        sym == "__ZNKSt3__123__system_error_category7messageEi" ||
        sym == "__ZNKSt3__123__future_error_category7messageEi" ||
        sym == "__ZNKSt3__110error_code7messageEv") {
        // A string by value. error_code::message is its category's message
        // for its value, through the category's own virtual.
        const uint32_t out = a.next(), self = a.next();
        std::string text;
        if (sym == "__ZNKSt3__110error_code7messageEv") {
            if (!categoryMessage(word(self, 4), word(self, 0), &text)) { *ok = false; return true; }
        } else {
            const uint32_t ev = a.next();
            text = sym.find("future") != std::string::npos ? futureMessage(ev)
                                                            : std::string(strerror(static_cast<int>(ev)));
        }
        GuestLibcxxString<uint8_t> S(memory, heap_);
        if (!fits(out, 12)) { *ok = false; return true; }
        S.initRaw(out);
        if (!S.write(out, std::basic_string<uint8_t>(text.begin(), text.end()))) *ok = false;
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNKSt3__114error_category23default_error_conditionEi" ||
        sym == "__ZNKSt3__123__system_error_category23default_error_conditionEi") {
        // An error_condition by value -- a value and a category, eight bytes,
        // so through the caller's room. The system category maps any errno
        // onto the generic one, which is <system_error>'s rule.
        const uint32_t out = a.next(), self = a.next(), ev = a.next();
        const bool to_generic = sym.find("__system_error_category") != std::string::npos && ev <= 106;
        put(out, 0, ev);
        put(out, 4, to_generic ? cat_generic : self);
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNKSt3__114error_category10equivalentEiRKNS_15error_conditionE") {
        // default_error_condition(code) == condition, through this
        // category's own default_error_condition, slot 3.
        const uint32_t self = a.next(), code = a.next(), cond = a.next();
        uint32_t cv = code, cc = self;
        if (self == cat_system && code <= 106) cc = cat_generic;
        const uint32_t vptr = word(self, 0);
        const uint32_t fn = fits(vptr, 16) ? memory.read<uint32_t>(vptr + 12) : 0;
        if (fn && !Loader::isTrap(fn)) {
            const uint32_t room = heap_.alloc(8);
            uint32_t r = 0;
            if (!room || !callSlot(fn, {room, self, code}, &r)) { *ok = false; return true; }
            cv = memory.read<uint32_t>(room);
            cc = memory.read<uint32_t>(room + 4);
            heap_.free(room);
        }
        ret32(cpu, cv == word(cond, 0) && cc == word(cond, 4) ? 1 : 0);
        return true;
    }
    if (sym == "__ZNKSt3__114error_category10equivalentERKNS_10error_codeEi") {
        const uint32_t self = a.next(), code = a.next(), cond = a.next();
        ret32(cpu, word(code, 4) == self && word(code, 0) == cond ? 1 : 0);
        return true;
    }
    if (sym == "__ZNSt3__114error_categoryD2Ev" || sym == "__ZNSt3__114error_categoryD1Ev" ||
        sym == "__ZNSt3__124__generic_error_categoryD1Ev" ||
        sym == "__ZNSt3__124__generic_error_categoryD0Ev" ||
        sym == "__ZNSt3__123__system_error_categoryD1Ev" ||
        sym == "__ZNSt3__123__system_error_categoryD0Ev" ||
        sym == "__ZNSt3__123__future_error_categoryD1Ev" ||
        sym == "__ZNSt3__123__future_error_categoryD0Ev") {
        a.next();
        return true;
    }

    // ---- <future>'s half that does not wait
    //
    // The waiting half -- __sub_wait, wait, future<void>::get, set_value and
    // set_exception, and a promise's destructor, which may have to wake a
    // waiter -- is ObjCBridge's, beside the other libc++ synchronisation,
    // because a wait has to park the way a pthread wait parks. What is here
    // makes and unmakes the shared state.
    constexpr uint32_t kStExc = 8, kStMutex = 12, kStCv = 56, kStBits = 84, kStSize = 88;
    constexpr uint32_t kStFutureAttached = 2;
    auto releaseState = [&](uint32_t st) -> bool {
        if (!fits(st, kStSize)) return true;
        const int32_t left = static_cast<int32_t>(memory.read<uint32_t>(st + 4)) - 1;
        memory.write<uint32_t>(st + 4, static_cast<uint32_t>(left));
        if (left != -1) return true;
        // __on_zero_shared, which a guest's derived state may override and
        // whose base is `delete this`.
        const uint32_t vptr = word(st, 0);
        const uint32_t fn = fits(vptr, 12) ? memory.read<uint32_t>(vptr + 8) : 0;
        if (fn && !Loader::isTrap(fn)) {
            uint32_t r = 0;
            return callSlot(fn, {st}, &r);
        }
        const uint32_t d0 = fits(vptr, 8) ? memory.read<uint32_t>(vptr + 4) : 0;
        if (d0 && !Loader::isTrap(d0)) {
            uint32_t r = 0;
            return callSlot(d0, {st}, &r);
        }
        heap_.free(st);
        return true;
    };
    if (sym == "__ZNSt3__17promiseIvEC1Ev" || sym == "__ZNSt3__17promiseIvEC2Ev") {
        // A new __assoc_sub_state, its mutex and condition variable set to the
        // two static initialisers, one owner.
        const uint32_t self = a.next();
        const uint32_t st = heap_.alloc(kStSize);
        const uint32_t vt = table("__ZTVNSt3__117__assoc_sub_stateE");
        if (!st || !vt) {
            if (err) *err = "out of guest heap making a promise";
            *ok = false;
            return true;
        }
        memset(memory.host(st), 0, kStSize);
        memory.write<uint32_t>(st, vt + 8);
        memory.write<uint32_t>(st + kStMutex, 0x32AAABA7u);  // _PTHREAD_MUTEX_SIG_init
        memory.write<uint32_t>(st + kStCv, 0x3CB0B1BBu);     // _PTHREAD_COND_SIG_init
        put(self, 0, st);
        return true;
    }
    if (sym == "__ZNSt3__17promiseIvE10get_futureEv") {
        // A future over the same state, which takes an owner and marks the
        // state as having one.
        const uint32_t out = a.next(), self = a.next();
        const uint32_t st = word(self, 0);
        if (fits(st, kStSize)) {
            memory.write<uint32_t>(st + 4, memory.read<uint32_t>(st + 4) + 1);
            memory.write<uint32_t>(st + kStBits, memory.read<uint32_t>(st + kStBits) | kStFutureAttached);
        }
        put(out, 0, st);
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSt3__16futureIvED1Ev" || sym == "__ZNSt3__16futureIvED2Ev" ||
        sym == "__ZNSt3__113shared_futureIvED1Ev" || sym == "__ZNSt3__113shared_futureIvED2Ev") {
        const uint32_t self = a.next();
        const uint32_t st = word(self, 0);
        put(self, 0, 0);
        if (st && !releaseState(st)) *ok = false;
        return true;
    }
    if (sym == "__ZNSt3__117__assoc_sub_state16__on_zero_sharedEv" ||
        sym == "__ZNSt3__117__assoc_sub_stateD1Ev" || sym == "__ZNSt3__117__assoc_sub_stateD0Ev" ||
        sym == "__ZNSt3__117__assoc_sub_stateD2Ev") {
        // The state's own end: the exception it holds is let go of, and the
        // two that delete free the block.
        const uint32_t self = a.next();
        put(self, kStExc, 0);
        if (sym.find("on_zero_shared") != std::string::npos || sym[sym.size() - 3] == '0')
            heap_.free(self);
        return true;
    }
    if (sym == "__ZNSt3__117__assoc_sub_state9__executeEv") {
        // The base's, which a deferred state overrides: nothing to run.
        a.next();
        return true;
    }
    if (sym == "__ZNSt3__114__shared_countD1Ev" || sym == "__ZNSt3__114__shared_countD2Ev" ||
        sym == "__ZNSt3__114__shared_countD0Ev") {
        const uint32_t self = a.next();
        if (sym == "__ZNSt3__114__shared_countD0Ev") heap_.free(self);
        return true;
    }

    // ---- <regex>'s out-of-line pieces
    //
    // basic_regex is a template the app instantiates, so what it imports is
    // the handful of helpers libc++ keeps in the library. __exec is a node's
    // step over the matcher's __state: __do_ at +0, __current_ at +8,
    // __last_ at +12 and __node_ at +40 -- clang's layout of the SDK's
    // <regex> for armv7 -- with __reject -993 and __accept_and_consume -995,
    // and the next node the __first_ four bytes into this one.
    if (sym == "__ZNKSt3__123__match_any_but_newlineIcE6__execERNS_7__stateIcEE" ||
        sym == "__ZNKSt3__123__match_any_but_newlineIwE6__execERNS_7__stateIwEE") {
        const bool wide = sym.find("IwE6") != std::string::npos;
        const uint32_t self = a.next(), st = a.next();
        constexpr int32_t kAcceptAndConsume = -995, kReject = -993;
        const uint32_t cur = word(st, 8), last = word(st, 12);
        const uint32_t step = wide ? 4 : 1;
        bool accept = false;
        if (cur != last && fits(cur, step)) {
            const uint32_t c = wide ? memory.read<uint32_t>(cur) : memory.read<uint8_t>(cur);
            accept = !(c == '\r' || c == '\n' || (wide && (c == 0x2028 || c == 0x2029)));
        }
        if (accept) {
            put(st, 0, static_cast<uint32_t>(kAcceptAndConsume));
            put(st, 8, cur + step);
            put(st, 40, word(self, 4));
        } else {
            put(st, 0, static_cast<uint32_t>(kReject));
            put(st, 40, 0);
        }
        return true;
    }
    if (sym == "__ZNSt3__115__get_classnameEPKcb") {
        // A character class's name to its mask: Darwin's _CTYPE_ bits, as
        // ctype_base spells them on Apple, with __regex_word for "w".
        static const struct { const char* name; uint32_t mask; } kClasses[] = {
            {"alnum", 0x500}, {"alpha", 0x100}, {"blank", 0x20000}, {"cntrl", 0x200},
            {"d", 0x400}, {"digit", 0x400}, {"graph", 0x2500}, {"lower", 0x1000},
            {"print", 0x40000}, {"punct", 0x2000}, {"s", 0x4000}, {"space", 0x4000},
            {"upper", 0x8000}, {"w", 0x580}, {"xdigit", 0x10000},
        };
        const std::string name = guestText(memory, a.next(), 64);
        const bool icase = (a.next() & 0xFF) != 0;
        uint32_t m = 0;
        for (const auto& c : kClasses)
            if (name == c.name) m = c.mask;
        if (icase && (m & (0x1000 | 0x8000))) m |= 0x100;
        ret32(cpu, m);
        return true;
    }
    if (sym == "__ZNSt3__120__get_collation_nameEPKc") {
        // A collating element's POSIX name to the character it names, as a
        // string by value; anything else is the empty string.
        static const struct { const char* name; uint8_t c; } kNames[] = {
            {"ACK", 0x06}, {"BEL", 0x07}, {"BS", 0x08}, {"CAN", 0x18}, {"CR", 0x0d},
            {"DC1", 0x11}, {"DC2", 0x12}, {"DC3", 0x13}, {"DC4", 0x14}, {"DEL", 0x7f},
            {"DLE", 0x10}, {"EM", 0x19}, {"ENQ", 0x05}, {"EOT", 0x04}, {"ESC", 0x1b},
            {"ETB", 0x17}, {"ETX", 0x03}, {"FF", 0x0c}, {"FS", 0x1c}, {"GS", 0x1d},
            {"HT", 0x09}, {"IS1", 0x1f}, {"IS2", 0x1e}, {"IS3", 0x1d}, {"IS4", 0x1c},
            {"LF", 0x0a}, {"NAK", 0x15}, {"NUL", 0x00}, {"RS", 0x1e}, {"SI", 0x0f},
            {"SO", 0x0e}, {"SOH", 0x01}, {"STX", 0x02}, {"SUB", 0x1a}, {"SYN", 0x16},
            {"US", 0x1f}, {"VT", 0x0b}, {"alert", 0x07}, {"ampersand", 0x26},
            {"apostrophe", 0x27}, {"asterisk", 0x2a}, {"backslash", 0x5c},
            {"backspace", 0x08}, {"carriage-return", 0x0d}, {"circumflex", 0x5e},
            {"circumflex-accent", 0x5e}, {"colon", 0x3a}, {"comma", 0x2c},
            {"commercial-at", 0x40}, {"dollar-sign", 0x24}, {"eight", 0x38},
            {"equals-sign", 0x3d}, {"exclamation-mark", 0x21}, {"five", 0x35},
            {"form-feed", 0x0c}, {"four", 0x34}, {"full-stop", 0x2e}, {"grave-accent", 0x60},
            {"greater-than-sign", 0x3e}, {"hyphen", 0x2d}, {"hyphen-minus", 0x2d},
            {"left-brace", 0x7b}, {"left-curly-bracket", 0x7b}, {"left-parenthesis", 0x28},
            {"left-square-bracket", 0x5b}, {"less-than-sign", 0x3c}, {"low-line", 0x5f},
            {"newline", 0x0a}, {"nine", 0x39}, {"number-sign", 0x23}, {"one", 0x31},
            {"percent-sign", 0x25}, {"period", 0x2e}, {"plus-sign", 0x2b},
            {"question-mark", 0x3f}, {"quotation-mark", 0x22}, {"reverse-solidus", 0x5c},
            {"right-brace", 0x7d}, {"right-curly-bracket", 0x7d}, {"right-parenthesis", 0x29},
            {"right-square-bracket", 0x5d}, {"semicolon", 0x3b}, {"seven", 0x37},
            {"six", 0x36}, {"slash", 0x2f}, {"solidus", 0x2f}, {"space", 0x20},
            {"tab", 0x09}, {"three", 0x33}, {"tilde", 0x7e}, {"two", 0x32},
            {"underscore", 0x5f}, {"vertical-line", 0x7c}, {"vertical-tab", 0x0b},
            {"zero", 0x30},
        };
        const uint32_t out = a.next();
        const std::string name = guestText(memory, a.next(), 64);
        std::basic_string<uint8_t> v;
        // A single letter or digit names itself.
        if (name.size() == 1 && isalnum(static_cast<unsigned char>(name[0])))
            v.push_back(static_cast<uint8_t>(name[0]));
        for (const auto& n : kNames)
            if (name == n.name) v.assign(1, n.c);
        GuestLibcxxString<uint8_t> S(memory, heap_);
        if (!fits(out, 12)) { *ok = false; return true; }
        S.initRaw(out);
        if (!S.write(out, v)) *ok = false;
        ret32(cpu, out);
        return true;
    }
    // random_shuffle's default generator: __rs_get hands out an __rs_default
    // by value, whose call operator is the next number of one mt19937 per
    // process -- libc++'s own -- and whose destructor has nothing to give up.
    if (sym == "__ZNSt3__18__rs_getEv") {
        const uint32_t out = a.next();
        put(out, 0, 0);
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSt3__112__rs_defaultclEv") {
        a.next();
        ret32(cpu, static_cast<uint32_t>(cxx_rs_engine_()));
        return true;
    }
    if (sym == "__ZNSt3__112__rs_defaultD1Ev" || sym == "__ZNSt3__112__rs_defaultD2Ev") {
        a.next();
        return true;
    }
    if (sym == "__ZNSt3__15alignEmmRPvRm") {
        // std::align(alignment, size, ptr, space): the first aligned address
        // at or after ptr with size bytes behind it inside space.
        const uint32_t alignment = a.next(), size = a.next(), ptr_at = a.next(), space_at = a.next();
        const uint32_t p = word(ptr_at, 0), space = word(space_at, 0);
        const uint32_t aligned = alignment ? (p + alignment - 1) & ~(alignment - 1) : p;
        const uint32_t lost = aligned - p;
        if (size <= space && lost <= space - size) {
            put(ptr_at, 0, aligned);
            put(space_at, 0, space - lost);
            ret32(cpu, aligned);
        } else {
            ret32(cpu, 0);
        }
        return true;
    }

    // ---- the wide streams, which a family of emulators names
    //
    // The same objects as the narrow ones -- a streambuf of six pointers
    // behind a vptr and a locale, basic_ios at the same offsets -- with four
    // bytes a character. Only the members the survey found are here.
    auto wideSentry = [&](uint32_t os) -> bool {
        const uint32_t ios = iosOf(os);
        if (!goodOf(ios)) return false;
        if (const uint32_t tie = word(ios, kIosTie)) {
            const uint32_t tsb = rdbufOf(iosOf(tie));
            if (const uint32_t fn = tsb ? guestSlot(tsb, kSlotSync) : 0) {
                uint32_t r = 0;
                callSlot(fn, {tsb}, &r);
            }
        }
        return goodOf(ios);
    };
    auto wideInsert = [&](uint32_t self, const std::string& body) -> bool {
        const uint32_t ios = iosOf(self);
        if (!wideSentry(self)) return true;
        const uint32_t f = word(ios, kIosFill);
        const std::vector<uint32_t> chars = pad(ios, body, f == kEof ? ' ' : f);
        if (!putChars(rdbufOf(ios), chars, true)) setstate(ios, kBadBit);
        return true;
    };
    {
        static const struct { const char* sym; char kind; } kWideInserts[] = {
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEi", 'l'},
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEj", 'm'},
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEl", 'l'},
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEm", 'm'},
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEs", 's'},
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEt", 't'},
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEx", 'x'},
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEy", 'y'},
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEd", 'd'},
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEf", 'f'},
            {"__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEPKv", 'p'},
        };
        for (const auto& w : kWideInserts) {
            if (sym != w.sym) continue;
            const uint32_t self = a.next();
            const bool two = w.kind == 'x' || w.kind == 'y' || w.kind == 'd';
            uint64_t bits = two ? a.next64() : a.next();
            char kind = w.kind;
            if (kind == 's') {
                bits = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(bits)));
                kind = 'l';
            } else if (kind == 't') {
                bits &= 0xFFFF;
                kind = 'm';
            }
            if (!wideInsert(self, formatNumber(iosOf(self), kind, bits))) { *ok = false; return true; }
            ret32(cpu, self);
            return true;
        }
    }
    // A bool, as the narrow insertion writes one: 1 or 0, or the words under
    // boolalpha. A guest that reads its settings with a wide stream writes
    // them back with one, and stopped on the first flag.
    if (sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEElsEb") {
        const uint32_t self = a.next();
        const bool v = (a.next() & 0xFF) != 0;
        const bool words = (word(iosOf(self), kIosFlags) & kFmtBoolalpha) != 0;
        if (!wideInsert(self, words ? (v ? "true" : "false") : (v ? "1" : "0"))) {
            *ok = false;
            return true;
        }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEE3putEw" ||
        sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEE5writeEPKwi") {
        const bool one = sym.find("3putEw") != std::string::npos;
        const uint32_t self = a.next();
        std::vector<uint32_t> chars;
        if (one) {
            chars.push_back(a.next());
        } else {
            const uint32_t src = a.next();
            const int32_t n = static_cast<int32_t>(a.next());
            for (int32_t i = 0; i < n && fits(src + 4 * i, 4); ++i)
                chars.push_back(memory.read<uint32_t>(src + 4 * i));
        }
        const uint32_t ios = iosOf(self);
        if (wideSentry(self) && !putChars(rdbufOf(ios), chars, true)) setstate(ios, kBadBit);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEE5flushEv") {
        const uint32_t self = a.next();
        const uint32_t sb = rdbufOf(iosOf(self));
        if (const auto std_it = cxx_std_bufs_.find(sb); std_it != cxx_std_bufs_.end()) {
            std::string& line = cxx_std_line_[std_it->second];
            if (!line.empty() && ++std_stream_lines_ <= 2000)
                NSLog(@"ios32: guest std::__1 stream %d: %s", std_it->second, line.c_str());
            line.clear();
        } else if (const uint32_t fn = sb ? guestSlot(sb, kSlotSync) : 0) {
            uint32_t r = 0;
            if (!callSlot(fn, {sb}, &r)) { *ok = false; return true; }
            if (r == kEof) setstate(iosOf(self), kBadBit);
        }
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEE6sentryC1ERS3_" ||
        sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEE6sentryC2ERS3_") {
        const uint32_t self = a.next(), os = a.next();
        const bool good = wideSentry(os);
        if (fits(self, 8)) {
            memory.write<uint8_t>(self + kSentryOk, good ? 1 : 0);
            memory.write<uint32_t>(self + kSentryOs, os);
        }
        return true;
    }
    if (sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEE6sentryD1Ev" ||
        sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEE6sentryD2Ev") {
        const uint32_t self = a.next();
        const uint32_t os = word(self, kSentryOs);
        const uint32_t ios = iosOf(os);
        const uint32_t sb = rdbufOf(ios);
        if (sb && goodOf(ios) && (word(ios, kIosFlags) & kFmtUnitbuf)) {
            if (const uint32_t fn = guestSlot(sb, kSlotSync)) {
                uint32_t r = 0;
                if (!callSlot(fn, {sb}, &r)) { *ok = false; return true; }
            }
        }
        return true;
    }
    // A wide istream's sentry: wide whitespace skipped out of the get area.
    // False in *went when a guest slot it called could not be run.
    auto wideSentryIn = [&](uint32_t is, bool noskip, bool* went) -> bool {
        *went = true;
        const uint32_t ios = iosOf(is);
        bool good = goodOf(ios);
        if (good && !noskip && (word(ios, kIosFlags) & kFmtSkipws)) {
            const uint32_t sb = rdbufOf(ios);
            for (;;) {
                const uint32_t g = word(sb, kSbGptr), e = word(sb, kSbEgptr);
                uint32_t c = kEof;
                if (g && g + 4 <= e && fits(g, 4)) {
                    c = memory.read<uint32_t>(g);
                } else if (const uint32_t fn = guestSlot(sb, kSlotUnderflow)) {
                    if (!callSlot(fn, {sb}, &c)) { *went = false; return false; }
                }
                if (c == kEof) {
                    setstate(ios, kFailBit | kEofBit);
                    good = false;
                    break;
                }
                if (!iswspace(static_cast<wint_t>(c))) break;
                const uint32_t g2 = word(sb, kSbGptr);
                if (g2 && g2 < word(sb, kSbEgptr)) put(sb, kSbGptr, g2 + 4);
                else break;
            }
        } else if (!good) {
            setstate(ios, kFailBit);
        }
        return good;
    };
    if (sym == "__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEE6sentryC1ERS3_b" ||
        sym == "__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEE6sentryC2ERS3_b") {
        const uint32_t self = a.next(), is = a.next();
        const bool noskip = (a.next() & 0xFF) != 0;
        bool went = true;
        const bool good = wideSentryIn(is, noskip, &went);
        if (!went) { *ok = false; return true; }
        if (fits(self, 1)) memory.write<uint8_t>(self, good ? 1 : 0);
        return true;
    }
    // get() and peek() on one: a character four bytes wide, as the narrow
    // ones take a byte. A guest that reads its settings a character at a time
    // after a number stopped at the first get().
    if (sym == "__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEE3getEv" ||
        sym == "__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEE4peekEv") {
        const bool taking = sym.find("3getEv") != std::string::npos;
        const uint32_t self = a.next();
        const uint32_t ios = iosOf(self);
        uint32_t c = kEof;
        put(self, kIsGcount, 0);
        if (goodOf(ios)) {
            const uint32_t sb = rdbufOf(ios);
            reading_wide = true;
            const bool went = taking ? takeChar(sb, &c) : peekChar(sb, &c);
            reading_wide = false;
            if (!went) { *ok = false; return true; }
            if (c == kEof) setstate(ios, taking ? (kFailBit | kEofBit) : kEofBit);
            else if (taking) put(self, kIsGcount, 1);
        } else {
            setstate(ios, kFailBit);
        }
        ret32(cpu, c);
        return true;
    }
    // And a number out of one, as the narrow extractions read it: the
    // characters are wide, the grammar is the same. A guest read its
    // settings with a wide stream into floats, and the first
    // operator>>(float&) was an import nobody answered.
    {
        static const struct { const char* sym; char kind; } kWideExtract[] = {
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERb", 'b'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERs", 's'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERt", 't'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERi", 'i'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERj", 'j'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERl", 'l'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERm", 'm'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERx", 'x'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERy", 'y'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERf", 'f'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERd", 'd'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERe", 'e'},
            {"__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEErsERPv", 'p'},
        };
        for (const auto& x : kWideExtract) {
            if (sym != x.sym) continue;
            const uint32_t self = a.next(), slot = a.next();
            const uint32_t ios = iosOf(self);
            bool went = true;
            if (wideSentryIn(self, false, &went)) {
                uint32_t bits = 0;
                reading_wide = true;
                parseInto(rdbufOf(ios), ios, x.kind, slot, &bits);
                reading_wide = false;
                setstate(ios, bits);
            }
            if (!went) { *ok = false; return true; }
            ret32(cpu, self);
            return true;
        }
    }
    if (sym == "__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEED0Ev" ||
        sym == "__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEED1Ev" ||
        sym == "__ZNSt3__113basic_istreamIwNS_11char_traitsIwEEED2Ev" ||
        sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEED0Ev" ||
        sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEED1Ev" ||
        sym == "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEED2Ev" ||
        sym == "__ZNSt3__19basic_iosIwNS_11char_traitsIwEEED2Ev" ||
        sym == "__ZNSt3__19basic_iosIwNS_11char_traitsIwEEED1Ev" ||
        sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEED2Ev" ||
        sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEED1Ev" ||
        sym == "__ZTv0_n12_NSt3__113basic_istreamIwNS_11char_traitsIwEEED0Ev" ||
        sym == "__ZTv0_n12_NSt3__113basic_istreamIwNS_11char_traitsIwEEED1Ev" ||
        sym == "__ZTv0_n12_NSt3__113basic_ostreamIwNS_11char_traitsIwEEED0Ev" ||
        sym == "__ZTv0_n12_NSt3__113basic_ostreamIwNS_11char_traitsIwEEED1Ev") {
        // Nothing of their own to give up, as for the narrow ones; the
        // deleting forms free the object, found through the virtual-base
        // offset when the thunk arrived on basic_ios.
        const uint32_t arrived = a.next();
        uint32_t self = arrived;
        if (sym.compare(0, 6, "__ZTv0") == 0) {
            const uint32_t vptr = word(arrived, 0);
            if (vptr >= 12 && fits(vptr - 12, 4)) self = arrived + memory.read<uint32_t>(vptr - 12);
        }
        if (sym.compare(sym.size() - 4, 4, "D0Ev") == 0) heap_.free(self);
        return true;
    }
    if (sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEEC2Ev" ||
        sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEEC1Ev") {
        const uint32_t self = a.next();
        if (fits(self, kSbSize)) memset(memory.host(self), 0, kSbSize);
        return true;
    }
    // The wide streambuf's base virtuals: the defaults a guest's own wide
    // buffer inherits.
    if (sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEE4syncEv" ||
        sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEE9showmanycEv") {
        a.next();
        ret32(cpu, 0);
        return true;
    }
    if (sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEE5imbueERKNS_6localeE") {
        a.next();
        return true;
    }
    if (sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEE6setbufEPwi") {
        ret32(cpu, a.next());
        return true;
    }
    if (sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEE5uflowEv") {
        const uint32_t self = a.next();
        uint32_t c = kEof;
        if (const uint32_t fn = guestSlot(self, kSlotUnderflow)) {
            if (!callSlot(fn, {self}, &c)) { *ok = false; return true; }
        }
        if (c != kEof) {
            const uint32_t g = word(self, kSbGptr);
            if (g && g < word(self, kSbEgptr)) put(self, kSbGptr, g + 4);
        }
        ret32(cpu, c);
        return true;
    }
    if (sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEE6xsputnEPKwi" ||
        sym == "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEE6xsgetnEPwi") {
        const bool putting = sym.find("6xsputn") != std::string::npos;
        const uint32_t self = a.next(), buf = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        uint32_t done = 0;
        for (; static_cast<int32_t>(done) < n; ++done) {
            const uint32_t at = buf + 4 * done;
            if (putting) {
                const uint32_t p = word(self, kSbPptr), e = word(self, kSbEpptr);
                const uint32_t c = fits(at, 4) ? memory.read<uint32_t>(at) : 0;
                if (p && p + 4 <= e && fits(p, 4)) {
                    memory.write<uint32_t>(p, c);
                    put(self, kSbPptr, p + 4);
                    continue;
                }
                const uint32_t fn = guestSlot(self, kSlotOverflow);
                uint32_t r = kEof;
                if (!fn || !callSlot(fn, {self, c}, &r) || r == kEof) break;
            } else {
                const uint32_t g = word(self, kSbGptr), e = word(self, kSbEgptr);
                uint32_t c = kEof;
                if (g && g + 4 <= e && fits(g, 4)) {
                    c = memory.read<uint32_t>(g);
                    put(self, kSbGptr, g + 4);
                } else if (const uint32_t fn = guestSlot(self, kSlotUflow)) {
                    if (!callSlot(fn, {self}, &c)) break;
                }
                if (c == kEof || !fits(at, 4)) break;
                memory.write<uint32_t>(at, c);
            }
        }
        ret32(cpu, done);
        return true;
    }
    if (sym == "__ZNSt3__19basic_iosIwNS_11char_traitsIwEEE7copyfmtERKS3_" ||
        sym == "__ZNSt3__19basic_iosIcNS_11char_traitsIcEEE7copyfmtERKS3_") {
        // ios_base's half, then the tie, the fill and the exception mask.
        const uint32_t self = a.next(), from = a.next();
        if (self != from && fits(self, kIosSize) && fits(from, kIosSize)) {
            put(self, kIosFlags, word(from, kIosFlags));
            put(self, kIosPrecision, word(from, kIosPrecision));
            put(self, kIosWidth, word(from, kIosWidth));
            put(self, kIosTie, word(from, kIosTie));
            put(self, kIosFill, word(from, kIosFill));
            put(self, kIosExcept, word(from, kIosExcept));
        }
        ret32(cpu, self);
        return true;
    }

    // ---- and what is deliberately not here
    //
    // Everything else under the same prefixes falls out of the bottom, which
    // is what keeps this a list of answers rather than a claim on the whole
    // library. The families that used to be refused here -- futures, the
    // error categories and system_error, exception_ptr, the standard streams
    // and the wide streams -- are answered above now, and the one refusal
    // left is std::thread's destructor and detach(): ~thread on a joinable
    // thread calls terminate(), and whether one is joinable is bookkeeping
    // the ObjC bridge keeps under a different handle. Answering "not
    // joinable" would turn a program error into silence.
    return false;
}

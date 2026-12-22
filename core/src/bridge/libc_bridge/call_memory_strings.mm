// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: memcpy and its kin, the string functions, sprintf, strtod, and the start of libm.
    case 13: {
    if (sym == "_memcpy" || sym == "___memcpy_chk" || sym == "_memmove" ||
        sym == "___memmove_chk") {
        uint32_t d = a.next(), s = a.next(), n = a.next();
        uint8_t* dp = range(d, n);
        uint8_t* sp = range(s, n);
        if (overflow) return bail("memcpy");
        memmove(dp, sp, n);
        wrote(d, n, "memcpy");
        ret32(cpu, d);
        return true;
    }
    }  // and on into case 14
    case 14: {
    if (sym == "_memset" || sym == "___memset_chk") {
        uint32_t d = a.next(), c = a.next(), n = a.next();
        uint8_t* dp = range(d, n);
        if (overflow) return bail("memset");
        memset(dp, static_cast<int>(c), n);
        wrote(d, n, "memset");
        ret32(cpu, d);
        return true;
    }
    }  // and on into case 15
    // The BSD spellings, which are not memset and memcpy with the arguments
    // shuffled: bzero has no fill byte, and bcopy takes the source first --
    // reading it in memcpy's order zeroes or overwrites whichever buffer the
    // guest meant to read from. Neither returns anything.
    case 15: {
    if (sym == "_bzero" || sym == "___bzero_chk") {
        uint32_t d = a.next(), n = a.next();
        uint8_t* dp = range(d, n);
        if (overflow) return bail("bzero");
        memset(dp, 0, n);
        wrote(d, n, "bzero");
        return true;
    }
    }  // and on into case 16
    case 16: {
    if (sym == "_bcopy") {
        uint32_t s = a.next(), d = a.next(), n = a.next();
        uint8_t* sp = range(s, n);
        uint8_t* dp = range(d, n);
        if (overflow) return bail("bcopy");
        memmove(dp, sp, n);
        wrote(d, n, "bcopy");
        return true;
    }
    }  // and on into case 17
    case 17: {
    if (sym == "_memcmp") {
        uint32_t p = a.next(), q = a.next(), n = a.next();
        uint8_t* pp = range(p, n);
        uint8_t* qp = range(q, n);
        if (overflow) return bail("memcmp");
        ret32(cpu, static_cast<uint32_t>(memcmp(pp, qp, n)));
        return true;
    }
    }  // and on into case 19

    // ---- strings
    case 19: {
        if (sym == "_strlen") {
        uint32_t g = a.next();
        uint32_t end = memory.regionEnd(g);
        ret32(cpu, end > g ? static_cast<uint32_t>(strnlen(cstr(g), end - g)) : 0u);
        return true;
    }
    }  // and on into case 20
    // A copy the guest owns and will free itself, so it comes out of the guest
    // heap rather than the host's. strndup stops at the count as well as at
    // the terminator, and both answer null when there is nothing to copy --
    // which a caller checks, where a zero-length allocation would not be.
    case 20: {
    if (sym == "_malloc_size" || sym == "_malloc_good_size") {
        uint32_t p = a.next();
        // malloc_good_size asks what a request of that size would really cost,
        // which for this allocator is the request rounded the way alloc rounds
        // it -- sixteen for nought, as the device's (libc.malloc.sizes) --
        // and malloc_size asks about a pointer it already handed out.
        uint32_t got = sym == "_malloc_size"
                           ? heap_.blockSize(p)
                           : GuestHeap::goodSize(p);
        // The object heap's blocks are not the malloc heap's, and Swift asks
        // about both: it sizes a buffer by what the allocation really holds,
        // subtracts its header, and traps on a negative answer. A zero here
        // for a pointer allocGuest issued was that trap, three instructions
        // into building a string buffer.
        if (!got && sym == "_malloc_size") got = objc.allocGuestBlockSize(p);
        if (!got && sym == "_malloc_size") {
            static uint32_t unknown = 0;
            if (++unknown <= 20) {
                NSLog(@"ios32: malloc_size %#x: not a block either heap "
                      @"issued",
                      p);
            }
        }
        ret32(cpu, got);
        return true;
    }
    }  // and on into case 21
    case 21: {
    if (sym == "_strdup" || sym == "_strndup") {
        // gstr, not gview: the read happens after an allocation, and the block
        // the allocator hands back is written to before the source is copied
        // out of it. A guest duplicating a string it has already freed would
        // then read back its own new header.
        std::string s = gstr(a.next());
        if (sym == "_strndup") {
            uint32_t n = a.next();
            if (n < s.size()) s.resize(n);
        }
        uint32_t addr = heap_.alloc(static_cast<uint32_t>(s.size()) + 1);
        if (addr) {
            memory.writeBytes(addr, s.data(), s.size());
            memory.write<uint8_t>(addr + s.size(), 0);
        }
        ret32(cpu, addr);
        return true;
    }
    }  // and on into case 22
    // The shims below read the guest's bytes where they lie, through gview.
    // Every copy into the guest is a memmove rather than a memcpy for the same
    // reason: the source is now the guest's own memory, which the destination
    // can overlap, and the string it used to be copied into made that case
    // behave as a copy does. `h*` are gview's fallbacks, untouched unless the
    // string it was handed has no terminator inside its bound.
    case 22: {
    // strcoll is strcmp in the C locale, and the C locale is the one a guest
    // here runs in: nothing calls setlocale for it and LC_ALL is not in the
    // environment a session is given.
    //
    // Worth having for a reason wider than any one app. Lua 5.1 compares two
    // strings with strcoll -- l_strcmp calls it for every `<` between strings
    // and every table.sort of them -- so an unbridged one is a trap in the
    // path of any guest carrying a Lua, and an unbridged import ends the call
    // it is in. A Corona app is such a guest, Corona being Lua; the trap takes
    // the whole launch with it the first time that comparison is reached.
    if (sym == "_strcmp" || sym == "_strcoll") {
        std::string hx, hy;
        std::string_view x = gview(a.next(), hx), y = gview(a.next(), hy);
        ret32(cpu, static_cast<uint32_t>(strcmp(x.data(), y.data())));
        return true;
    }
    }  // and on into case 23
    case 23: {
    if (sym == "_strncmp") {
        std::string hx, hy;
        std::string_view x = gview(a.next(), hx), y = gview(a.next(), hy);
        ret32(cpu, static_cast<uint32_t>(strncmp(x.data(), y.data(), a.next())));
        return true;
    }
    }  // and on into case 30
    // strcpy, strncpy, strcat and strncat, their _FORTIFY_SOURCE spellings,
    // strchr, strrchr, strstr, strcasecmp, strncasecmp, memchr and the
    // memset_pattern family are the library's, read and bounded as gview and
    // room bound them here (rust/crates/ios32-interpreter/src/imports.rs).
    // Bounded search, and the bound is on the haystack rather than the needle:
    // the guest may hand a buffer that is not terminated inside n at all, so
    // the view is clipped to n before anything reads it.
    case 30: {
    if (sym == "_strnstr") {
        uint32_t h = a.next(), n = a.next();
        uint32_t len = a.next();
        std::string hh, hn;
        std::string_view hay = gview(h, hh), needle = gview(n, hn);
        if (hay.size() > len) hay = hay.substr(0, len);
        const char* found =
            strnstr(std::string(hay).c_str(), needle.data(), hay.size());
        ret32(cpu, found ? h + static_cast<uint32_t>(found - hay.data()) : 0);
        return true;
    }
    }  // and on into case 31
    // The one string function that writes back through its first argument: it
    // takes `char**`, moves the caller's pointer past the token it found, and
    // punches a terminator into the buffer. Both effects are the guest's own
    // memory, so the split is done on this side by address arithmetic rather
    // than by handing the host a copy -- a copy would report offsets into
    // itself and leave the guest's string unseparated.
    case 31: {
    if (sym == "_strsep") {
        uint32_t pp = a.next(), delim_h = a.next();
        uint32_t p = pp ? memory.read<uint32_t>(pp) : 0;
        if (!p) {
            ret32(cpu, 0);
            return true;
        }
        std::string hs, hd;
        std::string_view s = gview(p, hs), delim = gview(delim_h, hd);
        size_t at = s.find_first_of(delim);
        if (at == std::string_view::npos) {
            memory.write<uint32_t>(pp, 0);  // last token: the caller stops next time
        } else {
            cstr(p)[at] = 0;
            memory.write<uint32_t>(pp, p + static_cast<uint32_t>(at) + 1);
        }
        ret32(cpu, p);
        return true;
    }
    }  // and on into case 32
    // strtol and strtoul at the guest's width: its long is four bytes, so a
    // number past one is ERANGE and LONG_MAX, LONG_MIN or ULONG_MAX as the
    // device answers it (2147483648 is 2147483647), where the host's
    // eight-byte answer cut to four was -2147483648. And errno is the
    // guest's: EINVAL for a base out of range or nothing to convert, ERANGE
    // for a number out of range, nothing written where it went well.
    case 32: {
    if (sym == "_strtol" || sym == "_strtoul") {
        uint32_t s = a.next(), endp = a.next(), base = a.next();
        std::string hstr;
        std::string_view str = gview(s, hstr);
        char* end = nullptr;
        int e = 0;
        const uint32_t v = strtolGuest(str.data(), &end, static_cast<int>(base), sym == "_strtol", &e);
        if (endp) memory.write<uint32_t>(endp, s + static_cast<uint32_t>(end - str.data()));
        if (e) return failWith(e, v);
        ret32(cpu, v);
        return true;
    }
    }  // and on into case 34
    case 34: {
    if (sym == "_strspn" || sym == "_strcspn") {
        std::string hs, hset;
        std::string_view s = gview(a.next(), hs), set = gview(a.next(), hset);
        size_t n = sym == "_strspn" ? strspn(s.data(), set.data())
                                    : strcspn(s.data(), set.data());
        ret32(cpu, static_cast<uint32_t>(n));
        return true;
    }
    }  // and on into case 35
    // The same question answered as an address rather than a distance. The
    // address has to be built back up out of the guest's own base and the
    // offset, because what the host searched is the guest's bytes where they
    // lie and a host pointer into them means nothing over there.
    case 35: {
    if (sym == "_strpbrk") {
        uint32_t s = a.next();
        std::string hs, hset;
        std::string_view text = gview(s, hs), set = gview(a.next(), hset);
        size_t at = text.find_first_of(set);
        ret32(cpu, at == std::string_view::npos ? 0 : s + static_cast<uint32_t>(at));
        return true;
    }
    }  // and on into case 36
    // strtok, which is strsep with the empty tokens skipped and -- in the
    // plain spelling -- with the caller's place kept for it.
    //
    // Walked here rather than handed to the host's strtok_r, because the state
    // a caller gets back is a pointer *into the string*, and the string is the
    // guest's: the host's would hand back one of its own addresses, and
    // strtok's whole contract is that the next call carries on from where the
    // last one stopped. So the position is kept as a guest address either way
    // -- in the caller's own char** for strtok_r, and in a cell of this
    // session's for strtok, which is what makes a session that ends between
    // two calls unable to leave a stale pointer behind.
    case 36: {
    if (sym == "_strtok" || sym == "_strtok_r") {
        uint32_t s = a.next();
        std::string hd;
        std::string_view delim = gview(a.next(), hd);
        uint32_t state = sym == "_strtok_r" ? a.next() : 0;
        // The plain form's place, which is guest memory of this session's own.
        // Zeroed when it is made: a fresh block is whatever the heap last had
        // there, and a strtok(NULL, ...) before any strtok(s, ...) would
        // otherwise walk from a leftover address.
        auto ownState = [&]() -> uint32_t {
            auto& cell = string_cells_["\1strtok"];
            if (!cell) {
                cell = heap_.alloc(4);
                if (cell) memory.write<uint32_t>(cell, 0);
            }
            return cell;
        };
        uint32_t at = s;
        if (!at) {
            if (sym == "_strtok_r") {
                if (!state || !range(state, 4)) { ret32(cpu, 0); return true; }
                at = memory.read<uint32_t>(state);
            } else {
                uint32_t cell = ownState();
                at = cell ? memory.read<uint32_t>(cell) : 0;
            }
        }
        auto save = [&](uint32_t next) {
            if (sym == "_strtok_r") {
                if (state && range(state, 4)) memory.write<uint32_t>(state, next);
            } else if (uint32_t cell = ownState()) {
                memory.write<uint32_t>(cell, next);
            }
        };
        if (!at) { ret32(cpu, 0); return true; }
        std::string hs;
        std::string_view text = gview(at, hs);
        size_t start = text.find_first_not_of(delim);
        if (start == std::string_view::npos) {
            save(0);
            ret32(cpu, 0);
            return true;
        }
        size_t end = text.find_first_of(delim, start);
        if (end == std::string_view::npos) {
            save(0);
        } else {
            // The separator is overwritten in the guest's own string, which is
            // what makes the token a C string: the caller was told strtok
            // would do that to it.
            cstr(at)[end] = 0;
            save(at + static_cast<uint32_t>(end) + 1);
        }
        ret32(cpu, at + static_cast<uint32_t>(start));
        return true;
    }
    }  // and on into case 37
    case 37: {
    if (sym == "_strlcpy" || sym == "___strlcpy_chk") {
        uint32_t d = a.next();
        std::string hs;
        std::string_view src = gview(a.next(), hs);
        size_t cap = std::min<size_t>(a.next(), room(d));
        if (cap) {
            size_t n = std::min(src.size(), cap - 1);
            memmove(cstr(d), src.data(), n);
            cstr(d)[n] = 0;
        }
        // The length it would have needed, not the length it wrote: that
        // difference is the whole reason a caller chose this over strncpy.
        ret32(cpu, static_cast<uint32_t>(src.size()));
        return true;
    }
    }  // and on into case 38
    // strlcat, which is strlcpy's other half and travels with it.
    //
    // It appends and answers the length the result would have needed, and the
    // truncation rule is the one that catches people out: the answer counts
    // the *whole* of what was wanted, so a caller comparing it against the
    // capacity learns whether anything was lost.
    case 38: {
    if (sym == "_strlcat" || sym == "___strlcat_chk") {
        uint32_t d = a.next();
        std::string hs;
        std::string_view src = gview(a.next(), hs);
        size_t cap = std::min<size_t>(a.next(), room(d));
        // strnlen rather than strlen: a destination with no terminator inside
        // the capacity is not a string, and the answer is the capacity itself.
        size_t have = 0;
        while (have < cap && cstr(d)[have] != 0) ++have;
        if (have < cap) {
            size_t n = std::min(src.size(), cap - have - 1);
            memmove(cstr(d) + have, src.data(), n);
            cstr(d)[have + n] = 0;
        }
        ret32(cpu, static_cast<uint32_t>(have + src.size()));
        return true;
    }
    }  // and on into case 40
    // atoi and atol are libc's strtol in base 10, and atof its strtod: the
    // same answers at the guest's width, and the same errno, which libc's
    // leave behind them too.
    case 40: {
    if (sym == "_atoi" || sym == "_atol") {
        std::string h;
        int e = 0;
        const uint32_t v = strtolGuest(gview(a.next(), h).data(), nullptr, 10, true, &e);
        if (e) return failWith(e, v);
        ret32(cpu, v);
        return true;
    }
    }  // and on into case 41
    case 41: {
    if (sym == "_atof") {
        std::string h;
        int e = 0;
        retd(cpu, strtodGuest(gview(a.next(), h).data(), nullptr, flushesToZero(cpu), &e));
        if (e) if (uint32_t cell = errnoCell()) memory.write<int32_t>(cell, e);
        return true;
    }
    }  // and on into case 42
    // The parsers that hand back where they stopped. The guest gets that as one
    // of its own addresses, worked out from how far into the string the host
    // got -- which is the same distance whether it read a copy or the original.
    //
    // The `_l` forms take a locale after the end pointer and are otherwise the
    // same call, and they get the same treatment the printf family above gets
    // for the same reason: what a locale changes in a number is the decimal
    // point and the grouping, and a caller that has named one has almost
    // always named the C locale on purpose -- libc++'s num_get parses through
    // strtod_l precisely so that the punctuation is its own business and not
    // the C library's. libswiftCore imports all three.
    //
    // `long double` is a double in the guest -- armv7 has no wider one -- so
    // strtold_l is not an approximation here but the same parse the guest's
    // own C library would have made, and it comes back through retd like any
    // other double. Nothing on this side's `long double` is touched, which is
    // what lets this answer honestly where the generated path could not: see
    // the note on the 'q' tag in generated_marshal.h, where a host that made a long
    // double sixteen bytes stops the build rather than read half of one.
    //
    // strtof is the host's strtof and not a double narrowed, which rounded
    // twice ("1.00000005960464478" is 0x3f800001 on a device, and was
    // 0x3f800000 here) and lost a NaN's payload. errno is the guest's, as
    // libc's gdtoa sets it: ERANGE for a result that overflowed, or that
    // underflowed to zero or to a subnormal. And a double is read under the
    // caller's FPSCR, which on a device has FZ: gdtoa's last multiply then
    // makes a subnormal zero (1e-310 is 0 with ERANGE), where strtof builds
    // its float from the bits and keeps one.
    case 42: {
    if (sym == "_strtod" || sym == "_strtof" || sym == "_strtold" ||
        sym == "_strtod_l" || sym == "_strtof_l" || sym == "_strtold_l") {
        uint32_t s = a.next(), endp = a.next();
        std::string hstr;
        std::string_view str = gview(s, hstr);
        char* end = nullptr;
        int e = 0;
        if (sym == "_strtof" || sym == "_strtof_l") {
            errno = 0;
            const float f = strtof(str.data(), &end);
            e = errno;
            retf(cpu, f);
        } else {
            retd(cpu, strtodGuest(str.data(), &end, flushesToZero(cpu), &e));
        }
        if (endp) memory.write<uint32_t>(endp, s + static_cast<uint32_t>(end - str.data()));
        if (e) if (uint32_t cell = errnoCell()) memory.write<int32_t>(cell, e);
        return true;
    }
    }  // and on into case 43
    case 43: {
    if (sym == "_strtoll" || sym == "_strtoull") {
        uint32_t s = a.next(), endp = a.next(), base = a.next();
        std::string hstr;
        std::string_view str = gview(s, hstr);
        char* end = nullptr;
        errno = 0;
        long long v = sym == "_strtoll"
                          ? strtoll(str.data(), &end, base)
                          : static_cast<long long>(strtoull(str.data(), &end, base));
        const int e = errno;
        if (endp) memory.write<uint32_t>(endp, s + static_cast<uint32_t>(end - str.data()));
        if (e) if (uint32_t cell = errnoCell()) memory.write<int32_t>(cell, e);
        ret64(cpu, static_cast<uint64_t>(v));
        return true;
    }
    }  // and on into case 44

    // ---- output
    //
    // Two families, differing only in where the arguments are. The variadic
    // forms leave them where any call leaves them, in the registers and then
    // on the stack, so the same reader that has been walking arguments all
    // along keeps walking. The v- forms name a va_list, which on this platform
    // is a bare pointer into the caller's frame, so the words come from guest
    // memory instead -- and once past the named arguments the two are the same
    // sequence of words, which is why one formatter serves both.
    case 44: {
    auto stackWords = [&a] { return a.next(); };
    auto listWords = [&memory](uint32_t ap) {
        return [&memory, cursor = ap]() mutable -> uint32_t {
            uint32_t v = memory.regionEnd(cursor) >= cursor + 4 ? memory.read<uint32_t>(cursor) : 0;
            cursor += 4;
            return v;
        };
    };
    // Where the guest meant to write it, and how much room it said there was.
    // A guest that asks for the unbounded form is taken at its word, as the
    // real one is: what bounds it then is the string it built.
    auto writeOut = [&](uint32_t dst, uint64_t room, const std::string& s) {
        // No room is no write at all, not even of the terminator, and the
        // buffer may be null: snprintf(NULL, 0, ...) is how C99 asks for a
        // length. Writing the terminator anyway refused that call as a write
        // to address zero, and a guest that sizes a string this way while it
        // launches is left with half its state unset.
        if (room == 0) {
            ret32(cpu, static_cast<uint32_t>(s.size()));
            return true;
        }
        uint64_t n = std::min<uint64_t>(s.size(), room - 1);
        if (!range(dst, n + 1)) return bail("formatted output");
        if (n) memory.writeBytes(dst, s.data(), static_cast<size_t>(n));
        memory.write<uint8_t>(dst + static_cast<uint32_t>(n), 0);
        // The count is what would have been written had there been room, which
        // is how a caller learns it needs a bigger buffer.
        ret32(cpu, static_cast<uint32_t>(s.size()));
        return true;
    };
    // The `_l` forms take a locale as their last argument and are otherwise
    // the same call. The formatting here is the C locale's whatever the guest
    // asks for -- what a locale changes is the decimal point and the
    // thousands grouping, and a guest that has gone to the trouble of naming
    // one is almost always naming the C locale on purpose: this is what
    // libc++'s num_put uses to turn a double into digits it will then
    // re-punctuate itself.
    if (sym == "_sprintf" || sym == "___sprintf_chk" || sym == "_vsprintf" ||
        sym == "___vsprintf_chk" || sym == "_snprintf" ||
        sym == "___snprintf_chk" || sym == "_vsnprintf" ||
        sym == "___vsnprintf_chk" || sym == "_asprintf" || sym == "_vasprintf" ||
        sym == "_sprintf_l" || sym == "_snprintf_l" || sym == "_vsprintf_l" ||
        sym == "_vsnprintf_l" || sym == "_asprintf_l" || sym == "_vasprintf_l") {
        const bool sized = sym.find("snprintf") != std::string::npos;
        const bool allocating = sym.find("asprintf") != std::string::npos;
        const bool from_list = sym.find("_v") != std::string::npos;
        const bool localed = sym.size() > 2 &&
                             sym.compare(sym.size() - 2, 2, "_l") == 0;
        uint32_t dst = a.next();
        uint64_t room = sized ? a.next() : UINT32_MAX;
        // The locale sits between the size and the format, which is the one
        // place these differ from the calls above.
        if (localed) a.next();
        // The _chk forms carry a mode and the destination's size as the
        // compiler measured it, in front of the format string. The size is a
        // bound: the real one aborts rather than write past it, so output that
        // does not fit is output a device of the day never wrote. Cut to fit
        // instead of written on over whatever follows -- a guest that copies
        // its server's answer with __sprintf_chk(buf, 0, 256, answer) gets, now
        // the server is gone, a page that runs to kilobytes, and the copy would
        // run on through its caller's frame. (size_t)-1 is "unknown" and bounds
        // nothing.
        uint64_t measured = UINT64_MAX;
        if (sym.compare(0, 3, "___") == 0) {
            a.next();
            const uint32_t slen = a.next();
            if (slen != UINT32_MAX) measured = slen;
        }
        std::string fmt = gstr(a.next());
        GuestFormat how;
        how.flushToZero = flushesToZero(cpu);
        std::string s = from_list ? formatGuest(memory, fmt, listWords(a.next()), &how)
                                  : formatGuest(memory, fmt, stackWords, &how);
        // A wide character the C locale has no byte for: -1 and EILSEQ, and
        // nothing in the buffer but its terminator, which is where libc's
        // snprintf and sprintf put it when the formatting failed. asprintf
        // hands back no string, and says ENOMEM whatever went wrong.
        if (how.failed) {
            if (allocating) {
                if (range(dst, 4)) memory.write<uint32_t>(dst, 0);
                return failWith(ENOMEM, UINT32_MAX);
            }
            if (std::min(room, measured) > 0 && range(dst, 1)) memory.write<uint8_t>(dst, 0);
            return failWith(EILSEQ, UINT32_MAX);
        }
        if (!allocating && measured < room && s.size() >= measured) {
            static int said = 0;
            if (said++ < 4) {
                NSLog(@"ios32: %s made %zu bytes for a %llu-byte buffer; cut to fit, "
                      @"where the real one would have aborted",
                      sym.c_str() + 1, s.size(), measured);
            }
        }
        if (!allocating) return writeOut(dst, std::min(room, measured), s);
        // Not a buffer of the caller's but one this has to find: the guest is
        // handed the address of a string it then owns and frees.
        uint32_t p = heap_.alloc(static_cast<uint32_t>(s.size()) + 1);
        if (!range(dst, 4) || !p) { ret32(cpu, UINT32_MAX); return true; }
        memory.writeBytes(p, s.data(), s.size());
        memory.write<uint8_t>(p + static_cast<uint32_t>(s.size()), 0);
        memory.write<uint32_t>(dst, p);
        ret32(cpu, static_cast<uint32_t>(s.size()));
        return true;
    }
    // Everything with nowhere to go. The guest's stdout and stderr are
    // whatever its own runtime set up, and an app that writes to them is
    // talking to a console it no longer has -- so it all ends up in the log,
    // which is the only console there is.
    //
    // A file the guest opened for itself is somewhere to go, though, and goes
    // there. These had answered every stream with the log, so a file written
    // with fprintf kept only what the compiler had made into fwrite calls:
    // TinyXML's SaveFile prints its attributes with "%s=\"%s\"" and the
    // spaces between them with fputc, and a save written that way came back as
    // the 11 bytes of "<?xml ", "?>" and " />" -- unreadable at the next
    // launch.
    auto ownFile = [&](uint32_t stream) -> FILE* {
        const uint32_t i = fileIndex(stream);
        return i >= kStandardStreams && i < files_.size() ? files_[i] : nullptr;
    };
    if (sym == "_vsyslog") {
        // syslog with the arguments in a va_list; see _syslog.
        const uint32_t priority = a.next();
        const std::string fmt = gstr(a.next());
        GuestFormat how;
        how.flushToZero = flushesToZero(cpu);
        const std::string text = formatGuest(memory, fmt, listWords(a.next()), &how);
        NSLog(@"ios32: guest syslog <%u>: %s", priority, text.c_str());
        return true;
    }
    if (sym == "_printf" || sym == "_vprintf" || sym == "_fprintf" ||
        sym == "_vfprintf" || sym == "___fprintf_chk" ||
        sym == "___printf_chk" || sym == "___vprintf_chk" ||
        sym == "___vfprintf_chk") {
        const bool from_list = sym.find("_v") != std::string::npos;
        const uint32_t stream = sym.find("fprintf") != std::string::npos ? a.next() : 0;
        if (sym.compare(0, 3, "___") == 0) a.next();
        std::string fmt = gstr(a.next());
        GuestFormat how;
        how.flushToZero = flushesToZero(cpu);
        std::string s = from_list ? formatGuest(memory, fmt, listWords(a.next()), &how)
                                  : formatGuest(memory, fmt, stackWords, &how);
        // Failed as snprintf above fails: nothing written, -1 and EILSEQ.
        if (how.failed) return failWith(EILSEQ, UINT32_MAX);
        if (FILE* f = ownFile(stream)) {
            const size_t wrote = ::fwrite(s.data(), 1, s.size(), f);
            ret32(cpu, wrote == s.size() ? static_cast<uint32_t>(s.size()) : UINT32_MAX);
            return true;
        }
        NSLog(@"ios32 guest: %s", s.c_str());
        ret32(cpu, static_cast<uint32_t>(s.size()));
        return true;
    }
    if (sym == "_puts" || sym == "_fputs" || sym == "_perror") {
        if (sym == "_fputs") {
            std::string s = gstr(a.next());
            if (FILE* f = ownFile(a.next())) {
                ret32(cpu, ::fputs(s.c_str(), f) >= 0 ? 1u : UINT32_MAX);
                return true;
            }
            NSLog(@"ios32 guest: %s", s.c_str());
        } else {
            NSLog(@"ios32 guest: %s", gstr(a.next()).c_str());
        }
        ret32(cpu, 1);
        return true;
    }
    if (sym == "_fputc" || sym == "_putc" || sym == "_putchar") {
        uint32_t c = a.next();
        if (sym != "_putchar") {
            if (FILE* f = ownFile(a.next())) {
                ret32(cpu, static_cast<uint32_t>(::fputc(static_cast<int>(c & 0xFF), f)));
                return true;
            }
        }
        ret32(cpu, c);  // the character written, which is success
        return true;
    }
    // putw(w, stream): the int as its four bytes, in the order they lie in
    // memory, which is the guest's order and the host's alike. Zero for
    // written and EOF for not, and a stream that is not a file of the guest's
    // has nowhere for binary to go: the console is a log of lines.
    if (sym == "_putw") {
        const int32_t w = static_cast<int32_t>(a.next());
        if (FILE* f = ownFile(a.next())) {
            ret32(cpu, ::fwrite(&w, sizeof w, 1, f) == 1 ? 0u : UINT32_MAX);
            return true;
        }
        ret32(cpu, 0);
        return true;
    }
    // ---- input, from a string the guest already has
    if (sym == "_sscanf" || sym == "_vsscanf" || sym == "___isoc99_sscanf") {
        std::string in = guestText(memory, a.next(), 1u << 16);
        std::string fmt = gstr(a.next());
        const bool fz = flushesToZero(cpu);
        int n = sym == "_vsscanf" ? scanGuest(memory, in, fmt, listWords(a.next()), nullptr, fz)
                                  : scanGuest(memory, in, fmt, stackWords, nullptr, fz);
        ret32(cpu, static_cast<uint32_t>(n));
        return true;
    }
    }  // and on into case 99

    // ---- math
    //
    // libm, the integer absolute values, div and ldiv are the library's, which
    // the interpreter's loop answers where the guest calls one: see
    // rust/crates/ios32-interpreter/src/imports.rs, which keeps what these arms
    // knew -- that div_t comes back through the caller's frame, that lroundf
    // answers in an integer register -- with the answers. What is left of the
    // maths here is <fenv.h>.
    case 99: {
    // <fenv.h>, on the guest's own FPSCR rather than the host's: the host's
    // is an arm64 FPCR/FPSR pair, and the state a guest saves and restores
    // is the register its own VFP code runs under. On armv7 every one of
    // these is a field of that register -- the rounding mode is bits 23:22
    // (FE_TONEAREST..FE_TOWARDZERO are those bits in place), the exception
    // flags FE_INVALID..FE_INEXACT and FE_FLUSHTOZERO are its cumulative
    // flag bits, and an fenv_t is the register in its first word and three
    // reserved ones. _FE_DFL_ENV is bound as sixteen zero bytes: round to
    // nearest, nothing raised, no traps. Seventeen apps save and restore
    // the environment around a block of maths, most of them Unity.
    //
    // The register is the guest's as VMRS and VMSR have it (ios32/fp_mode.h):
    // the stored fields with the flags the thread has raised in FPSR, where
    // the guest's own arithmetic raises them; and a mode written here is the
    // host's FPCR's from the guest's next instruction, where its run begins.
    {
        constexpr uint32_t kAllExcept = 0x9F;      // FE_ALL_EXCEPT
        constexpr uint32_t kRound = 0x00C00000;    // the rounding-mode field
        constexpr uint32_t kTraps = 0x9F00;        // the trap enables
        auto readEnv = [&](uint32_t envp, uint32_t* v) {
            if (!envp || memory.regionEnd(envp) < static_cast<uint64_t>(envp) + 4) return false;
            *v = memory.read<uint32_t>(envp);
            return true;
        };
        auto writeEnv = [&](uint32_t envp) {
            if (!envp || memory.regionEnd(envp) < static_cast<uint64_t>(envp) + 16) return false;
            memory.write<uint32_t>(envp, guestFpscr(cpu));
            for (uint32_t k = 4; k < 16; k += 4) memory.write<uint32_t>(envp + k, 0);
            return true;
        };
        if (sym == "_fegetenv") {
            ret32(cpu, writeEnv(a.next()) ? 0u : 1u);
            return true;
        }
        if (sym == "_fesetenv") {
            uint32_t v = 0;
            if (!readEnv(a.next(), &v)) { ret32(cpu, 1); return true; }
            setGuestFpscr(cpu, v);
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_feholdexcept") {
            if (!writeEnv(a.next())) { ret32(cpu, 1); return true; }
            setGuestFpscr(cpu, guestFpscr(cpu) & ~(kAllExcept | kTraps));
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_feupdateenv") {
            const uint32_t raised = guestFpscr(cpu) & kAllExcept;
            uint32_t v = 0;
            if (!readEnv(a.next(), &v)) { ret32(cpu, 1); return true; }
            setGuestFpscr(cpu, v | raised);
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_fegetround") {
            ret32(cpu, guestFpscr(cpu) & kRound);
            return true;
        }
        if (sym == "_fesetround") {
            const uint32_t r = a.next();
            if (r & ~kRound) { ret32(cpu, 1); return true; }
            setGuestFpscr(cpu, (guestFpscr(cpu) & ~kRound) | r);
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_feclearexcept" || sym == "_feraiseexcept") {
            const uint32_t e = a.next() & kAllExcept;
            const uint32_t now = guestFpscr(cpu);
            setGuestFpscr(cpu, sym == "_feclearexcept" ? now & ~e : now | e);
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_fetestexcept") {
            ret32(cpu, guestFpscr(cpu) & a.next() & kAllExcept);
            return true;
        }
        // fexcept_t is an unsigned short.
        if (sym == "_fegetexceptflag") {
            const uint32_t flagp = a.next(), e = a.next() & kAllExcept;
            if (!flagp || memory.regionEnd(flagp) < static_cast<uint64_t>(flagp) + 2) {
                ret32(cpu, 1);
                return true;
            }
            memory.write<uint16_t>(flagp, static_cast<uint16_t>(guestFpscr(cpu) & e));
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_fesetexceptflag") {
            const uint32_t flagp = a.next(), e = a.next() & kAllExcept;
            if (!flagp || memory.regionEnd(flagp) < static_cast<uint64_t>(flagp) + 2) {
                ret32(cpu, 1);
                return true;
            }
            const uint32_t want = memory.read<uint16_t>(flagp) & e;
            setGuestFpscr(cpu, (guestFpscr(cpu) & ~e) | want);
            ret32(cpu, 0);
            return true;
        }
    }
    }  // and on into case 107

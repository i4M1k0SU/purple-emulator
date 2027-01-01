// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: the names that came later: MediaAccessibility's captions, NSZone, aio, the wide leftovers, __cxa_throw and libc++'s throws.
    if (sym == "_IOSurfaceAcceleratorTransferSurface") {
        ret32(cpu, kGuestIOUnsupported);
        return true;
    }
    // ---- MediaAccessibility: the person's caption style
    //
    // Opened rather than linked, as libresolv is. A behavior is a CFIndex,
    // a word here, written through the pointer when the guest gives one; a
    // CGFloat answer is a float in r0.
    // Named one by one rather than by prefix: the census reads a prefix as a
    // claim on every name that starts with it.
    if (sym == "_MACaptionAppearanceGetDisplayType" || sym == "_MACaptionAppearanceSetDisplayType" ||
        sym == "_MACaptionAppearanceAddSelectedLanguage" ||
        sym == "_MACaptionAppearanceCopyForegroundColor" || sym == "_MACaptionAppearanceCopyBackgroundColor" ||
        sym == "_MACaptionAppearanceCopyWindowColor" || sym == "_MACaptionAppearanceCopyFontDescriptorForStyle" ||
        sym == "_MACaptionAppearanceGetTextEdgeStyle" || sym == "_MACaptionAppearanceGetRelativeCharacterSize" ||
        sym == "_MACaptionAppearanceGetForegroundOpacity" || sym == "_MACaptionAppearanceGetBackgroundOpacity" ||
        sym == "_MACaptionAppearanceGetWindowOpacity" ||
        sym == "_MACaptionAppearanceGetWindowRoundedCornerRadius") {
        static void* lib = dlopen("/System/Library/Frameworks/MediaAccessibility.framework/MediaAccessibility",
                                  RTLD_LAZY);
        auto entry = [&](const char* name) { return lib ? dlsym(lib, name) : nullptr; };
        const long domain = static_cast<int32_t>(a.next());
        if (sym == "_MACaptionAppearanceGetDisplayType") {
            auto fn = (long (*)(long))entry("MACaptionAppearanceGetDisplayType");
            ret32(cpu, static_cast<uint32_t>(fn ? fn(domain) : 0));
            return true;
        }
        if (sym == "_MACaptionAppearanceSetDisplayType") {
            auto fn = (void (*)(long, long))entry("MACaptionAppearanceSetDisplayType");
            const long type = static_cast<int32_t>(a.next());
            if (fn) fn(domain, type);
            return true;
        }
        if (sym == "_MACaptionAppearanceAddSelectedLanguage") {
            auto fn = (bool (*)(long, CFStringRef))entry("MACaptionAppearanceAddSelectedLanguage");
            auto language = (CFStringRef)objc.objectFor(a.next());
            ret32(cpu, fn && language && fn(domain, language) ? 1u : 0u);
            return true;
        }
        const uint32_t behavior_at = a.next();
        long behavior = 0;
        const std::string name(sym.c_str() + 1);
        uint32_t answer = 0;
        if (sym == "_MACaptionAppearanceCopyForegroundColor" || sym == "_MACaptionAppearanceCopyBackgroundColor" ||
            sym == "_MACaptionAppearanceCopyWindowColor") {
            // A CGColorRef and a CTFontDescriptorRef, held as what they are
            // to this file, which includes neither framework.
            auto fn = (const void* (*)(long, long*))entry(name.c_str());
            const void* c = fn ? fn(domain, &behavior) : nullptr;
            answer = c ? objc.handleFor(const_cast<void*>(c)) : 0;
        } else if (sym == "_MACaptionAppearanceCopyFontDescriptorForStyle") {
            auto fn = (const void* (*)(long, long*, long))entry(name.c_str());
            const long style = static_cast<int32_t>(a.next());
            const void* d = fn ? fn(domain, &behavior, style) : nullptr;
            answer = d ? objc.handleFor(const_cast<void*>(d)) : 0;
        } else if (sym == "_MACaptionAppearanceGetTextEdgeStyle") {
            auto fn = (long (*)(long, long*))entry(name.c_str());
            answer = static_cast<uint32_t>(fn ? fn(domain, &behavior) : 0);
        } else if (sym == "_MACaptionAppearanceGetRelativeCharacterSize" ||
                   sym == "_MACaptionAppearanceGetForegroundOpacity" ||
                   sym == "_MACaptionAppearanceGetBackgroundOpacity" ||
                   sym == "_MACaptionAppearanceGetWindowOpacity" ||
                   sym == "_MACaptionAppearanceGetWindowRoundedCornerRadius") {
            auto fn = (double (*)(long, long*))entry(name.c_str());
            const float v = static_cast<float>(fn ? fn(domain, &behavior)
                                                  : sym == "_MACaptionAppearanceGetRelativeCharacterSize" ? 1.0 : 0.0);
            memcpy(&answer, &v, 4);
        }
        if (behavior_at && range(behavior_at, 4)) memory.write<int32_t>(behavior_at, static_cast<int32_t>(behavior));
        ret32(cpu, answer);
        return true;
    }
    // AppSupport's path for a shared preferences domain, which is the mobile
    // user's Preferences directory: what a guest then reads through it is the
    // host's to say nothing about, and the path is where it would have been.
    if (sym == "_CPCopySharedResourcesPreferencesDomainForDomain") {
        auto domain = (NSString*)objc.objectFor(a.next());
        NSString* path = [@"/var/mobile/Library/Preferences/" stringByAppendingString:domain ?: @""];
        ret32(cpu, objc.handleFor((void*)[path copy]));
        return true;
    }
    if (sym == "_sys_cache_control" || sym == "_IOObjectRelease") {
        // A cache flush over code this side runs, which needs none; and an
        // IOKit object, of which this side hands out none to release.
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_SCError") {
        ret32(cpu, 0);  // kSCStatusOK: nothing here has failed
        return true;
    }
    if (sym == "_SCErrorString") {
        const int32_t code = static_cast<int32_t>(a.next());
        ret32(cpu, textCell("SCErrorString " + std::to_string(code),
                            code == 0 ? "Success!" : ::strerror(code)));
        return true;
    }
    if (sym == "___isnand") {
        const double v = a.nextd();
        ret32(cpu, std::isnan(v) ? 1 : 0);
        return true;
    }
    if (sym == "___mulodi4") {
        // compiler-rt's checked 64-bit multiply: the product, and whether it
        // overflowed through the third argument.
        const int64_t x = static_cast<int64_t>(a.next64()), y = static_cast<int64_t>(a.next64());
        const uint32_t overflow = a.next();
        int64_t r = 0;
        const bool over = __builtin_mul_overflow(x, y, &r);
        if (overflow && range(overflow, 4)) memory.write<uint32_t>(overflow, over ? 1 : 0);
        ret64(cpu, static_cast<uint64_t>(r));
        return true;
    }
    // The slow paths of putc_unlocked and getc_unlocked, which the guest's
    // compiler inlined: `--fp->_w < 0 ? __swbuf(c, fp) : (*fp->_p++ = c)`,
    // and the same over _r for a read. A FILE* here is a handle, the address
    // of a slot of zeroes but for its descriptor -- see kFileHandleBase --
    // so the counter the inline code decrements is always at zero, the
    // decrement always goes negative, and every character comes here. Each
    // call puts its counter back to zero for the next one.
    if (sym == "___swbuf" || sym == "___srget") {
        const bool writing = sym == "___swbuf";
        const uint32_t c = writing ? a.next() : 0, fp = a.next();
        const uint32_t counter = fp + (writing ? 8 : 4);
        if (fp - kFileHandleBase < kFileHandlePage && range(counter, 4)) memory.write<uint32_t>(counter, 0);
        cpu.r[0] = writing ? c : fp;
        cpu.r[1] = fp;
        return call(writing ? "_fputc" : "_fgetc", interpreter, objc, err);
    }
    if (sym == "_creat") {
        const uint32_t path = a.next(), mode = a.next();
        cpu.r[0] = path;
        cpu.r[1] = O_CREAT | O_WRONLY | O_TRUNC;
        cpu.r[2] = mode;
        return call("_open", interpreter, objc, err);
    }
    if (sym == "_ether_ntoa") {
        const uint32_t addr = a.next();
        if (!range(addr, 6)) { ret32(cpu, 0); return true; }
        const uint8_t* e = memory.host(addr);
        char buf[24];
        snprintf(buf, sizeof buf, "%x:%x:%x:%x:%x:%x", e[0], e[1], e[2], e[3], e[4], e[5]);
        // One buffer the next call overwrites, as the real one's is.
        uint32_t& cellv = libc_text_cells_["ether_ntoa"];
        if (!cellv) cellv = heap_.alloc(24);
        if (cellv) memcpy(memory.host(cellv), buf, strlen(buf) + 1);
        ret32(cpu, cellv);
        return true;
    }
    if (sym == "_getchar") {
        ret32(cpu, UINT32_MAX);  // EOF: there is no console to read
        return true;
    }
    if (sym == "_gethostid") {
        ret32(cpu, static_cast<uint32_t>(::gethostid()));
        return true;
    }
    if (sym == "_srand48") {
        ::srand48(static_cast<int32_t>(a.next()));
        return true;
    }
    // The rest of the small C library the 1,346-app survey found imported
    // and nothing answered: BSD's spellings of functions this side already
    // has, the 48-bit generator's seed, and a handful of process questions.
    if (sym == "_rindex") {
        cpu.r[0] = a.next();
        cpu.r[1] = a.next();
        return call("_strrchr", interpreter, objc, err);
    }
    if (sym == "_bcmp") {
        // Zero when equal and something else when not, which memcmp's
        // answer is -- the sign is more than bcmp promises, never less.
        cpu.r[0] = a.next();
        cpu.r[1] = a.next();
        cpu.r[2] = a.next();
        return call("_memcmp", interpreter, objc, err);
    }
    if (sym == "___popcountsi2") {
        ret32(cpu, static_cast<uint32_t>(__builtin_popcount(a.next())));
        return true;
    }
    if (sym == "_seed48") {
        // Three shorts in; the previous three out, in one cell the next call
        // overwrites, as the real one's static array is.
        const uint32_t at = a.next();
        unsigned short x[3] = {0, 0, 0};
        if (at && range(at, 6)) memcpy(x, memory.host(at), 6);
        const unsigned short* was = ::seed48(x);
        uint32_t& cellv = libc_text_cells_["seed48"];
        if (!cellv) cellv = heap_.alloc(8);
        if (cellv && was) memory.writeBytes(cellv, was, 6);
        ret32(cpu, cellv);
        return true;
    }
    if (sym == "_setgid") {
        // As setuid: the group the guest already is, and nobody else's.
        const uint32_t gid = a.next();
        if (gid != 501 && gid != ::getgid()) return failWith(EPERM, UINT32_MAX);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_chflags") {
        // The guest's own files only matter for UF_NODUMP and the like, which
        // the host honours on its own files as a device would on the guest's.
        const std::string path = gstr(a.next());
        const uint32_t flags = a.next();
        if (::chflags(path.c_str(), flags) != 0) return failWith(errno, UINT32_MAX);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_strftime_l") {
        // The C locale's strftime, which is what a named locale reaches here;
        // the first four arguments are already where strftime takes them.
        return call("_strftime", interpreter, objc, err);
    }
    if (sym == "_link_ntoa") {
        // A struct sockaddr_dl has the same bytes on both sides -- a length,
        // a family, a short index and four byte counts ahead of the data --
        // so the host's own reading of a copy is the answer.
        const uint32_t at = a.next();
        alignas(8) unsigned char raw[256] = {};
        const uint32_t len = at && range(at, 1) ? memory.read<uint8_t>(at) : 0;
        if (len < 8 || !range(at, len)) { ret32(cpu, 0); return true; }
        memcpy(raw, memory.host(at), len);
        const char* text = ::link_ntoa(reinterpret_cast<const struct sockaddr_dl*>(raw));
        uint32_t& cellv = libc_text_cells_["link_ntoa"];
        if (!cellv) cellv = heap_.alloc(64);
        if (cellv && text) snprintf(reinterpret_cast<char*>(memory.host(cellv)), 64, "%s", text);
        ret32(cpu, cellv);
        return true;
    }
    if (sym == "_mstats") {
        // struct mstats is five size_t and comes back in the caller's buffer.
        // The guest heap's own counts: what was handed out, and the rest of
        // the arena as free.
        const uint32_t out = a.next();
        if (out && range(out, 20)) {
            const uint32_t used = heap_.used(), total = heap_.capacity();
            memory.write<uint32_t>(out, total);
            memory.write<uint32_t>(out + 4, 0);
            memory.write<uint32_t>(out + 8, used);
            memory.write<uint32_t>(out + 12, static_cast<uint32_t>(heap_.freeBlocks()));
            memory.write<uint32_t>(out + 16, total > used ? total - used : 0);
        }
        ret32(cpu, out);
        return true;
    }
    if (sym == "_wcsspn" || sym == "_wcscspn") {
        // The length of the run at the front of `s` whose characters are all
        // in (wcsspn) or all out of (wcscspn) the set.
        const uint32_t s0 = a.next(), set = a.next();
        std::vector<uint32_t> chars;
        for (uint32_t p = set; p && range(p, 4); p += 4) {
            const uint32_t c = memory.read<uint32_t>(p);
            if (!c) break;
            chars.push_back(c);
        }
        const bool want_in = sym == "_wcsspn";
        uint32_t n = 0;
        for (uint32_t p = s0; p && range(p, 4); p += 4, ++n) {
            const uint32_t c = memory.read<uint32_t>(p);
            if (!c) break;
            const bool in = std::find(chars.begin(), chars.end(), c) != chars.end();
            if (in != want_in) break;
        }
        ret32(cpu, n);
        return true;
    }
    // wcstok(s, delim, &last), the three-argument form this libc has always
    // had: strtok_r over four-byte characters. The token is a pointer into
    // the guest's own string, the separator after it is overwritten there
    // with a zero, and where to carry on from is kept in the caller's
    // wchar_t*, as a guest address.
    if (sym == "_wcstok") {
        const uint32_t s0 = a.next(), set = a.next(), last = a.next();
        const bool keeps = last && range(last, 4);
        uint32_t at = s0;
        if (!at) at = keeps ? memory.read<uint32_t>(last) : 0;
        if (!at) { ret32(cpu, 0); return true; }
        std::vector<uint32_t> chars;
        for (uint32_t p = set; p && range(p, 4); p += 4) {
            const uint32_t c = memory.read<uint32_t>(p);
            if (!c) break;
            chars.push_back(c);
        }
        auto separates = [&](uint32_t c) {
            return std::find(chars.begin(), chars.end(), c) != chars.end();
        };
        // The character at p, and zero where the string runs off its memory.
        auto ch = [&](uint32_t p) -> uint32_t { return range(p, 4) ? memory.read<uint32_t>(p) : 0; };
        while (ch(at) && separates(ch(at))) at += 4;
        if (!ch(at)) {
            if (keeps) memory.write<uint32_t>(last, 0);
            ret32(cpu, 0);
            return true;
        }
        uint32_t end = at;
        while (ch(end) && !separates(ch(end))) end += 4;
        uint32_t next = 0;
        if (ch(end)) {
            if (!memory.isWritable(end) || !memory.isWritable(end + 3)) return bail("wcstok");
            memory.write<uint32_t>(end, 0);
            next = end + 4;
        }
        if (keeps) memory.write<uint32_t>(last, next);
        ret32(cpu, at);
        return true;
    }
    if (sym == "_strptime_l") {
        // The C locale's strptime, which is what a named locale reaches here.
        const uint32_t buf = a.next(), fmt = a.next(), tm = a.next();
        cpu.r[0] = buf;
        cpu.r[1] = fmt;
        cpu.r[2] = tm;
        return call("_strptime", interpreter, objc, err);
    }
    if (sym == "_times") {
        // struct tms is four clock_t, each a long -- four bytes here.
        const uint32_t out = a.next();
        struct tms t;
        const clock_t now = ::times(&t);
        if (out && range(out, 16)) {
            memory.write<uint32_t>(out, static_cast<uint32_t>(t.tms_utime));
            memory.write<uint32_t>(out + 4, static_cast<uint32_t>(t.tms_stime));
            memory.write<uint32_t>(out + 8, static_cast<uint32_t>(t.tms_cutime));
            memory.write<uint32_t>(out + 12, static_cast<uint32_t>(t.tms_cstime));
        }
        ret32(cpu, static_cast<uint32_t>(now));
        return true;
    }
    if (sym == "_pclose") {
        // popen hands out no stream here, so there is none to close.
        a.next();
        return failWith(ECHILD, UINT32_MAX);
    }
    if (sym == "_getsectdatafromheader") {
        // A section of an image the guest has mapped, found by walking its
        // own load commands: LC_SEGMENT, then its sections of 68 bytes --
        // sectname, segname, addr, size. The address is the section's own,
        // which for the main image is where it is.
        const uint32_t mh = a.next();
        const std::string seg = gstr(a.next()), sect = gstr(a.next());
        const uint32_t size_at = a.next();
        uint32_t found = 0, found_size = 0;
        if (range(mh, 28) && memory.read<uint32_t>(mh) == 0xFEEDFACEu) {
            const uint32_t ncmds = memory.read<uint32_t>(mh + 16);
            uint32_t at = mh + 28;
            for (uint32_t i = 0; i < ncmds && range(at, 8) && !found; ++i) {
                const uint32_t cmd = memory.read<uint32_t>(at), size = memory.read<uint32_t>(at + 4);
                if (cmd == 0x1 && range(at, 56) && guestText(memory, at + 8, 16) == seg) {
                    const uint32_t nsects = memory.read<uint32_t>(at + 48);
                    for (uint32_t k = 0; k < nsects; ++k) {
                        const uint32_t s0 = at + 56 + 68 * k;
                        if (!range(s0, 68)) break;
                        if (guestText(memory, s0, 16) == sect) {
                            found = memory.read<uint32_t>(s0 + 32);
                            found_size = memory.read<uint32_t>(s0 + 36);
                            break;
                        }
                    }
                }
                if (!size) break;
                at += size;
            }
        }
        if (size_at && range(size_at, 4)) memory.write<uint32_t>(size_at, found_size);
        ret32(cpu, found);
        return true;
    }
    if (sym == "_NSZoneMalloc" || sym == "_NSZoneCalloc" || sym == "_NSZoneRealloc" ||
        sym == "_NSZoneFree") {
        // Zones are long gone; every one of these is the default zone, which
        // is malloc's heap.
        a.next();  // the zone
        if (sym == "_NSZoneMalloc") {
            cpu.r[0] = a.next();
            return call("_malloc", interpreter, objc, err);
        }
        if (sym == "_NSZoneCalloc") {
            const uint32_t n = a.next(), size = a.next();
            cpu.r[0] = n;
            cpu.r[1] = size;
            return call("_calloc", interpreter, objc, err);
        }
        if (sym == "_NSZoneRealloc") {
            const uint32_t p = a.next(), size = a.next();
            cpu.r[0] = p;
            cpu.r[1] = size;
            return call("_realloc", interpreter, objc, err);
        }
        cpu.r[0] = a.next();
        return call("_free", interpreter, objc, err);
    }
    if (sym == "_pthread_attr_getschedparam") {
        // struct sched_param is the priority and four reserved bytes: the
        // one pthread_attr_setschedparam wrote down, or the default, 31.
        const uint32_t attr = a.next();
        const uint32_t param = a.next();
        if (!range(param, 8)) return failWith(EINVAL, EINVAL);
        SchedAttr s;
        schedAttr(attr, &s);
        memory.write<uint32_t>(param, static_cast<uint32_t>(s.priority));
        memory.write<uint32_t>(param + 4, 0);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_CC_MD2") {
        const uint32_t data = a.next(), len = a.next(), md = a.next();
        const uint8_t* p = len ? range(data, len) : nullptr;
        uint8_t* out = range(md, CC_MD2_DIGEST_LENGTH);
        if ((len && !p) || !out) { ret32(cpu, 0); return true; }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        CC_MD2(p, len, out);
#pragma clang diagnostic pop
        ret32(cpu, md);
        return true;
    }
    if (sym == "_fnmatch") {
        const std::string pattern = gstr(a.next()), str = gstr(a.next());
        ret32(cpu, static_cast<uint32_t>(::fnmatch(pattern.c_str(), str.c_str(),
                                                   static_cast<int>(a.next()))));
        return true;
    }
    if (sym == "_getlogin") {
        ret32(cpu, textCell("getlogin", "mobile"));
        return true;
    }
    // An interface's name, from the device's table (ios32/guest_network.h):
    // the name and zeros to IF_NAMESIZE, as the device's strncpy fills it; a
    // number it has not, 0 and 10 onwards, is NULL and ENXIO with the buffer
    // as it was.
    if (sym == "_if_indextoname") {
        const uint32_t index = a.next(), buf = a.next();
        const net::Interface* i = net::numbered(index);
        if (!i) return failWith(ENXIO, 0);
        if (!range(buf, IF_NAMESIZE)) return failWith(EFAULT, 0);
        char name[IF_NAMESIZE] = {0};
        strncpy(name, i->name, IF_NAMESIZE);
        memory.writeBytes(buf, name, IF_NAMESIZE);
        ret32(cpu, buf);
        return true;
    }
    if (sym == "_mbstowcs") {
        // wchar_t is four bytes on both sides, so the host's conversion is the
        // guest's; a null destination asks only how many there would be.
        const uint32_t dst = a.next();
        const std::string src = gstr(a.next());
        const uint32_t n = a.next();
        std::vector<wchar_t> out(src.size() + 1);
        const size_t got = ::mbstowcs(out.data(), src.c_str(), out.size());
        if (got == static_cast<size_t>(-1)) { ret32(cpu, UINT32_MAX); return true; }
        if (dst) {
            const size_t k = std::min<size_t>(n, got + 1);
            if (!range(dst, 4 * k)) return bail("mbstowcs");
            for (size_t i = 0; i < k; ++i)
                memory.write<uint32_t>(dst + 4 * static_cast<uint32_t>(i), static_cast<uint32_t>(out[i]));
            ret32(cpu, static_cast<uint32_t>(std::min<size_t>(n, got)));
        } else {
            ret32(cpu, static_cast<uint32_t>(got));
        }
        return true;
    }
    if (sym == "_wmemcmp" || sym == "_wmemcpy" || sym == "_wmemmove" || sym == "_wmemchr") {
        const uint32_t x = a.next(), y = a.next(), n = a.next();
        if (sym == "_wmemchr") {
            // (s, c, n): the first of n characters equal to c.
            for (uint32_t i = 0; i < n && range(x + 4 * i, 4); ++i) {
                if (memory.read<uint32_t>(x + 4 * i) == y) { ret32(cpu, x + 4 * i); return true; }
            }
            ret32(cpu, 0);
            return true;
        }
        if (n && (!range(x, 4ull * n) || !range(y, 4ull * n))) return bail(sym.c_str() + 1);
        if (sym == "_wmemcmp") {
            int32_t r = 0;
            for (uint32_t i = 0; i < n && !r; ++i) {
                const int32_t c1 = static_cast<int32_t>(memory.read<uint32_t>(x + 4 * i));
                const int32_t c2 = static_cast<int32_t>(memory.read<uint32_t>(y + 4 * i));
                r = c1 < c2 ? -1 : c1 > c2 ? 1 : 0;
            }
            ret32(cpu, static_cast<uint32_t>(r));
            return true;
        }
        if (n) memmove(memory.host(x), memory.host(y), 4ull * n);
        ret32(cpu, x);
        return true;
    }
    if (sym == "_zError") {
        const int32_t code = static_cast<int32_t>(a.next());
        ret32(cpu, textCell("zError " + std::to_string(code), ::zError(code)));
        return true;
    }
    if (sym == "_mkdtemp") {
        const uint32_t tmpl = a.next();
        std::string path = gstr(tmpl);
        std::vector<char> buf(path.begin(), path.end());
        buf.push_back(0);
        if (!::mkdtemp(buf.data())) return failWith(errno, 0);
        memory.writeBytes(tmpl, buf.data(), buf.size());
        ret32(cpu, tmpl);
        return true;
    }
    if (sym == "_res_9_getservers") {
        // The resolver's servers, as the host's resolver has them: a
        // res_sockaddr_union is 128 bytes of sockaddr on both sides. The
        // guest's res_state is not read -- every one is the default here.
        a.next();
        const uint32_t set = a.next();
        const int32_t cnt = static_cast<int32_t>(a.next());
        // libresolv is opened here rather than linked, the way SQLite is: the
        // launcher's link line is not this file's to change.
        static void* resolv = dlopen("/usr/lib/libresolv.9.dylib", RTLD_LAZY);
        static auto ninit = resolv ? (int (*)(res_state))dlsym(resolv, "res_9_ninit") : nullptr;
        static auto getservers = resolv ? (int (*)(res_state, union res_9_sockaddr_union*, int))
                                              dlsym(resolv, "res_9_getservers")
                                        : nullptr;
        static auto ndestroy = resolv ? (void (*)(res_state))dlsym(resolv, "res_9_ndestroy") : nullptr;
        struct __res_state host;
        memset(&host, 0, sizeof host);
        int n = 0;
        if (cnt > 0 && ninit && getservers && ndestroy && ninit(&host) == 0) {
            std::vector<union res_9_sockaddr_union> got(static_cast<size_t>(cnt));
            n = getservers(&host, got.data(), cnt);
            if (n > 0 && range(set, 128ull * n)) memory.writeBytes(set, got.data(), 128ull * n);
            ndestroy(&host);
        }
        ret32(cpu, static_cast<uint32_t>(n > 0 ? n : 0));
        return true;
    }
    if (sym == "_syslog") {
        // There is no syslog to reach from here, so it is the host's log.
        const uint32_t priority = a.next();
        const std::string fmt = gstr(a.next());
        auto words = [&a] { return a.next(); };
        GuestFormat how;
        how.flushToZero = flushesToZero(cpu);
        const std::string text = formatGuest(memory, fmt, words, &how);
        NSLog(@"ios32: guest syslog <%u>: %s", priority, text.c_str());
        return true;
    }
    if (sym == "_swprintf") {
        // (buf, n, wide format, ...): the format narrowed to UTF-8, formatted,
        // and the result widened back, at most n - 1 characters and a
        // terminator.
        const uint32_t buf = a.next(), n = a.next(), wfmt = a.next();
        const std::string fmt = utf8OfWide(memory, wfmt, 4096);
        auto words = [&a] { return a.next(); };
        GuestFormat how;
        how.wide = true;
        how.flushToZero = flushesToZero(cpu);
        const std::vector<uint32_t> text = pointsOfUtf8(formatGuest(memory, fmt, words, &how));
        if (!n || !range(buf, 4ull * n)) { ret32(cpu, UINT32_MAX); return true; }
        const size_t k = std::min<size_t>(text.size(), n - 1);
        for (size_t i = 0; i < k; ++i)
            memory.write<uint32_t>(buf + 4 * static_cast<uint32_t>(i), text[i]);
        memory.write<uint32_t>(buf + 4 * static_cast<uint32_t>(k), 0);
        ret32(cpu, text.size() < n ? static_cast<uint32_t>(text.size()) : UINT32_MAX);
        return true;
    }
    // The rest of the wide stdio the 1,346-app survey found: the varargs
    // printfs to a stream, the wide puts and gets, and swscanf. Each goes
    // through its narrow twin over UTF-8, which is what a wide stream here
    // writes and reads.
    auto writeWideText = [&](uint32_t stream, const std::string& text) -> bool {
        const uint32_t buf = heap_.alloc(static_cast<uint32_t>(text.size()) + 1);
        if (!buf) return false;
        memory.writeBytes(buf, text.data(), text.size());
        cpu.r[0] = buf;
        cpu.r[1] = 1;
        cpu.r[2] = static_cast<uint32_t>(text.size());
        cpu.r[3] = stream;
        const bool ok = call("_fwrite", interpreter, objc, err);
        heap_.free(buf);
        return ok;
    };
    if (sym == "_fwprintf" || sym == "_wprintf") {
        const uint32_t stream = sym == "_fwprintf" ? a.next() : kStdoutHandle;
        const std::string fmt = utf8OfWide(memory, a.next(), 4096);
        auto words = [&a] { return a.next(); };
        GuestFormat how;
        how.wide = true;
        how.flushToZero = flushesToZero(cpu);
        const std::string text = formatGuest(memory, fmt, words, &how);
        if (!writeWideText(stream, text)) return false;
        ret32(cpu, static_cast<uint32_t>(pointsOfUtf8(text).size()));
        return true;
    }
    // fputwc(c, stream) and putwc: one character, written as its UTF-8 bytes;
    // the character back, or WEOF if the write failed. A game may write its
    // saves a character at a time.
    if (sym == "_fputwc" || sym == "_putwc") {
        const uint32_t c = a.next(), stream = a.next();
        std::string text;
        if (c < 0x80) text.push_back(static_cast<char>(c));
        else if (c < 0x800) { text.push_back(static_cast<char>(0xC0 | (c >> 6))); text.push_back(static_cast<char>(0x80 | (c & 0x3F))); }
        else if (c < 0x10000) { text.push_back(static_cast<char>(0xE0 | (c >> 12))); text.push_back(static_cast<char>(0x80 | ((c >> 6) & 0x3F))); text.push_back(static_cast<char>(0x80 | (c & 0x3F))); }
        else { text.push_back(static_cast<char>(0xF0 | ((c >> 18) & 7))); text.push_back(static_cast<char>(0x80 | ((c >> 12) & 0x3F))); text.push_back(static_cast<char>(0x80 | ((c >> 6) & 0x3F))); text.push_back(static_cast<char>(0x80 | (c & 0x3F))); }
        if (!writeWideText(stream, text)) return false;
        ret32(cpu, cpu.r[0] == static_cast<uint32_t>(text.size()) ? c : UINT32_MAX);
        return true;
    }
    if (sym == "_fputws") {
        const uint32_t ws = a.next(), stream = a.next();
        const std::string text = utf8OfWide(memory, ws);
        if (!writeWideText(stream, text)) return false;
        ret32(cpu, static_cast<int32_t>(cpu.r[0]) == static_cast<int32_t>(text.size()) || text.empty()
                       ? 0u : UINT32_MAX);
        return true;
    }
    // fgetwc(stream) and getwc(stream): one character, its UTF-8 bytes read
    // through fgetc, or WEOF at the end. A game may read its level files a
    // character at a time this way.
    if (sym == "_fgetwc" || sym == "_getwc") {
        const uint32_t stream = a.next();
        uint32_t cp = 0;
        int need = 0;
        for (;;) {
            cpu.r[0] = stream;
            if (!call("_fgetc", interpreter, objc, err)) return false;
            const int32_t c = static_cast<int32_t>(cpu.r[0]);
            if (c < 0) {
                ret32(cpu, need ? cp : UINT32_MAX);  // WEOF, or what was begun
                return true;
            }
            const uint8_t b = static_cast<uint8_t>(c);
            if (need && (b >> 6) == 2) {
                cp = (cp << 6) | (b & 0x3F);
                if (--need) continue;
            } else if (b < 0x80) {
                cp = b;
            } else if ((b >> 5) == 6) {
                cp = b & 0x1F; need = 1; continue;
            } else if ((b >> 4) == 14) {
                cp = b & 0x0F; need = 2; continue;
            } else if ((b >> 3) == 30) {
                cp = b & 0x07; need = 3; continue;
            } else {
                cp = b;
            }
            ret32(cpu, cp);
            return true;
        }
    }
    // fgetws(buf, n, stream): bytes through fgetc, decoded as they come, until
    // a newline (kept), n - 1 characters, or the end. Null at the end with
    // nothing read, as fgets.
    if (sym == "_fgetws") {
        const uint32_t ws = a.next(), n = a.next(), stream = a.next();
        if (!n || !range(ws, 4ull * n)) { ret32(cpu, 0); return true; }
        uint32_t count = 0, cp = 0;
        int need = 0;
        bool ended = false;
        while (count + 1 < n) {
            cpu.r[0] = stream;
            if (!call("_fgetc", interpreter, objc, err)) return false;
            const int32_t c = static_cast<int32_t>(cpu.r[0]);
            if (c < 0) {
                ended = true;
                break;
            }
            const uint8_t b = static_cast<uint8_t>(c);
            if (need && (b >> 6) == 2) {
                cp = (cp << 6) | (b & 0x3F);
                if (--need) continue;
            } else if (b < 0x80) {
                cp = b;
            } else if ((b >> 5) == 6) {
                cp = b & 0x1F; need = 1; continue;
            } else if ((b >> 4) == 14) {
                cp = b & 0x0F; need = 2; continue;
            } else if ((b >> 3) == 30) {
                cp = b & 0x07; need = 3; continue;
            } else {
                cp = b;
                need = 0;
            }
            memory.write<uint32_t>(ws + 4 * count++, cp);
            if (cp == '\n') break;
        }
        if (!count && ended) { ret32(cpu, 0); return true; }
        memory.write<uint32_t>(ws + 4 * count, 0);
        ret32(cpu, ws);
        return true;
    }
    // swscanf(input, format, ...): both narrowed to UTF-8 and handed to
    // sscanf, whose arguments are in the same registers and stack slots.
    if (sym == "_swscanf") {
        const std::string in = utf8OfWide(memory, cpu.r[0]), fmt = utf8OfWide(memory, cpu.r[1], 4096);
        const uint32_t b1 = heap_.alloc(static_cast<uint32_t>(in.size()) + 1);
        const uint32_t b2 = heap_.alloc(static_cast<uint32_t>(fmt.size()) + 1);
        if (!b1 || !b2) {
            if (b1) heap_.free(b1);
            if (b2) heap_.free(b2);
            return failWith(ENOMEM, UINT32_MAX);
        }
        memcpy(memory.host(b1), in.c_str(), in.size() + 1);
        memcpy(memory.host(b2), fmt.c_str(), fmt.size() + 1);
        cpu.r[0] = b1;
        cpu.r[1] = b2;
        const bool ok = call("_sscanf", interpreter, objc, err);
        heap_.free(b1);
        heap_.free(b2);
        return ok;
    }
    if (sym == "_hstrerror") {
        const int e = static_cast<int>(a.next());
        const char* t = ::hstrerror(e);
        ret32(cpu, textCell("hstrerror " + std::to_string(e), t ? t : "Unknown resolver error"));
        return true;
    }
    // <aio.h>, done at once: the request is carried out when it is made, so
    // aio_error answers its outcome rather than EINPROGRESS and aio_suspend
    // has nothing to wait for. An armv7 aiocb is fildes, a 64-bit offset at 4
    // (four-aligned, as the ABI aligns it), buf at 12 and nbytes at 16.
    if (sym == "_aio_read" || sym == "_aio_write") {
        const uint32_t cb = a.next();
        if (!range(cb, 48)) return failWith(EINVAL, UINT32_MAX);
        const int fd = static_cast<int>(memory.read<uint32_t>(cb));
        const uint64_t off = memory.read<uint32_t>(cb + 4) |
                             static_cast<uint64_t>(memory.read<uint32_t>(cb + 8)) << 32;
        const uint32_t buf = memory.read<uint32_t>(cb + 12), len = memory.read<uint32_t>(cb + 16);
        long done = -1;
        int why = EFAULT;
        if (range(buf, len)) {
            done = sym == "_aio_read" ? pread(fd, memory.host(buf), len, static_cast<off_t>(off))
                                      : pwrite(fd, memory.host(buf), len, static_cast<off_t>(off));
            why = done < 0 ? errno : 0;
        }
        aio_results_[cb] = {static_cast<int32_t>(done), why};
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_aio_error") {
        auto it = aio_results_.find(a.next());
        ret32(cpu, it == aio_results_.end() ? static_cast<uint32_t>(EINVAL)
                                            : static_cast<uint32_t>(it->second.second));
        return true;
    }
    if (sym == "_aio_return") {
        auto it = aio_results_.find(a.next());
        if (it == aio_results_.end()) return failWith(EINVAL, UINT32_MAX);
        const int32_t done = it->second.first;
        aio_results_.erase(it);
        ret32(cpu, static_cast<uint32_t>(done));
        return true;
    }
    if (sym == "_aio_suspend") {
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_aio_cancel") {
        ret32(cpu, 1);  // AIO_ALLDONE: there is never anything still going
        return true;
    }
    // glob and globfree over Darwin's 32-bit glob_t: the count, the match
    // count, the offset, the flags and the path vector, then six function
    // pointers this leaves alone -- GLOB_ALTDIRFUNC's, which would be the
    // guest's own directory walk, is not honoured: the walk is this side's,
    // over the device's volume's listing.
    if (sym == "_glob") {
        const std::string pattern = gstr(a.next());
        const int flags = static_cast<int>(a.next());
        a.next();  // errfunc
        const uint32_t g = a.next();
        if (!range(g, 44)) return bail("glob");
        glob_t host;
        memset(&host, 0, sizeof host);
        // Through streams over the device's volume's listing (hfsGlobOpen):
        // the names decomposed and, under GLOB_NOSORT, in the catalog's
        // order, as glob on the device read them (os.dir.glob:NOSORT, where
        // the host's own order came through).
        host.gl_opendir = hfsGlobOpen;
        host.gl_readdir = hfsGlobRead;
        host.gl_closedir = hfsGlobClose;
        host.gl_lstat = hfsGlobLstat;
        host.gl_stat = hfsGlobStat;
        const int r = ::glob(pattern.c_str(),
                             (flags & ~(GLOB_APPEND | GLOB_DOOFFS | GLOB_ALTDIRFUNC)) | GLOB_ALTDIRFUNC,
                             nullptr, &host);
        std::vector<uint32_t> paths;
        const uint32_t offs = (flags & GLOB_DOOFFS) ? memory.read<uint32_t>(g + 8) : 0;
        if (flags & GLOB_APPEND) {
            const uint32_t old = memory.read<uint32_t>(g + 16), count = memory.read<uint32_t>(g);
            for (uint32_t i = 0; old && i < count; ++i)
                paths.push_back(memory.read<uint32_t>(old + 4 * (offs + i)));
            if (old) heap_.free(old);
        }
        for (size_t i = 0; i < host.gl_pathc; ++i) {
            const size_t len = strlen(host.gl_pathv[i]) + 1;
            const uint32_t at = heap_.alloc(static_cast<uint32_t>(len));
            if (at) memcpy(memory.host(at), host.gl_pathv[i], len);
            paths.push_back(at);
        }
        const uint32_t vec = heap_.alloc(4 * (offs + static_cast<uint32_t>(paths.size()) + 1));
        if (vec) {
            for (uint32_t i = 0; i < offs; ++i) memory.write<uint32_t>(vec + 4 * i, 0);
            for (size_t i = 0; i < paths.size(); ++i)
                memory.write<uint32_t>(vec + 4 * (offs + static_cast<uint32_t>(i)), paths[i]);
            memory.write<uint32_t>(vec + 4 * (offs + static_cast<uint32_t>(paths.size())), 0);
        }
        memory.write<uint32_t>(g, static_cast<uint32_t>(paths.size()));
        memory.write<uint32_t>(g + 4, static_cast<uint32_t>(host.gl_matchc));
        memory.write<uint32_t>(g + 8, offs);
        memory.write<uint32_t>(g + 12, static_cast<uint32_t>(flags));
        memory.write<uint32_t>(g + 16, vec);
        globfree(&host);
        ret32(cpu, static_cast<uint32_t>(r));
        return true;
    }
    if (sym == "_globfree") {
        const uint32_t g = a.next();
        if (!range(g, 44)) return true;
        const uint32_t vec = memory.read<uint32_t>(g + 16), count = memory.read<uint32_t>(g);
        const uint32_t offs = memory.read<uint32_t>(g + 8);
        for (uint32_t i = 0; vec && i < count; ++i)
            if (const uint32_t p = memory.read<uint32_t>(vec + 4 * (offs + i))) heap_.free(p);
        if (vec) heap_.free(vec);
        memory.write<uint32_t>(g, 0);
        memory.write<uint32_t>(g + 16, 0);
        return true;
    }
    // scandir: the entries the guest's select keeps, sorted by its compar,
    // each a struct dirent of its own and the list one array -- all of it out
    // of malloc's heap, because the guest frees every one.
    if (sym == "_alphasort") {
        // Two struct dirent**, compared by name, which starts at 21.
        const uint32_t x = a.next(), y = a.next();
        const uint32_t dx = range(x, 4) ? memory.read<uint32_t>(x) : 0;
        const uint32_t dy = range(y, 4) ? memory.read<uint32_t>(y) : 0;
        ret32(cpu, static_cast<uint32_t>(strcmp(guestText(memory, dx + 21, 1024).c_str(),
                                                 guestText(memory, dy + 21, 1024).c_str())));
        return true;
    }
    if (sym == "_scandir") {
        std::string dir = gstr(a.next());
        const uint32_t out = a.next(), select = a.next(), compar = a.next();
        // The directory opendir opens; see guestSystemPath.
        if (std::string sys; guestSystemPath(dir, &sys)) dir = sys;
        DIR* d = ::opendir(dir.c_str());
        if (!d) return failWith(errno, UINT32_MAX);
        // readdir's entries, in readdir's order and under its names: the
        // device's volume's (hfsListing).
        const std::vector<HfsDirEntry> listing = hfsListing(d);
        ::closedir(d);
        constexpr uint32_t kEntry = 1048;
        std::vector<uint32_t> kept;
        for (const HfsDirEntry& e : listing) {
            const uint32_t at = heap_.alloc(kEntry);
            if (!at) break;
            uint8_t* o = memory.host(at);
            memset(o, 0, kEntry);
            const size_t namlen = std::min<size_t>(e.name.size(), 1023);
            memory.write<uint64_t>(at, e.ino);
            memory.write<uint64_t>(at + 8, e.seekoff);
            memory.write<uint16_t>(at + 16, hfsReclen(e.name));
            memory.write<uint16_t>(at + 18, static_cast<uint16_t>(namlen));
            memory.write<uint8_t>(at + 20, e.type);
            memory.writeBytes(at + 21, e.name.data(), namlen);
            uint64_t keep_it = 1;
            std::string why;
            if (select && !objc.callGuestPointer(select, {at}, {}, &keep_it, &why)) {
                if (err) *err = "scandir's select: " + why;
                return false;
            }
            if (static_cast<uint32_t>(keep_it)) kept.push_back(at);
            else heap_.free(at);
        }
        const uint32_t list = heap_.alloc(4 * static_cast<uint32_t>(kept.size() + 1));
        if (!list) return failWith(ENOMEM, UINT32_MAX);
        for (size_t i = 0; i < kept.size(); ++i)
            memory.write<uint32_t>(list + 4 * static_cast<uint32_t>(i), kept[i]);
        // The sort, with the guest's own comparison when it gave one other
        // than alphasort, which is answered here by name. None without a
        // comparison: libc's scandir sorts only when it is given one, and
        // the list is readdir's order (os.dir.scandir:NULL, where this
        // sorted by name and put "-y" before ".").
        const bool by_name = compar == interpreter.loaderRef().trapForSymbol("_alphasort");
        std::string sort_err;
        if (compar) std::stable_sort(kept.begin(), kept.end(), [&](uint32_t x, uint32_t y) {
            if (by_name)
                return strcmp(reinterpret_cast<const char*>(memory.host(x + 21)),
                              reinterpret_cast<const char*>(memory.host(y + 21))) < 0;
            memory.write<uint32_t>(list, x);
            memory.write<uint32_t>(list + 4, y);
            uint64_t r = 0;
            if (!objc.callGuestPointer(compar, {list, list + 4}, {}, &r, &sort_err)) return false;
            return static_cast<int32_t>(r) < 0;
        });
        for (size_t i = 0; i < kept.size(); ++i)
            memory.write<uint32_t>(list + 4 * static_cast<uint32_t>(i), kept[i]);
        if (range(out, 4)) memory.write<uint32_t>(out, list);
        ret32(cpu, static_cast<uint32_t>(kept.size()));
        return true;
    }
    // The last and all-but-last components, BSD's way: trailing slashes are
    // not a component, the empty path and a null one are ".", and "/" is its
    // own of both. Into storage of the function's own, which the next call
    // overwrites, as the real ones' is.
    if (sym == "_basename" || sym == "_dirname") {
        const uint32_t p = a.next();
        std::string path = p ? gstr(p) : std::string();
        char in[PATH_MAX], out[PATH_MAX];
        snprintf(in, sizeof in, "%s", path.c_str());
        const char* got = sym == "_basename" ? ::basename_r(in, out) : ::dirname_r(in, out);
        if (!got) return failWith(errno, 0);
        uint32_t& cell = sym == "_basename" ? basename_cell_ : dirname_cell_;
        if (!cell) cell = heap_.alloc(PATH_MAX);
        if (!cell) return failWith(ENOMEM, 0);
        const size_t n = std::min<size_t>(strlen(got), PATH_MAX - 1);
        memory.writeBytes(cell, got, n);
        memory.write<uint8_t>(cell + static_cast<uint32_t>(n), 0);
        ret32(cpu, cell);
        return true;
    }
    if (sym == "_strnlen") {
        const uint32_t s = a.next(), max = a.next();
        uint32_t n = 0;
        if (s) {
            const uint64_t space = std::min<uint64_t>(room(s), max);
            while (n < space && memory.read<uint8_t>(s + n)) ++n;
        }
        ret32(cpu, n);
        return true;
    }
    // The zone the next localtime converts into: the guest's TZ, read again
    // -- which is the guest's own environment's, never the process's (see
    // libc_bridge/guest_time.mm) -- and tzname, timezone and daylight
    // written from it.
    if (sym == "_tzset") {
        writeZoneCells();
        ret32(cpu, 0);
        return true;
    }
    // The mask is kept as the guest's rather than set on the process, which
    // is the launcher's: a guest that clears it for one file must not leave
    // every file the launcher writes afterwards world-writable.
    if (sym == "_umask") {
        const uint32_t was = guest_umask_;
        guest_umask_ = a.next() & 0777;
        ret32(cpu, was);
        return true;
    }
    // (path, resolved): the canonical path, into the caller's PATH_MAX bytes
    // or, given none, into a buffer the caller frees.
    //
    // Canonical as the guest sees its own files. The host's realpath follows
    // the short link the guest's home is (/var/tmp/i32-xxxx/h) to where it really
    // lies: the launcher's container, under /Users/<the person>/Library/
    // Developer/CoreSimulator/..., which names the Mac's account and runs to
    // two hundred characters before the guest's own part of it begins. Office's
    // Win32 layer canonicalises every path it opens this way and checks the
    // answer against MAX_PATH; a file cache and a runtime cache both come back
    // "invalid location", and the launch ends in an error dialog and exit(0).
    // So the answer is said back the way the guest asked: through the link of
    // its home it went by, and a path answered from the simulator's iOS root
    // without that root.
    if (sym == "_realpath" || sym == "_realpath$DARWIN_EXTSN") {
        std::string path = gstr(a.next());
        const uint32_t resolved = a.next();
        std::string root;
        if (std::string sys; guestSystemPath(path, &sys)) {
            root = sys.substr(0, sys.size() - path.size());
            path = sys;
        }
        char out[PATH_MAX];
        if (!::realpath(path.c_str(), out)) return failWith(errno, 0);
        std::string seen = out;
        if (!root.empty() && seen.size() > root.size() && seen.compare(0, root.size(), root) == 0 &&
            seen[root.size()] == '/') {
            seen.erase(0, root.size());
        } else {
            seen = objc.guestViewOfRealPath(seen);
        }
        const uint32_t at = resolved ? resolved : heap_.alloc(PATH_MAX);
        if (!at) return failWith(ENOMEM, 0);
        if (!range(at, PATH_MAX)) return bail(sym.c_str());
        const size_t n = std::min<size_t>(seen.size(), PATH_MAX - 1);
        memory.writeBytes(at, seen.data(), n);
        memory.write<uint8_t>(at + static_cast<uint32_t>(n), 0);
        ret32(cpu, at);
        return true;
    }
    // The few numbers an app of this era reaches the kernel by directly. The
    // one asked most is ptrace's PT_DENY_ATTACH, which is a request not to be
    // debugged and is granted by doing nothing; the rest are questions with
    // ordinary answers. Anything else is ENOSYS, said once per number.
    if (sym == "_syscall") {
        const uint32_t number = a.next();
        constexpr uint32_t kSysGetpid = 20, kSysPtrace = 26, kSysGetuid = 24,
                           kSysGeteuid = 25, kSysGetppid = 39, kSysGetgid = 47,
                           kSysGetegid = 43, kSysThreadSelfid = 372;
        switch (number) {
            case kSysPtrace: ret32(cpu, 0); return true;
            case kSysGetpid: ret32(cpu, static_cast<uint32_t>(getpid())); return true;
            case kSysGetppid: ret32(cpu, 1); return true;
            case kSysGetuid: case kSysGeteuid: case kSysGetgid: case kSysGetegid:
                ret32(cpu, 501);
                return true;
            case kSysThreadSelfid:
                ret32(cpu, objc.machThreadSelf());
                cpu.r[1] = 0;
                return true;
            default: break;
        }
        static std::set<uint32_t> said;
        if (said.size() < 16 && said.insert(number).second)
            NSLog(@"ios32: syscall(%u) is not one answered here; ENOSYS", number);
        return fail(ENOSYS);
    }
    // The C locale's numeric and monetary conventions, which is every locale
    // a guest's setlocale reaches here. struct lconv at this width: ten
    // pointers, then fourteen chars, CHAR_MAX where the C locale says "not
    // available".
    if (sym == "_localeconv") {
        constexpr uint32_t kLconvSize = 10 * 4 + 14;
        if (!lconv_cell_) {
            lconv_cell_ = heap_.alloc(kLconvSize + 8);
            if (!lconv_cell_) return failWith(ENOMEM, 0);
            const uint32_t dot = lconv_cell_ + kLconvSize + 2, empty = dot + 2;
            memory.writeBytes(dot, ".", 2);
            memory.write<uint8_t>(empty, 0);
            memory.write<uint32_t>(lconv_cell_, dot);  // decimal_point
            for (uint32_t i = 1; i < 10; ++i) memory.write<uint32_t>(lconv_cell_ + i * 4, empty);
            for (uint32_t i = 0; i < 14; ++i) memory.write<uint8_t>(lconv_cell_ + 40 + i, 127);
        }
        ret32(cpu, lconv_cell_);
        return true;
    }
    // The Wi-Fi network's name and the interfaces that have one. An app on
    // iOS 12 and later is told nothing without an entitlement it cannot have
    // had, and NULL is the answer it gets: what these apps did with it then is
    // what they do when the phone is on cellular.
    if (sym == "_CNCopyCurrentNetworkInfo" || sym == "_CNCopySupportedInterfaces") {
        ret32(cpu, 0);
        return true;
    }
    // The Mach-O byte-order helpers, which swap a structure in place. Every
    // field of these is a 32-bit word apart from the names, which are bytes;
    // the target order is not read because the real ones do not either -- a
    // call to one of these already means "swap".
    if (sym.compare(0, 6, "_swap_") == 0) {
        const uint32_t p = a.next();
        auto words = [&](uint32_t at, uint32_t n) {
            if (!range(at, n * 4)) return false;
            for (uint32_t i = 0; i < n; ++i)
                memory.write<uint32_t>(at + i * 4, __builtin_bswap32(memory.read<uint32_t>(at + i * 4)));
            return true;
        };
        bool ok = true;
        if (sym == "_swap_mach_header") ok = words(p, 7);
        else if (sym == "_swap_load_command") ok = words(p, 2);
        else if (sym == "_swap_fat_header") ok = words(p, 2);
        else if (sym == "_swap_fat_arch") {
            const uint32_t n = a.next();
            for (uint32_t i = 0; ok && i < n; ++i) ok = words(p + i * 20, 5);
        } else if (sym == "_swap_segment_command") {
            // cmd, cmdsize, then a sixteen-byte name, then eight words.
            ok = words(p, 2) && words(p + 24, 8);
        } else if (sym == "_swap_section") {
            // Two sixteen-byte names, then nine words, per section.
            const uint32_t n = a.next();
            for (uint32_t i = 0; ok && i < n; ++i) ok = words(p + i * 68 + 32, 9);
        } else {
            ok = false;
        }
        if (!ok) return bail(sym.c_str());
        ret32(cpu, 0);
        return true;
    }
    // (path, attrlist, buffer, size, options), and the same with a descriptor
    // first. The host is asked the same question and its answer re-laid at
    // this width: the attribute list is the same twenty-four bytes on both,
    // but the buffer is not -- a timespec is sixteen bytes over there and
    // eight here, and every field after one moves. So each requested
    // attribute is read at its host size and written at the guest's, in the
    // order the kernel packs them (common, volume, directory, file), with the
    // variable parts -- names, paths -- after the fixed ones, each reference
    // pointing at its own copy. An attribute not in the table below is
    // refused with EINVAL rather than guessed at; fork attributes are all of
    // them.
    if (sym == "_getattrlist" || sym == "_fgetattrlist") {
        std::string path;
        int fd = -1;
        if (sym == "_getattrlist") {
            path = gstr(a.next());
            if (std::string sys; guestSystemPath(path, &sys)) path = sys;
        } else {
            fd = static_cast<int32_t>(a.next());
            if (!guestOwnsFd(fd)) return fail(EBADF);
        }
        const uint32_t list = a.next(), buf = a.next(), size = a.next(), options = a.next();
        if (!range(list, sizeof(struct attrlist))) return bail(sym.c_str());
        struct attrlist al;
        memcpy(&al, memory.host(list), sizeof al);
        enum Kind : uint8_t { W4, W8, W16, W32, W40, Time, Ref };
        struct Attr { uint32_t bit; Kind kind; };
        static const Attr kCommon[] = {
            {ATTR_CMN_NAME, Ref}, {ATTR_CMN_DEVID, W4}, {ATTR_CMN_FSID, W8},
            {ATTR_CMN_OBJTYPE, W4}, {ATTR_CMN_OBJTAG, W4}, {ATTR_CMN_OBJID, W8},
            {ATTR_CMN_OBJPERMANENTID, W8}, {ATTR_CMN_PAROBJID, W8}, {ATTR_CMN_SCRIPT, W4},
            {ATTR_CMN_CRTIME, Time}, {ATTR_CMN_MODTIME, Time}, {ATTR_CMN_CHGTIME, Time},
            {ATTR_CMN_ACCTIME, Time}, {ATTR_CMN_BKUPTIME, Time}, {ATTR_CMN_FNDRINFO, W32},
            {ATTR_CMN_OWNERID, W4}, {ATTR_CMN_GRPID, W4}, {ATTR_CMN_ACCESSMASK, W4},
            {ATTR_CMN_FLAGS, W4}, {ATTR_CMN_GEN_COUNT, W4}, {ATTR_CMN_DOCUMENT_ID, W4},
            {ATTR_CMN_USERACCESS, W4}, {ATTR_CMN_UUID, W16}, {ATTR_CMN_GRPUUID, W16},
            {ATTR_CMN_FILEID, W8}, {ATTR_CMN_PARENTID, W8}, {ATTR_CMN_FULLPATH, Ref},
            {ATTR_CMN_ADDEDTIME, Time}, {ATTR_CMN_ERROR, W4},
            {ATTR_CMN_DATA_PROTECT_FLAGS, W4},
        };
        static const Attr kVolume[] = {
            {ATTR_VOL_FSTYPE, W4}, {ATTR_VOL_SIGNATURE, W4}, {ATTR_VOL_SIZE, W8},
            {ATTR_VOL_SPACEFREE, W8}, {ATTR_VOL_SPACEAVAIL, W8},
            {ATTR_VOL_MINALLOCATION, W8}, {ATTR_VOL_ALLOCATIONCLUMP, W8},
            {ATTR_VOL_IOBLOCKSIZE, W4}, {ATTR_VOL_OBJCOUNT, W4}, {ATTR_VOL_FILECOUNT, W4},
            {ATTR_VOL_DIRCOUNT, W4}, {ATTR_VOL_MAXOBJCOUNT, W4}, {ATTR_VOL_MOUNTPOINT, Ref},
            {ATTR_VOL_NAME, Ref}, {ATTR_VOL_MOUNTFLAGS, W4}, {ATTR_VOL_MOUNTEDDEVICE, Ref},
            {ATTR_VOL_ENCODINGSUSED, W8}, {ATTR_VOL_CAPABILITIES, W32}, {ATTR_VOL_UUID, W16},
            {ATTR_VOL_ATTRIBUTES, W40},
        };
        static const Attr kDirectory[] = {
            {ATTR_DIR_LINKCOUNT, W4}, {ATTR_DIR_ENTRYCOUNT, W4}, {ATTR_DIR_MOUNTSTATUS, W4},
            {ATTR_DIR_ALLOCSIZE, W8}, {ATTR_DIR_IOBLOCKSIZE, W4}, {ATTR_DIR_DATALENGTH, W8},
        };
        static const Attr kFile[] = {
            {ATTR_FILE_LINKCOUNT, W4}, {ATTR_FILE_TOTALSIZE, W8}, {ATTR_FILE_ALLOCSIZE, W8},
            {ATTR_FILE_IOBLOCKSIZE, W4}, {ATTR_FILE_CLUMPSIZE, W4}, {ATTR_FILE_DEVTYPE, W4},
            {ATTR_FILE_FILETYPE, W4}, {ATTR_FILE_FORKCOUNT, W4}, {ATTR_FILE_DATALENGTH, W8},
            {ATTR_FILE_DATAALLOCSIZE, W8}, {ATTR_FILE_RSRCLENGTH, W8},
            {ATTR_FILE_RSRCALLOCSIZE, W8},
        };
        struct Group { uint32_t asked; const Attr* attrs; size_t n; };
        const uint32_t common = al.commonattr & ~ATTR_CMN_RETURNED_ATTRS;
        const uint32_t volume = al.volattr & ~ATTR_VOL_INFO;
        Group groups[] = {
            {common, kCommon, std::size(kCommon)},
            {volume, kVolume, std::size(kVolume)},
            {al.dirattr, kDirectory, std::size(kDirectory)},
            {al.fileattr, kFile, std::size(kFile)},
        };
        for (const Group& g : groups) {
            uint32_t known = 0;
            for (size_t i = 0; i < g.n; ++i) known |= g.attrs[i].bit;
            if (g.asked & ~known) return fail(EINVAL);
        }
        if (al.forkattr) return fail(EINVAL);
        std::vector<uint8_t> host(std::max<size_t>(size, 64) * 2 + 4096);
        const int got = fd >= 0 ? ::fgetattrlist(fd, &al, host.data(), host.size(), options)
                                : ::getattrlist(path.c_str(), &al, host.data(), host.size(),
                                                options);
        if (got != 0) return fail(errno);
        // Asked with ATTR_CMN_RETURNED_ATTRS, the kernel packs only what it
        // returned unless told to pack the rest as well, and it says which in
        // the set it puts first. The guest's kernel would have packed the
        // same ones, so those are the ones re-laid.
        const bool returned = al.commonattr & ATTR_CMN_RETURNED_ATTRS;
        if (returned && !(options & FSOPT_PACK_INVAL_ATTRS)) {
            attribute_set_t set;
            memcpy(&set, host.data() + 4, sizeof set);
            groups[0].asked &= set.commonattr;
            groups[1].asked &= set.volattr;
            groups[2].asked &= set.dirattr;
            groups[3].asked &= set.fileattr;
        }
        auto guestSize = [](Kind k) -> uint32_t {
            switch (k) {
                case W4: return 4; case W8: return 8; case W16: return 16;
                case W32: return 32; case W40: return 40; case Time: return 8;
                case Ref: return 8;
            }
            return 0;
        };
        auto hostSize = [](Kind k) -> size_t {
            return k == Time ? sizeof(struct timespec) : k == Ref ? sizeof(attrreference_t)
                   : k == W4 ? 4 : k == W8 ? 8 : k == W16 ? 16 : k == W32 ? 32 : 40;
        };
        // The fixed part's size at this width, so that the variable part can
        // follow it.
        uint32_t fixed = 4;
        if (returned) fixed += sizeof(attribute_set_t);
        for (const Group& g : groups)
            for (size_t i = 0; i < g.n; ++i)
                if (g.asked & g.attrs[i].bit) fixed += guestSize(g.attrs[i].kind);
        std::vector<uint8_t> out(fixed, 0);
        size_t hp = 4;
        uint32_t gp = 4;
        if (returned) {
            memcpy(out.data() + gp, host.data() + hp, sizeof(attribute_set_t));
            hp += sizeof(attribute_set_t);
            gp += sizeof(attribute_set_t);
        }
        for (const Group& g : groups) {
            for (size_t i = 0; i < g.n; ++i) {
                const Attr& at = g.attrs[i];
                if (!(g.asked & at.bit)) continue;
                const uint8_t* h = host.data() + hp;
                if (at.kind == Time) {
                    struct timespec ts;
                    memcpy(&ts, h, sizeof ts);
                    const uint32_t w[2] = {static_cast<uint32_t>(ts.tv_sec),
                                           static_cast<uint32_t>(ts.tv_nsec)};
                    memcpy(out.data() + gp, w, 8);
                } else if (at.kind == Ref) {
                    attrreference_t ref;
                    memcpy(&ref, h, sizeof ref);
                    const uint8_t* data = h + ref.attr_dataoffset;
                    const uint32_t len = ref.attr_length;
                    const uint32_t where = static_cast<uint32_t>(out.size());
                    out.insert(out.end(), data, data + len);
                    out.resize((out.size() + 3) & ~size_t(3), 0);
                    const int32_t off = static_cast<int32_t>(where - gp);
                    memcpy(out.data() + gp, &off, 4);
                    memcpy(out.data() + gp + 4, &len, 4);
                } else {
                    memcpy(out.data() + gp, h, guestSize(at.kind));
                }
                hp += hostSize(at.kind);
                gp += guestSize(at.kind);
            }
        }
        // As much as the caller's buffer holds, with the length the whole
        // answer needed -- which is how the real one says it did not fit.
        const uint32_t total = static_cast<uint32_t>(out.size());
        memcpy(out.data(), &total, 4);
        const uint32_t n = std::min(total, size);
        if (n && !range(buf, n)) return bail(sym.c_str());
        memory.writeBytes(buf, out.data(), n);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 319

    // ---- the C++ libraries' small out-of-line helpers
    case 319: {
    // A standard exception, thrown the way the guest's own `throw
    // std::out_of_range("vector")` throws one: room from the allocator the
    // throw uses, the class's constructor, and __cxa_throw with the class's
    // type_info and destructor.
    auto throwStd = [&](const char* ctor, const char* tinfo, const char* dtor,
                        const char* message) -> bool {
        const uint32_t base = heap_.alloc(kCxaPrefixSize + 8);
        if (!base) {
            if (err) *err = "no room in the guest heap for a C++ exception";
            return false;
        }
        memset(memory.host(base), 0, kCxaPrefixSize + 8);
        const uint32_t obj = base + kCxaPrefixSize;
        uint32_t text = 0;
        if (message) {
            const uint32_t n = static_cast<uint32_t>(strlen(message)) + 1;
            text = heap_.alloc(n);
            if (text) memory.writeBytes(text, message, n);
        }
        cpu.r[0] = obj;
        cpu.r[1] = text;
        if (!call(ctor, interpreter, objc, err)) return false;
        if (text) heap_.free(text);
        cpu.r[0] = obj;
        cpu.r[1] = objc.cxxRuntimeSymbol(tinfo);
        cpu.r[2] = interpreter.loaderRef().trapForSymbol(dtor);
        return call("___cxa_throw", interpreter, objc, err);
    };
    if (sym == "__ZNKSt3__120__vector_base_commonILb1EE20__throw_out_of_rangeEv" ||
        sym == "__ZNKSt3__121__basic_string_commonILb1EE20__throw_out_of_rangeEv") {
        return throwStd("__ZNSt12out_of_rangeC1EPKc", "__ZTISt12out_of_range",
                        "__ZNSt12out_of_rangeD1Ev",
                        sym.compare(0, 23, "__ZNKSt3__120__vector_b") == 0 ? "vector" : "basic_string");
    }
    if (sym == "__ZSt16__throw_bad_castv")
        return throwStd("__ZNSt8bad_castC1Ev", "__ZTISt8bad_cast", "__ZNSt8bad_castD1Ev", nullptr);

    // <chrono>. A time_point is a class of one 64-bit count, returned through
    // the caller's room in r0 like any composite wider than a word: steady
    // in nanoseconds of the monotonic clock, system in microseconds since
    // 1970, which is libc++'s system_clock.
    if (sym == "__ZNSt3__16chrono12steady_clock3nowEv" ||
        sym == "__ZNSt3__16chrono12system_clock3nowEv") {
        const uint32_t out = a.next();
        if (!range(out, 8)) return bail(sym.c_str());
        struct timespec ts {};
        const bool steady = sym == "__ZNSt3__16chrono12steady_clock3nowEv";
        clock_gettime(steady ? CLOCK_MONOTONIC : CLOCK_REALTIME, &ts);
        const int64_t v = steady ? static_cast<int64_t>(ts.tv_sec) * 1000000000ll + ts.tv_nsec
                                 : static_cast<int64_t>(ts.tv_sec) * 1000000ll + ts.tv_nsec / 1000;
        memory.write<uint64_t>(out, static_cast<uint64_t>(v));
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZNSt3__16chrono12system_clock9to_time_tERKNS0_10time_pointIS1_NS0_8durationIxNS_5ratioILx1ELx1000000EEEEEEE") {
        const uint32_t tp = a.next();
        if (!range(tp, 8)) return bail(sym.c_str());
        ret32(cpu, static_cast<uint32_t>(static_cast<int64_t>(memory.read<uint64_t>(tp)) / 1000000ll));
        return true;
    }
    if (sym == "__ZNSt3__16chrono12system_clock11from_time_tEl") {
        const uint32_t out = a.next();
        const int64_t t = static_cast<int32_t>(a.next());
        if (!range(out, 8)) return bail(sym.c_str());
        memory.write<uint64_t>(out, static_cast<uint64_t>(t * 1000000ll));
        ret32(cpu, out);
        return true;
    }
    // What std::thread's inlined constructor reaches out for: a
    // __thread_struct, which is one pointer to a record of its own, and the
    // thread-local slot the new thread files it under -- a static
    // __thread_specific_ptr, whose one member is a pthread key, and whose
    // destructor does what was put off to the thread's end (see ObjCBridge's
    // cxx_threads.mm).
    if (sym == "__ZNSt3__115__thread_structC1Ev" || sym == "__ZNSt3__115__thread_structC2Ev") {
        const uint32_t self = a.next();
        if (!range(self, 4)) return bail(sym.c_str());
        const uint32_t imp = heap_.alloc(16);
        if (imp) memset(memory.host(imp), 0, 16);
        memory.write<uint32_t>(self, imp);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt3__119__thread_local_dataEv") {
        if (!thread_local_data_) {
            thread_local_data_ = heap_.alloc(8);
            if (!thread_local_data_) {
                if (err) *err = "no room in the guest heap for std::thread's key";
                return false;
            }
            memory.write<uint32_t>(thread_local_data_, ++pthread_keys_);
            pthread_destructors_[pthread_keys_] = interpreter.loaderRef().trapForSymbol(
                "__ZNSt3__121__thread_specific_ptrINS_15__thread_structEE16__at_thread_exitEPv");
            memory.write<uint32_t>(thread_local_data_ + 4, 0);
        }
        ret32(cpu, thread_local_data_);
        return true;
    }
    // ~thread: the guest's own inlined test for joinable is ahead of this, and
    // a joinable thread there is std::terminate in both libraries. Nothing is
    // left for this side to free.
    if (sym == "__ZNSt3__16threadD1Ev" || sym == "__ZNSt3__16threadD2Ev") {
        ret32(cpu, a.next());
        return true;
    }
    if (sym == "__ZNSt3__16thread20hardware_concurrencyEv") {
        ret32(cpu, kGuestCpuCount);
        return true;
    }
    // this_thread::sleep_for: answered as a yield, the way usleep is here; a
    // guest thread is parked for the duration on the way in -- see
    // ObjCBridge::dispatch, which reads the nanoseconds out of the duration.
    if (sym == "__ZNSt3__111this_thread9sleep_forERKNS_6chrono8durationIxNS_5ratioILx1ELx1000000000EEEEE") {
        yield_ = true;
        return true;
    }
    // random_device: the kernel's own randomness, and nothing in the object
    // touched -- its one member is a descriptor whose layout moved between
    // releases, and the guest only ever reaches it through these.
    if (sym == "__ZNSt3__113random_deviceC1ERKNS_12basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEE" ||
        sym == "__ZNSt3__113random_deviceC2ERKNS_12basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEE" ||
        sym == "__ZNSt3__113random_deviceD1Ev" || sym == "__ZNSt3__113random_deviceD2Ev") {
        ret32(cpu, a.next());
        return true;
    }
    if (sym == "__ZNSt3__113random_deviceclEv") {
        ret32(cpu, ::arc4random());
        return true;
    }
    // to_string and to_wstring: a string built in the caller's room, in r0,
    // from the number after it, formatted as libc++ formats it.
    //
    // The wide name is twenty-two characters. It was compared over twenty-one
    // of them against all twenty-two, which no name equals, so every
    // to_wstring went unanswered with its arm written out below.
    // The lengths are taken from the names now.
    static constexpr char kToString[] = "__ZNSt3__19to_string";
    static constexpr char kToWstring[] = "__ZNSt3__110to_wstring";
    if (sym.compare(0, sizeof kToString - 1, kToString) == 0 ||
        sym.compare(0, sizeof kToWstring - 1, kToWstring) == 0) {
        const bool wide = sym.compare(0, sizeof kToWstring - 1, kToWstring) == 0;
        const char kind = sym.str().back();
        const uint32_t out = a.next();
        char text[64];
        switch (kind) {
            case 'i': snprintf(text, sizeof text, "%d", static_cast<int32_t>(a.next())); break;
            case 'l': snprintf(text, sizeof text, "%ld", static_cast<long>(static_cast<int32_t>(a.next()))); break;
            case 'j': snprintf(text, sizeof text, "%u", a.next()); break;
            case 'm': snprintf(text, sizeof text, "%lu", static_cast<unsigned long>(a.next())); break;
            case 'x': snprintf(text, sizeof text, "%lld", static_cast<long long>(a.next64())); break;
            case 'y': snprintf(text, sizeof text, "%llu", static_cast<unsigned long long>(a.next64())); break;
            case 'f': snprintf(text, sizeof text, "%f", static_cast<double>(a.nextf())); break;
            case 'd': case 'e': snprintf(text, sizeof text, "%f", a.nextd()); break;
            default:
                if (err) *err = "to_string of a type this does not know";
                return false;
        }
        bool ok;
        if (wide) {
            GuestLibcxxString<uint32_t> S(memory, heap_);
            S.initRaw(out);
            std::basic_string<uint32_t> w;
            for (const char* p = text; *p; ++p) w.push_back(static_cast<uint8_t>(*p));
            ok = S.write(out, w);
        } else {
            GuestLibcxxString<uint8_t> S(memory, heap_);
            S.initRaw(out);
            std::basic_string<uint8_t> n(reinterpret_cast<const uint8_t*>(text),
                                         reinterpret_cast<const uint8_t*>(text) + strlen(text));
            ok = S.write(out, n);
        }
        if (!ok) {
            if (err) *err = "no room in the guest heap for a std::string";
            return false;
        }
        ret32(cpu, out);
        return true;
    }
    // operator+(const char*, const string&), into the caller's room.
    if (sym == "__ZNSt3__1plIcNS_11char_traitsIcEENS_9allocatorIcEEEENS_12basic_stringIT_T0_T1_EEPKS6_RKS9_") {
        const uint32_t out = a.next(), lhs = a.next(), rhs = a.next();
        GuestLibcxxString<uint8_t> S(memory, heap_);
        auto joined = S.readTerminated(lhs) + S.whole(rhs);
        S.initRaw(out);
        if (!S.write(out, joined)) {
            if (err) *err = "no room in the guest heap for a std::string";
            return false;
        }
        ret32(cpu, out);
        return true;
    }
    // The std::sto* family: what strtol, strtoul, strtoll, strtoull, strtof
    // and strtod make of the string, the count of characters they took
    // through the second argument, the invalid_argument both libraries throw
    // when they took none, and the out_of_range they throw when the value
    // does not fit -- stoi's range is int's, narrower than strtol's long only
    // on a 64-bit host, which this is and the guest is not.
    {
        static const char kStr[] = "ERKNS_12basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEEPm";
        const char* const which[] = {"__ZNSt3__14stoi", "__ZNSt3__14stol", "__ZNSt3__15stoul",
                                     "__ZNSt3__15stoll", "__ZNSt3__16stoull", "__ZNSt3__14stof",
                                     "__ZNSt3__14stod"};
        int kind = -1;
        for (int i = 0; i < 7 && kind < 0; ++i) {
            const size_t n = strlen(which[i]);
            if (sym.compare(0, n, which[i]) == 0 && sym.compare(n, sizeof kStr - 1, kStr) == 0)
                kind = i;
        }
        if (kind >= 0) {
            static const char* const kName[] = {"stoi", "stol", "stoul", "stoll",
                                                "stoull", "stof", "stod"};
            const bool floating = kind >= 5;
            const uint32_t str = a.next(), idx = a.next();
            const int base = floating ? 10 : static_cast<int32_t>(a.next());
            GuestLibcxxString<uint8_t> S(memory, heap_);
            const auto w = S.whole(str);
            const std::string text(w.begin(), w.end());
            char* end = nullptr;
            errno = 0;
            double dv = 0;
            float fv = 0;
            long long lv = 0;
            unsigned long long uv = 0;
            if (kind == 5) fv = strtof(text.c_str(), &end);
            else if (kind == 6) dv = strtod(text.c_str(), &end);
            else if (kind == 2 || kind == 4) uv = strtoull(text.c_str(), &end, base);
            else lv = strtoll(text.c_str(), &end, base);
            const uint32_t used = static_cast<uint32_t>(end - text.c_str());
            const std::string what = std::string(kName[kind]) + ": no conversion";
            if (!used)
                return throwStd("__ZNSt16invalid_argumentC1EPKc", "__ZTISt16invalid_argument",
                                "__ZNSt16invalid_argumentD1Ev", what.c_str());
            // The guest's int, long and unsigned long are all thirty-two bits.
            const bool out = errno == ERANGE ||
                             ((kind == 0 || kind == 1) && (lv < INT32_MIN || lv > INT32_MAX)) ||
                             (kind == 2 && uv > UINT32_MAX && uv < 0xFFFFFFFF00000000ull);
            if (out) {
                const std::string range_what = std::string(kName[kind]) + ": out of range";
                return throwStd("__ZNSt12out_of_rangeC1EPKc", "__ZTISt12out_of_range",
                                "__ZNSt12out_of_rangeD1Ev", range_what.c_str());
            }
            if (idx && range(idx, 4)) memory.write<uint32_t>(idx, used);
            if (kind == 5) {
                uint32_t bits;
                memcpy(&bits, &fv, 4);
                ret32(cpu, bits);
            } else if (kind == 6) {
                uint64_t bits;
                memcpy(&bits, &dv, 8);
                ret64(cpu, bits);
            } else {
                const uint64_t v = (kind == 2 || kind == 4) ? uv : static_cast<uint64_t>(lv);
                ret32(cpu, static_cast<uint32_t>(v));
                if (kind == 3 || kind == 4) cpu.r[1] = static_cast<uint32_t>(v >> 32);
            }
            return true;
        }
    }

// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: the names that came later: bzip2, os_log, IOKit and IOSurface, MapKit's and GLKit's arithmetic, syslog and err.
    if (sym == "_clock_get_time") {
        // A mach_timespec_t, two 32-bit words: uptime for SYSTEM_CLOCK, the
        // calendar for CALENDAR_CLOCK.
        const uint32_t service = a.next(), out = a.next();
        struct timespec ts;
        clock_gettime((service & 0xFF) == 1 ? CLOCK_REALTIME : CLOCK_UPTIME_RAW, &ts);
        if (range(out, 8)) {
            memory.write<uint32_t>(out, static_cast<uint32_t>(ts.tv_sec));
            memory.write<int32_t>(out + 4, static_cast<int32_t>(ts.tv_nsec));
        }
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_clock_get_attributes") {
        // (service, flavor, attr, &count), as the kernel's clock_oldops
        // answers: both clocks tell the time to a microsecond, the calendar
        // has no alarm (a resolution of 0) and the system clock no other
        // attribute, and a count other than one is refused. A guest's
        // timing thread can ask once at start and stop there for want of it.
        const uint32_t service = a.next(), flavor = a.next(), attr = a.next(), count = a.next();
        if (!range(count, 4) || memory.read<uint32_t>(count) != 1 || !range(attr, 4)) {
            ret32(cpu, 5);  // KERN_FAILURE
            return true;
        }
        const bool calendar = (service & 0xFF) == 1;
        int32_t res;
        if (flavor == 1) {  // CLOCK_GET_TIME_RES
            res = 1000;
        } else if (calendar && flavor >= 3 && flavor <= 5) {  // CLOCK_ALARM_{CUR,MIN,MAX}RES
            res = 0;
        } else {
            ret32(cpu, 18);  // KERN_INVALID_VALUE
            return true;
        }
        memory.write<int32_t>(attr, res);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_thread_switch") {
        a.next();
        a.next();
        a.next();
        yield_ = true;
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_mach_error") {
        const std::string what = gstr(a.next());
        const int32_t kr = static_cast<int32_t>(a.next());
        NSLog(@"ios32: guest mach_error: %s %s (0x%x)", what.c_str(), mach_error_string(kr), kr);
        return true;
    }
    if (sym == "_openlog" || sym == "_closelog") {
        // The identity syslog's lines would carry; they go to this side's
        // log with the guest's prefix either way.
        if (sym == "_openlog") { a.next(); a.next(); a.next(); }
        return true;
    }
    if (sym == "_deflateBound") {
        // zlib's own answer for the stream the guest set up: the bound
        // depends on the wrapper, and on the window and the memory level,
        // where anything but the defaults can grow the data by an eighth
        // rather than a few bytes in a megabyte. A stream this side does not
        // know is answered as zlib answers one that is not initialised, with
        // the bound that holds for every setting.
        //
        // Found by the stream's `state` word, the eighth of a z_stream's
        // fourteen, as every other zlib call finds it: see ZStreams.
        const uint32_t g = a.next();
        const uint32_t n = a.next();
        constexpr uint32_t kStateAt = 28, kStreamSize = 56;
        const uint32_t id = g && range(g, kStreamSize) ? memory.read<uint32_t>(g + kStateAt) : 0;
        uLong bound = 0;
        {
            ZStreams& z = zStreams();
            std::lock_guard<std::mutex> lock(z.lock);
            auto it = id ? z.map.find(id) : z.map.end();
            bound = ::deflateBound(
                it != z.map.end() && it->second.deflating ? it->second.zs : nullptr, n);
        }
        ret32(cpu, bound > UINT32_MAX ? UINT32_MAX : static_cast<uint32_t>(bound));
        return true;
    }
    if (sym == "_dprintf") {
        const uint32_t fd = a.next();
        const std::string fmt = gstr(a.next());
        auto words = [&a] { return a.next(); };
        GuestFormat how;
        how.flushToZero = flushesToZero(cpu);
        const std::string text = formatGuest(memory, fmt, words, &how);
        if (how.failed) return failWith(EILSEQ, UINT32_MAX);
        const uint32_t buf = heap_.alloc(static_cast<uint32_t>(text.size()) + 1);
        if (!buf) return failWith(ENOMEM, UINT32_MAX);
        memory.writeBytes(buf, text.data(), text.size());
        cpu.r[0] = fd;
        cpu.r[1] = buf;
        cpu.r[2] = static_cast<uint32_t>(text.size());
        const bool ok = call("_write", interpreter, objc, err);
        heap_.free(buf);
        return ok;
    }
    if (sym == "_err" || sym == "_errx" || sym == "_warn" || sym == "_warnx") {
        // BSD's: the program, the message, and for err and warn errno's
        // string; err and errx then exit with the code they were given.
        const bool exits = sym == "_err" || sym == "_errx";
        const bool with_errno = sym == "_err" || sym == "_warn";
        const int saved = errno;
        const uint32_t code = exits ? a.next() : 0;
        const uint32_t fmt_at = a.next();
        auto words = [&a] { return a.next(); };
        GuestFormat how;
        how.flushToZero = flushesToZero(cpu);
        const std::string text = fmt_at ? formatGuest(memory, gstr(fmt_at), words, &how) : std::string();
        NSLog(@"ios32: guest %s: %s%s%s", sym.c_str() + 1, text.c_str(), with_errno ? ": " : "",
              with_errno ? strerror(saved) : "");
        if (!exits) return true;
        cpu.r[0] = code;
        return call("_exit", interpreter, objc, err);
    }
    if (sym == "_fsetxattr") {
        const uint32_t fd = a.next();
        const std::string name = gstr(a.next());
        const uint32_t value = a.next(), size = a.next(), position = a.next(), options = a.next();
        if (!ownFd(fd)) return failWith(EBADF, UINT32_MAX);
        if (size && !range(value, size)) return failWith(EFAULT, UINT32_MAX);
        if (::fsetxattr(static_cast<int>(fd), name.c_str(), size ? memory.host(value) : nullptr, size, position,
                        static_cast<int>(options)) != 0)
            return failWith(errno, UINT32_MAX);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_getdomainname") {
        // NIS's domain, which no phone has: the empty string.
        const uint32_t out = a.next(), len = a.next();
        if (len && range(out, 1)) memory.write<uint8_t>(out, 0);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_iswspace") {
        const uint32_t c = a.next();
        ret32(cpu, c < 0x80 ? (isspace(static_cast<int>(c)) ? 1u : 0u) : (::iswspace(static_cast<wint_t>(c)) ? 1u : 0u));
        return true;
    }
    if (sym == "_mkstemps") {
        const uint32_t tmpl = a.next();
        const int suffix = static_cast<int32_t>(a.next());
        const std::string t = gstr(tmpl);
        if (!range(tmpl, t.size() + 1)) return bail("mkstemps");
        const int fd = ::mkstemps(reinterpret_cast<char*>(memory.host(tmpl)), suffix);
        if (fd < 0) return failWith(errno, UINT32_MAX);
        fds_.insert(static_cast<uint32_t>(fd));
        ret32(cpu, static_cast<uint32_t>(fd));
        return true;
    }
    if (sym == "_readv") {
        // writev's other half, an entry at a time into the guest's buffers.
        const int fd = static_cast<int>(a.next());
        const uint32_t vec = a.next(), n = a.next();
        long total = 0;
        for (uint32_t i = 0; i < n && n < 4096; ++i) {
            const uint32_t at = vec + i * 8;
            if (!range(at, 8)) break;
            const uint32_t base = memory.read<uint32_t>(at), len = memory.read<uint32_t>(at + 4);
            if (!len) continue;
            if (!range(base, len)) break;
            const long got = ::read(fd, memory.host(base), len);
            if (got < 0) {
                if (!total) return failWith(errno, UINT32_MAX);
                break;
            }
            total += got;
            if (static_cast<uint32_t>(got) < len) break;
        }
        ret32(cpu, static_cast<uint32_t>(total));
        return true;
    }
    if (sym == "_semget" || sym == "_semctl") {
        // System V semaphores, which an app's sandbox does not allow.
        return failWith(ENOSYS, UINT32_MAX);
    }
    if (sym == "_seteuid") {
        const uint32_t uid = a.next();
        if (uid != 501 && uid != ::geteuid()) return failWith(EPERM, UINT32_MAX);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_setiopolicy_np") {
        a.next();
        a.next();
        a.next();
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_wcsncat") {
        const uint32_t dst = a.next(), src = a.next(), n = a.next();
        uint32_t end = dst;
        while (range(end, 4) && memory.read<uint32_t>(end)) end += 4;
        uint32_t i = 0;
        for (; i < n && range(src + 4 * i, 4) && range(end + 4 * i, 4); ++i) {
            const uint32_t c = memory.read<uint32_t>(src + 4 * i);
            if (!c) break;
            memory.write<uint32_t>(end + 4 * i, c);
        }
        if (range(end + 4 * i, 4)) memory.write<uint32_t>(end + 4 * i, 0);
        ret32(cpu, dst);
        return true;
    }
    if (sym == "_wmemset") {
        const uint32_t dst = a.next(), c = a.next(), n = a.next();
        if (n && !range(dst, 4ull * n)) return bail("wmemset");
        for (uint32_t i = 0; i < n; ++i) memory.write<uint32_t>(dst + 4 * i, c);
        ret32(cpu, dst);
        return true;
    }
    if (sym == "_EAGLGetVersion") {
        const uint32_t major = a.next(), minor = a.next();
        if (range(major, 4)) memory.write<uint32_t>(major, 1);
        if (range(minor, 4)) memory.write<uint32_t>(minor, 0);
        return true;
    }
    // ---- the C locale's wide characters, one byte each, as mbrtowc's are
    if (sym == "_wcrtomb") {
        const uint32_t out = a.next(), wc = a.next();
        a.next();
        if (!out) { ret32(cpu, 1); return true; }  // the initial shift state, one byte long
        if (wc > 0xFF) return failWith(EILSEQ, UINT32_MAX);
        if (!range(out, 1)) return bail("wcrtomb");
        memory.write<uint8_t>(out, static_cast<uint8_t>(wc));
        ret32(cpu, 1);
        return true;
    }
    if (sym == "_wctob") {
        const uint32_t c = a.next();
        ret32(cpu, c <= 0xFF ? c : UINT32_MAX);
        return true;
    }
    // And back: a byte to its wide character, by the same one-byte C locale.
    // libstdc++ 4.2 fills ctype<wchar_t>'s widen table with btowc(0..255)
    // inside std::locale's first initialisation, which the static constructor
    // of any translation unit that includes <iostream> reaches. Unanswered, an
    // app that links libstdc++ itself stopped in its first initialiser, before
    // the std::map that initialiser was about to build, and its first image
    // lookup walked that zeroed map into the null page.
    if (sym == "_btowc") {
        const uint32_t c = a.next();
        ret32(cpu, c == UINT32_MAX ? UINT32_MAX : (c & 0xFF));  // EOF -> WEOF
        return true;
    }
    // wcstof and wcstold are the same read: long double is double on this
    // ABI, and a float is the double narrowed on the way out. An engine that
    // parses its settings with wcstof stopped at the first one every frame.
    if (sym == "_wcstod" || sym == "_wcstof" || sym == "_wcstold") {
        const uint32_t s = a.next(), end_at = a.next();
        std::string narrow;
        for (uint32_t p = s; s && range(p, 4) && narrow.size() < 512; p += 4) {
            const uint32_t c = memory.read<uint32_t>(p);
            if (!c) break;
            narrow.push_back(c < 0x80 ? static_cast<char>(c) : '\x7f');  // nothing a number is made of
        }
        char* end = nullptr;
        const double v = strtod(narrow.c_str(), &end);
        if (end_at && range(end_at, 4))
            memory.write<uint32_t>(end_at, s + 4 * static_cast<uint32_t>(end - narrow.c_str()));
        if (sym == "_wcstof") retf(cpu, static_cast<float>(v));
        else retd(cpu, v);
        return true;
    }
    if (sym == "_uselocale") {
        // Every thread is in the global locale, which is the C one: that is
        // LC_GLOBAL_LOCALE, and a locale set is accepted as newlocale's are.
        a.next();
        ret32(cpu, UINT32_MAX);
        return true;
    }
    if (sym == "_truncate") {
        std::string path = gstr(a.next());
        const int64_t length = static_cast<int64_t>(a.next64());
        if (std::string sys; guestSystemPath(path, &sys)) path = sys;
        if (::truncate(path.c_str(), length) != 0) return failWith(errno, UINT32_MAX);
        ret32(cpu, 0);
        return true;
    }
    // ---- bzip2's decompressor, the host's libbz2 opened rather than linked
    //
    // The guest's bz_stream is twelve words; the host's has eight-byte
    // pointers. So each guest stream has a host one, whose next_in and
    // next_out are aimed at the guest's buffers for the length of a call and
    // whose counts are copied back after it.
    if (sym == "_BZ2_bzDecompressInit" || sym == "_BZ2_bzDecompress" || sym == "_BZ2_bzDecompressEnd" ||
        sym == "_BZ2_bzCompressInit" || sym == "_BZ2_bzCompress" || sym == "_BZ2_bzCompressEnd") {
        // The compressor is the same arrangement in the other direction; a
        // stream is only ever one of the two, and is ended by its own End.
        static void* lib = dlopen("/usr/lib/libbz2.1.0.dylib", RTLD_LAZY);
        const bool compressing = sym == "_BZ2_bzCompressInit" || sym == "_BZ2_bzCompress" || sym == "_BZ2_bzCompressEnd";
        static auto dinit = lib ? (int (*)(bz_stream*, int, int))dlsym(lib, "BZ2_bzDecompressInit") : nullptr;
        static auto cinit = lib ? (int (*)(bz_stream*, int, int, int))dlsym(lib, "BZ2_bzCompressInit") : nullptr;
        static auto dstep = lib ? (int (*)(bz_stream*))dlsym(lib, "BZ2_bzDecompress") : nullptr;
        static auto cstep = lib ? (int (*)(bz_stream*, int))dlsym(lib, "BZ2_bzCompress") : nullptr;
        static auto dend = lib ? (int (*)(bz_stream*))dlsym(lib, "BZ2_bzDecompressEnd") : nullptr;
        static auto cend = lib ? (int (*)(bz_stream*))dlsym(lib, "BZ2_bzCompressEnd") : nullptr;
        auto end = compressing ? cend : dend;
        const uint32_t g = a.next();
        constexpr uint32_t kGuestBzStream = 48;
        if (!range(g, kGuestBzStream)) { ret32(cpu, static_cast<uint32_t>(BZ_PARAM_ERROR)); return true; }
        if (sym == "_BZ2_bzDecompressInit" || sym == "_BZ2_bzCompressInit") {
            const int first = static_cast<int32_t>(a.next()), second = static_cast<int32_t>(a.next());
            const int third = compressing ? static_cast<int32_t>(a.next()) : 0;
            auto* host = new bz_stream{};
            const int rc = compressing ? (cinit ? cinit(host, first, second, third) : BZ_CONFIG_ERROR)
                                       : (dinit ? dinit(host, first, second) : BZ_CONFIG_ERROR);
            if (rc != BZ_OK) {
                delete host;
                ret32(cpu, static_cast<uint32_t>(rc));
                return true;
            }
            if (void* old = bz_streams_[g]) {
                auto old_end = bz_compressing_.count(g) ? cend : dend;
                if (old_end) old_end(static_cast<bz_stream*>(old));
                delete static_cast<bz_stream*>(old);
            }
            bz_streams_[g] = host;
            if (compressing) bz_compressing_.insert(g);
            else bz_compressing_.erase(g);
            for (uint32_t off : {8u, 12u, 24u, 28u}) memory.write<uint32_t>(g + off, 0);  // the totals
            memory.write<uint32_t>(g + 32, g);  // a state that is not null
            ret32(cpu, BZ_OK);
            return true;
        }
        auto it = bz_streams_.find(g);
        if (it == bz_streams_.end()) { ret32(cpu, static_cast<uint32_t>(BZ_PARAM_ERROR)); return true; }
        auto* host = static_cast<bz_stream*>(it->second);
        if (sym == "_BZ2_bzDecompressEnd" || sym == "_BZ2_bzCompressEnd") {
            if (end) end(host);
            delete host;
            bz_streams_.erase(it);
            bz_compressing_.erase(g);
            memory.write<uint32_t>(g + 32, 0);
            ret32(cpu, BZ_OK);
            return true;
        }
        const uint32_t in = memory.read<uint32_t>(g), in_n = memory.read<uint32_t>(g + 4);
        const uint32_t out = memory.read<uint32_t>(g + 16), out_n = memory.read<uint32_t>(g + 20);
        if ((in_n && !range(in, in_n)) || (out_n && !range(out, out_n))) {
            ret32(cpu, static_cast<uint32_t>(BZ_PARAM_ERROR));
            return true;
        }
        host->next_in = in_n ? reinterpret_cast<char*>(memory.host(in)) : nullptr;
        host->avail_in = in_n;
        host->next_out = out_n ? reinterpret_cast<char*>(memory.host(out)) : nullptr;
        host->avail_out = out_n;
        const int action = compressing ? static_cast<int32_t>(a.next()) : 0;
        const int rc = compressing ? (cstep ? cstep(host, action) : BZ_CONFIG_ERROR)
                                   : (dstep ? dstep(host) : BZ_CONFIG_ERROR);
        const uint32_t used = in_n - host->avail_in, made = out_n - host->avail_out;
        memory.write<uint32_t>(g, in + used);
        memory.write<uint32_t>(g + 4, host->avail_in);
        memory.write<uint32_t>(g + 8, host->total_in_lo32);
        memory.write<uint32_t>(g + 12, host->total_in_hi32);
        memory.write<uint32_t>(g + 16, out + made);
        memory.write<uint32_t>(g + 20, host->avail_out);
        memory.write<uint32_t>(g + 24, host->total_out_lo32);
        memory.write<uint32_t>(g + 28, host->total_out_hi32);
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    // ---- bzip2's file and buffer interfaces, over the same host library
    //
    // A guest BZFILE is a token from the guest heap standing for the host's
    // own, which reads and writes the host FILE behind the guest's stream.
    // The error out-parameter is written wherever the guest passed one. A guest
    // may write its saved games through BZ2_bzWrite.
    if (sym == "_BZ2_bzReadOpen" || sym == "_BZ2_bzRead" || sym == "_BZ2_bzReadClose" ||
        sym == "_BZ2_bzReadGetUnused" || sym == "_BZ2_bzWriteOpen" || sym == "_BZ2_bzWrite" ||
        sym == "_BZ2_bzWriteClose" || sym == "_BZ2_bzWriteClose64" ||
        sym == "_BZ2_bzBuffToBuffCompress" || sym == "_BZ2_bzBuffToBuffDecompress" ||
        sym == "_BZ2_bzlibVersion") {
        static void* lib = dlopen("/usr/lib/libbz2.1.0.dylib", RTLD_LAZY);
        auto fn = [&](const char* name) { return lib ? dlsym(lib, name) : nullptr; };
        if (sym == "_BZ2_bzlibVersion") {
            uint32_t& cell = string_cells_["\1bzlibVersion"];
            if (!cell) {
                auto ver = (const char* (*)())fn("BZ2_bzlibVersion");
                const std::string v = ver ? ver() : "1.0.8";
                cell = heap_.alloc(static_cast<uint32_t>(v.size() + 1));
                if (cell) memcpy(memory.host(cell), v.c_str(), v.size() + 1);
            }
            ret32(cpu, cell);
            return true;
        }
        if (sym == "_BZ2_bzBuffToBuffCompress" || sym == "_BZ2_bzBuffToBuffDecompress") {
            const bool compress = sym == "_BZ2_bzBuffToBuffCompress";
            const uint32_t dest = a.next(), dest_len_at = a.next(), src = a.next(), src_len = a.next();
            const int p1 = static_cast<int32_t>(a.next()), p2 = static_cast<int32_t>(a.next());
            const int p3 = compress ? static_cast<int32_t>(a.next()) : 0;
            if (!range(dest_len_at, 4)) { ret32(cpu, static_cast<uint32_t>(BZ_PARAM_ERROR)); return true; }
            unsigned int dest_len = memory.read<uint32_t>(dest_len_at);
            if ((dest_len && !range(dest, dest_len)) || (src_len && !range(src, src_len))) {
                ret32(cpu, static_cast<uint32_t>(BZ_PARAM_ERROR));
                return true;
            }
            int rc = BZ_CONFIG_ERROR;
            char* d = dest_len ? reinterpret_cast<char*>(memory.host(dest)) : nullptr;
            char* sp = src_len ? reinterpret_cast<char*>(memory.host(src)) : nullptr;
            if (compress) {
                if (auto f = (int (*)(char*, unsigned*, char*, unsigned, int, int, int))fn("BZ2_bzBuffToBuffCompress"))
                    rc = f(d, &dest_len, sp, src_len, p1, p2, p3);
            } else if (auto f = (int (*)(char*, unsigned*, char*, unsigned, int, int))fn("BZ2_bzBuffToBuffDecompress")) {
                rc = f(d, &dest_len, sp, src_len, p1, p2);
            }
            memory.write<uint32_t>(dest_len_at, dest_len);
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        const uint32_t err_at = a.next();
        auto said = [&](int e) {
            if (err_at && range(err_at, 4)) memory.write<uint32_t>(err_at, static_cast<uint32_t>(e));
        };
        if (sym == "_BZ2_bzReadOpen" || sym == "_BZ2_bzWriteOpen") {
            const uint32_t stream = a.next();
            const uint32_t i = fileIndex(stream);
            FILE* f = i < files_.size() ? files_[i] : nullptr;
            int e = BZ_PARAM_ERROR;
            void* host = nullptr;
            if (f && sym == "_BZ2_bzReadOpen") {
                const int verbosity = static_cast<int32_t>(a.next()), small = static_cast<int32_t>(a.next());
                const uint32_t unused = a.next(), n_unused = a.next();
                if (auto open = (void* (*)(int*, FILE*, int, int, void*, int))fn("BZ2_bzReadOpen"))
                    host = open(&e, f, verbosity, small,
                                n_unused && range(unused, n_unused) ? memory.host(unused) : nullptr,
                                static_cast<int>(n_unused));
            } else if (f) {
                const int block = static_cast<int32_t>(a.next()), verbosity = static_cast<int32_t>(a.next());
                const int work = static_cast<int32_t>(a.next());
                if (auto open = (void* (*)(int*, FILE*, int, int, int))fn("BZ2_bzWriteOpen"))
                    host = open(&e, f, block, verbosity, work);
            }
            const uint32_t token = host ? heap_.alloc(4) : 0;
            if (host && !token) {
                if (sym == "_BZ2_bzReadOpen") {
                    if (auto close = (void (*)(int*, void*))fn("BZ2_bzReadClose")) close(&e, host);
                } else if (auto close = (void (*)(int*, void*, int, unsigned*, unsigned*))fn("BZ2_bzWriteClose")) {
                    close(&e, host, 1, nullptr, nullptr);
                }
                e = BZ_MEM_ERROR;
            }
            if (token) bz_files_[token] = host;
            said(token ? BZ_OK : e);
            ret32(cpu, token);
            return true;
        }
        const uint32_t token = a.next();
        auto it = bz_files_.find(token);
        if (it == bz_files_.end()) {
            said(BZ_PARAM_ERROR);
            ret32(cpu, 0);
            return true;
        }
        void* host = it->second;
        int e = BZ_OK;
        if (sym == "_BZ2_bzRead" || sym == "_BZ2_bzWrite") {
            const uint32_t buf = a.next();
            const int len = static_cast<int32_t>(a.next());
            if (len < 0 || (len && !range(buf, static_cast<uint32_t>(len)))) {
                said(BZ_PARAM_ERROR);
                ret32(cpu, 0);
                return true;
            }
            int n = 0;
            if (sym == "_BZ2_bzRead") {
                if (auto rd = (int (*)(int*, void*, void*, int))fn("BZ2_bzRead"))
                    n = rd(&e, host, len ? memory.host(buf) : nullptr, len);
            } else if (auto wr = (void (*)(int*, void*, void*, int))fn("BZ2_bzWrite")) {
                wr(&e, host, len ? memory.host(buf) : nullptr, len);
            }
            said(e);
            ret32(cpu, static_cast<uint32_t>(n));
            return true;
        }
        if (sym == "_BZ2_bzReadGetUnused") {
            const uint32_t unused_at = a.next(), n_at = a.next();
            void* unused = nullptr;
            int n = 0;
            if (auto get = (void (*)(int*, void*, void**, int*))fn("BZ2_bzReadGetUnused"))
                get(&e, host, &unused, &n);
            // The bytes are the host stream's; the guest is given a copy of
            // them for as long as the stream is open, in the token's word.
            uint32_t copy = 0;
            if (e == BZ_OK && n > 0 && unused) {
                copy = heap_.alloc(static_cast<uint32_t>(n));
                if (copy) memcpy(memory.host(copy), unused, static_cast<size_t>(n));
            }
            if (unused_at && range(unused_at, 4)) memory.write<uint32_t>(unused_at, copy);
            if (n_at && range(n_at, 4)) memory.write<uint32_t>(n_at, copy ? static_cast<uint32_t>(n) : 0);
            said(e);
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_BZ2_bzReadClose") {
            if (auto close = (void (*)(int*, void*))fn("BZ2_bzReadClose")) close(&e, host);
        } else {
            const int abandon = static_cast<int32_t>(a.next());
            unsigned in_lo = 0, in_hi = 0, out_lo = 0, out_hi = 0;
            if (auto close = (void (*)(int*, void*, int, unsigned*, unsigned*, unsigned*, unsigned*))
                    fn("BZ2_bzWriteClose64"))
                close(&e, host, abandon, &in_lo, &in_hi, &out_lo, &out_hi);
            const bool wide = sym == "_BZ2_bzWriteClose64";
            for (uint32_t v : wide ? std::vector<uint32_t>{in_lo, in_hi, out_lo, out_hi}
                                   : std::vector<uint32_t>{in_lo, out_lo}) {
                const uint32_t at = a.next();
                if (at && range(at, 4)) memory.write<uint32_t>(at, v);
            }
        }
        bz_files_.erase(it);
        heap_.free(token);
        said(e);
        ret32(cpu, 0);
        return true;
    }
    // ---- MapKit's geometry that takes two rects or answers a double
    //
    // The world is 2^28 points square, as MKMapPointForCoordinate's is, and
    // a rect whose origin is infinite is MKMapRectNull, which a union passes
    // over. Distances are along the sphere MapKit's points are projected
    // from, WGS 84's equatorial radius.
    if (sym == "_MKMapRectUnion" || sym == "_MKMapPointsPerMeterAtLatitude" ||
        sym == "_MKMetersBetweenMapPoints" || sym == "_MKMetersPerMapPointAtLatitude") {
        constexpr double kWorld = 268435456.0, kRadius = 6378137.0;
        auto dbl = [&] {
            const uint64_t bits = a.next64();
            double v;
            memcpy(&v, &bits, 8);
            return v;
        };
        auto metresPerPoint = [&](double lat) {
            return cos(lat * M_PI / 180.0) * 2.0 * M_PI * kRadius / kWorld;
        };
        auto latOf = [&](double y) { return atan(sinh(M_PI * (1.0 - 2.0 * y / kWorld))) * 180.0 / M_PI; };
        if (sym == "_MKMapRectUnion") {
            const uint32_t out = a.next();
            double r1[4], r2[4];
            for (double& d : r1) d = dbl();
            for (double& d : r2) d = dbl();
            double u[4];
            if (std::isinf(r1[0]) || std::isinf(r1[1])) memcpy(u, r2, sizeof u);
            else if (std::isinf(r2[0]) || std::isinf(r2[1])) memcpy(u, r1, sizeof u);
            else {
                const double x0 = std::min(r1[0], r2[0]), y0 = std::min(r1[1], r2[1]);
                const double x1 = std::max(r1[0] + r1[2], r2[0] + r2[2]);
                const double y1 = std::max(r1[1] + r1[3], r2[1] + r2[3]);
                const double v[4] = {x0, y0, x1 - x0, y1 - y0};
                memcpy(u, v, sizeof u);
            }
            if (!range(out, 32)) return bail("MKMapRectUnion");
            memory.writeBytes(out, u, 32);
            ret32(cpu, out);
            return true;
        }
        double v = 0;
        if (sym == "_MKMetersBetweenMapPoints") {
            const double ax = dbl(), ay = dbl(), bx = dbl(), by = dbl();
            const double la1 = latOf(ay) * M_PI / 180.0, la2 = latOf(by) * M_PI / 180.0;
            const double dlo = (bx - ax) / kWorld * 2.0 * M_PI;
            const double h = sin((la2 - la1) / 2) * sin((la2 - la1) / 2) +
                             cos(la1) * cos(la2) * sin(dlo / 2) * sin(dlo / 2);
            v = 2.0 * kRadius * asin(std::min(1.0, sqrt(h)));
        } else {
            const double lat = dbl();
            v = sym == "_MKMetersPerMapPointAtLatitude" ? metresPerPoint(lat) : 1.0 / metresPerPoint(lat);
        }
        retd(cpu, v);
        return true;
    }
    // GLKit's inverse, by cofactors: a matrix of sixteen floats in by value
    // -- r1 to r3 and the stack, after the result's buffer in r0 -- and a
    // bool through a pointer after it. A singular matrix answers the
    // identity, as GLKit's does.
    if (sym == "_GLKMatrix4Invert" || sym == "_GLKMatrix4InvertAndTranspose") {
        const uint32_t out = a.next();
        float m[16];
        for (float& f : m) {
            const uint32_t bits = a.next();
            memcpy(&f, &bits, 4);
        }
        const uint32_t ok_at = a.next();
        float r[16];
        const bool invertible = glkInvert4(m, r);
        if (sym == "_GLKMatrix4InvertAndTranspose") {
            for (int i = 0; i < 4; ++i)
                for (int j = i + 1; j < 4; ++j) std::swap(r[i * 4 + j], r[j * 4 + i]);
        }
        if (ok_at && range(ok_at, 1)) memory.write<uint8_t>(ok_at, invertible ? 1 : 0);
        if (!range(out, 64)) return bail("GLKMatrix4Invert");
        memory.writeBytes(out, r, 64);
        ret32(cpu, out);
        return true;
    }
    // The 3x3 one, nine floats by value after the buffer, the bool's pointer
    // after them; by the adjugate.
    // The simd library's inverses: a matrix of n columns by value after the
    // result's buffer, every column a vector of its element type padded to a
    // power of two -- a float3 is sixteen bytes, a double3 thirty-two -- and
    // read as a run of words, which is how the guest's ABI passes it.
    if (sym == "___invert_f2" || sym == "___invert_f3" || sym == "___invert_f4" || sym == "___invert_d2" ||
        sym == "___invert_d3" || sym == "___invert_d4") {
        const char kind = sym.str()[10], size = sym.str()[11];  // ___invert_ then f2
        const uint32_t n = static_cast<uint32_t>(size - '0');
        const uint32_t lane = n == 3 ? 4 : n;  // a three-vector is padded to four
        const uint32_t elem = kind == 'f' ? 4 : 8;
        const uint32_t bytes = n * lane * elem;
        const uint32_t out = a.next();
        std::vector<uint32_t> words(bytes / 4);
        for (uint32_t& w : words) w = a.next();
        double m[16] = {}, r[16] = {};
        for (uint32_t c = 0; c < n; ++c)
            for (uint32_t k = 0; k < n; ++k) {
                const uint32_t at = (c * lane + k) * elem;
                if (kind == 'f') {
                    float f;
                    memcpy(&f, reinterpret_cast<const uint8_t*>(words.data()) + at, 4);
                    m[c * 4 + k] = f;
                } else {
                    memcpy(&m[c * 4 + k], reinterpret_cast<const uint8_t*>(words.data()) + at, 8);
                }
            }
        // Gauss-Jordan over the n-by-n part, column-major as simd keeps it.
        double aug[4][8] = {};
        for (uint32_t i = 0; i < n; ++i) {
            for (uint32_t j = 0; j < n; ++j) aug[i][j] = m[j * 4 + i];
            aug[i][n + i] = 1.0;
        }
        bool singular = false;
        for (uint32_t col = 0; col < n && !singular; ++col) {
            uint32_t pivot = col;
            for (uint32_t i = col + 1; i < n; ++i)
                if (std::fabs(aug[i][col]) > std::fabs(aug[pivot][col])) pivot = i;
            if (aug[pivot][col] == 0.0) { singular = true; break; }
            std::swap(aug[col], aug[pivot]);
            const double inv = 1.0 / aug[col][col];
            for (uint32_t j = 0; j < 2 * n; ++j) aug[col][j] *= inv;
            for (uint32_t i = 0; i < n; ++i)
                if (i != col) {
                    const double f = aug[i][col];
                    for (uint32_t j = 0; j < 2 * n; ++j) aug[i][j] -= f * aug[col][j];
                }
        }
        // A singular matrix answers infinities, as simd's own does.
        for (uint32_t i = 0; i < n; ++i)
            for (uint32_t j = 0; j < n; ++j) r[j * 4 + i] = singular ? INFINITY : aug[i][n + j];
        if (!range(out, bytes)) return bail(sym.c_str());
        memset(memory.host(out), 0, bytes);
        for (uint32_t c = 0; c < n; ++c)
            for (uint32_t k = 0; k < n; ++k) {
                const uint32_t at = out + (c * lane + k) * elem;
                if (kind == 'f') memory.write<float>(at, static_cast<float>(r[c * 4 + k]));
                else memory.write<double>(at, r[c * 4 + k]);
            }
        ret32(cpu, out);
        return true;
    }
    // InvertAndTranspose is the inverse with its rows and columns exchanged
    // -- the normal matrix a lighting shader wants -- and the same identity
    // for a matrix that has no inverse.
    if (sym == "_GLKMatrix3Invert" || sym == "_GLKMatrix3InvertAndTranspose") {
        const uint32_t out = a.next();
        float m[9];
        for (float& f : m) f = a.nextf();
        const uint32_t ok_at = a.next();
        const double c00 = m[4] * m[8] - m[5] * m[7], c01 = m[5] * m[6] - m[3] * m[8], c02 = m[3] * m[7] - m[4] * m[6];
        const double det = m[0] * c00 + m[1] * c01 + m[2] * c02;
        const bool invertible = det != 0.0 && std::isfinite(det);
        const double adj[9] = {c00, m[2] * m[7] - m[1] * m[8], m[1] * m[5] - m[2] * m[4],
                               c01, m[0] * m[8] - m[2] * m[6], m[2] * m[3] - m[0] * m[5],
                               c02, m[1] * m[6] - m[0] * m[7], m[0] * m[4] - m[1] * m[3]};
        float r[9];
        for (int i = 0; i < 9; ++i) r[i] = invertible ? static_cast<float>(adj[i] / det) : (i % 4 == 0 ? 1.0f : 0.0f);
        if (sym == "_GLKMatrix3InvertAndTranspose") {
            std::swap(r[1], r[3]);
            std::swap(r[2], r[6]);
            std::swap(r[5], r[7]);
        }
        if (ok_at && range(ok_at, 1)) memory.write<uint8_t>(ok_at, invertible ? 1 : 0);
        if (!range(out, 36)) return bail("GLKMatrix3Invert");
        memory.writeBytes(out, r, 36);
        ret32(cpu, out);
        return true;
    }
    // (window xyz, model, projection, viewport, &success), a vector of three
    // floats back through the buffer: the point taken back through the
    // viewport into normalised coordinates and through the inverse of
    // projection times model, as GLKit's own is.
    if (sym == "_GLKMathUnproject") {
        const uint32_t out = a.next();
        float win[3], model[16], proj[16];
        for (float& f : win) f = a.nextf();
        for (float& f : model) f = a.nextf();
        for (float& f : proj) f = a.nextf();
        const uint32_t viewport_at = a.next(), ok_at = a.next();
        float pm[16], inv[16];
        for (int c = 0; c < 4; ++c)
            for (int r = 0; r < 4; ++r) {
                float sum = 0;
                for (int k = 0; k < 4; ++k) sum += proj[k * 4 + r] * model[c * 4 + k];
                pm[c * 4 + r] = sum;
            }
        bool ok = glkInvert4(pm, inv) && range(viewport_at, 16);
        float v[3] = {0, 0, 0};
        if (ok) {
            const int32_t vx = memory.read<int32_t>(viewport_at), vy = memory.read<int32_t>(viewport_at + 4);
            const int32_t vw = memory.read<int32_t>(viewport_at + 8), vh = memory.read<int32_t>(viewport_at + 12);
            const float ndc[4] = {vw ? 2.0f * (win[0] - vx) / vw - 1.0f : 0.0f,
                                  vh ? 2.0f * (win[1] - vy) / vh - 1.0f : 0.0f, 2.0f * win[2] - 1.0f, 1.0f};
            float p[4];
            for (int r = 0; r < 4; ++r) {
                float sum = 0;
                for (int k = 0; k < 4; ++k) sum += inv[k * 4 + r] * ndc[k];
                p[r] = sum;
            }
            ok = p[3] != 0.0f;
            for (int i = 0; ok && i < 3; ++i) v[i] = p[i] / p[3];
        }
        if (ok_at && range(ok_at, 1)) memory.write<uint8_t>(ok_at, ok ? 1 : 0);
        if (!range(out, 12)) return bail("GLKMathUnproject");
        memory.writeBytes(out, v, 12);
        ret32(cpu, out);
        return true;
    }
    // Whether two map rects overlap: eight doubles by value, the first four
    // in the core registers and the rest on the stack. A null rect -- an
    // origin of infinity -- overlaps nothing, and neither does an empty one.
    if (sym == "_MKMapRectIntersectsRect") {
        double r[8];
        for (double& v : r) v = a.nextd();
        auto null = [](const double* q) { return std::isinf(q[0]) || std::isinf(q[1]); };
        const bool hit = !null(r) && !null(r + 4) && r[2] > 0 && r[3] > 0 && r[6] > 0 && r[7] > 0 &&
                         r[0] < r[4] + r[6] && r[4] < r[0] + r[2] &&
                         r[1] < r[5] + r[7] && r[5] < r[1] + r[3];
        ret32(cpu, hit ? 1 : 0);
        return true;
    }
    // MapKit's three more rect helpers, by value as the others are: a rect
    // grown or moved, and a square of a radius in metres about a point.
    if (sym == "_MKMapRectInset" || sym == "_MKMapRectOffset" || sym == "_MKMapRectMakeWithRadialDistance") {
        const uint32_t out = a.next();
        auto dbl = [&] {
            const uint64_t bits = a.next64();
            double v;
            memcpy(&v, &bits, 8);
            return v;
        };
        double r[4];
        if (sym == "_MKMapRectMakeWithRadialDistance") {
            // (coordinate, metres): its map point, and the metres in points
            // at its latitude, either side.
            const double lat = dbl(), lon = dbl(), metres = dbl();
            constexpr double kWorld = 268435456.0, kRadius = 6378137.0;
            const double sn = sin(lat * M_PI / 180.0);
            const double x = (lon + 180.0) / 360.0 * kWorld;
            const double y = (0.5 - log((1.0 + sn) / (1.0 - sn)) / (4.0 * M_PI)) * kWorld;
            const double per_metre = kWorld / (cos(lat * M_PI / 180.0) * 2.0 * M_PI * kRadius);
            const double d = metres * per_metre;
            const double v[4] = {x - d, y - d, 2 * d, 2 * d};
            memcpy(r, v, sizeof r);
        } else {
            for (double& d : r) d = dbl();
            const double dx = dbl(), dy = dbl();
            if (sym == "_MKMapRectInset") {
                r[0] += dx;
                r[1] += dy;
                r[2] -= 2 * dx;
                r[3] -= 2 * dy;
            } else {
                r[0] += dx;
                r[1] += dy;
            }
        }
        if (!range(out, 32)) return bail(sym.c_str());
        memory.writeBytes(out, r, 32);
        ret32(cpu, out);
        return true;
    }
    // os_signpost, which nothing here records: never enabled, an identifier
    // that is not the null or invalid one, and a pack that is dropped.
    if (sym == "_os_signpost_enabled") {
        a.next();
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_os_signpost_id_generate" || sym == "_os_signpost_id_make_with_pointer") {
        // A 64-bit identifier in r0:r1.
        a.next();
        const uint32_t p = sym == "_os_signpost_id_make_with_pointer" ? a.next() : 0;
        static uint64_t next_id = 0x100;
        ret64(cpu, p ? static_cast<uint64_t>(p) : ++next_id);
        return true;
    }
    if (sym == "__os_signpost_pack_fill") {
        // (pack, size, errno, image, format, name, id): the buffer after
        // os_log's twenty-eight bytes, for the caller's code to fill.
        const uint32_t pack = a.next(), size = a.next();
        ret32(cpu, size >= 28 && range(pack, size) ? pack + 28 : 0);
        return true;
    }
    if (sym == "__os_signpost_pack_send") {
        return true;
    }
    // ---- os_log, read as the compiler packs it
    //
    // A log is a cell per subsystem and category, and every message goes to
    // this side's own log with them in front. The packed buffer is a summary
    // byte, a count, and then per argument a descriptor -- its kind in the
    // high nibble, privacy in the low -- a size and the bytes: a scalar, or a
    // guest pointer to a C string or an object. The format is walked with
    // them, a conversion at a time, so the line reads as the guest meant it.
    if (sym == "_os_log_create") {
        const uint32_t sub_at = a.next(), cat_at = a.next();
        const std::string key = (sub_at ? gstr(sub_at) : std::string()) + ":" + (cat_at ? gstr(cat_at) : std::string());
        uint32_t& cellv = os_logs_[key];
        if (!cellv && (cellv = heap_.alloc(static_cast<uint32_t>(key.size()) + 1)))
            memcpy(memory.host(cellv), key.c_str(), key.size() + 1);
        ret32(cpu, cellv);
        return true;
    }
    if (sym == "_os_log_type_enabled") {
        // Default, error and fault, as a device not being debugged has them;
        // info and debug are off.
        a.next();
        const uint32_t type = a.next() & 0xFF;
        ret32(cpu, type == 0x00 || type == 0x10 || type == 0x11 ? 1 : 0);
        return true;
    }
    // The pack is the newer spelling of the same: a header of a continuous
    // time, a timespec, the image, the pc and the format -- twenty-eight
    // bytes here -- and then the packed buffer.
    constexpr uint32_t kOsLogPackHeader = 28;
    auto osLogLine = [&](uint32_t log, uint32_t type, uint32_t fmt_at, uint32_t buf, uint32_t size) {
        const std::string fmt = fmt_at ? gstr(fmt_at) : std::string();
        std::vector<std::pair<uint8_t, std::vector<uint8_t>>> items;
        if (size >= 2 && range(buf, size)) {
            const uint8_t n = memory.read<uint8_t>(buf + 1);
            uint32_t at = buf + 2;
            for (uint8_t i = 0; i < n && at + 2 <= buf + size; ++i) {
                const uint8_t desc = memory.read<uint8_t>(at), len = memory.read<uint8_t>(at + 1);
                at += 2;
                if (at + len > buf + size) break;
                items.push_back({desc, std::vector<uint8_t>(memory.host(at), memory.host(at) + len)});
                at += len;
            }
        }
        std::string line;
        size_t next = 0;
        for (size_t i = 0; i < fmt.size(); ++i) {
            if (fmt[i] != '%') { line.push_back(fmt[i]); continue; }
            if (i + 1 < fmt.size() && fmt[i + 1] == '%') { line.push_back('%'); ++i; continue; }
            size_t j = i + 1;
            if (j < fmt.size() && fmt[j] == '{') { while (j < fmt.size() && fmt[j] != '}') ++j; ++j; }
            while (j < fmt.size() && strchr("0123456789.-+# *lhqjztL", fmt[j])) ++j;
            const char conv = j < fmt.size() ? fmt[j] : 's';
            i = j;
            // A * width or precision is an item of its own, ahead of the value.
            while (next < items.size() && (items[next].first >> 4) == 1) ++next;
            if (next >= items.size()) { line += "<?>"; continue; }
            const auto& [desc, bytes] = items[next++];
            uint64_t word = 0;
            memcpy(&word, bytes.data(), std::min<size_t>(bytes.size(), 8));
            const uint8_t kind = desc >> 4;
            if (kind == 2 && conv == 's') {
                line += word ? gstr(static_cast<uint32_t>(word)) : std::string("(null)");
            } else if (kind == 4 || conv == '@') {
                id o = word ? (id)objc.objectFor(static_cast<uint32_t>(word)) : nil;
                line += o ? std::string([[o description] UTF8String] ?: "") : std::string("(null)");
            } else if (strchr("dic", conv)) {
                line += bytes.size() >= 8 ? std::to_string(static_cast<int64_t>(word))
                                          : std::to_string(static_cast<int32_t>(word));
            } else if (strchr("ouxXp", conv)) {
                char tmp[32];
                snprintf(tmp, sizeof tmp, conv == 'o' ? "%llo" : conv == 'u' ? "%llu" : conv == 'X' ? "%llX" : "%llx",
                         static_cast<unsigned long long>(bytes.size() >= 8 ? word : static_cast<uint32_t>(word)));
                line += conv == 'p' ? std::string("0x") + tmp : tmp;
            } else if (strchr("fFeEgGaA", conv) && bytes.size() == 8) {
                double d;
                memcpy(&d, bytes.data(), 8);
                line += std::to_string(d);
            } else {
                line += "<private>";
            }
        }
        const std::string where = log && range(log, 1) ? gstr(log) : std::string("default");
        NSLog(@"ios32: guest os_log [%s] %s%s", where.c_str(),
              type == 0x10 ? "error: " : type == 0x11 ? "fault: " : "", line.c_str());
    };
    if (sym == "__os_log_impl" || sym == "__os_log_error_impl" || sym == "__os_log_fault_impl" ||
        sym == "__os_log_debug_impl") {
        // (image, log, type, format, buffer, size)
        a.next();
        const uint32_t log = a.next(), type = a.next() & 0xFF, fmt = a.next(), buf = a.next(), size = a.next();
        osLogLine(log, type, fmt, buf, size);
        return true;
    }
    if (sym == "__os_log_pack_size") {
        ret32(cpu, kOsLogPackHeader + a.next());
        return true;
    }
    if (sym == "__os_log_pack_fill") {
        // (pack, size, errno, image, format): the header filled and the
        // buffer's address answered, for the compiler's code to pack into.
        const uint32_t pack = a.next(), size = a.next();
        a.next();
        const uint32_t image = a.next(), fmt = a.next();
        if (size < kOsLogPackHeader || !range(pack, size)) { ret32(cpu, 0); return true; }
        memset(memory.host(pack), 0, kOsLogPackHeader);
        memory.write<uint32_t>(pack + 16, image);
        memory.write<uint32_t>(pack + 24, fmt);
        ret32(cpu, pack + kOsLogPackHeader);
        return true;
    }
    if (sym == "_os_log_pack_send" || sym == "_os_log_pack_send_and_compose") {
        const uint32_t pack = a.next(), log = a.next(), type = a.next() & 0xFF;
        if (range(pack, kOsLogPackHeader + 2)) {
            const uint32_t fmt = memory.read<uint32_t>(pack + 24);
            const uint32_t buf = pack + kOsLogPackHeader;
            // The buffer's length is its items', walked to the end.
            const uint32_t n = memory.read<uint8_t>(buf + 1);
            uint32_t at = buf + 2;
            for (uint32_t i = 0; i < n && range(at, 2); ++i) at += 2 + memory.read<uint8_t>(at + 1);
            osLogLine(log, type, fmt, buf, at - buf);
        }
        ret32(cpu, 0);
        return true;
    }
    // ---- IOKit, which a sandboxed app reaches nothing through
    //
    // An app of this era walks the registry for a serial number, a MAC
    // address or the battery. None of it is the guest's to read here, and the
    // answer a sandboxed app gets on a device now is the one given: the master
    // port is there, a matching dictionary can be made, and nothing matches.
    if (sym == "_IOMasterPort") {
        a.next();
        const uint32_t out = a.next();
        if (range(out, 4)) memory.write<uint32_t>(out, 0);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_IOServiceMatching") {
        // { IOProviderClass: name }, which the guest may add to and then
        // hands back to a lookup that finds nothing.
        const std::string name = gstr(a.next());
        NSMutableDictionary* d = [[NSMutableDictionary alloc]
            initWithObjectsAndKeys:[NSString stringWithUTF8String:name.c_str()] ?: @"", @"IOProviderClass", nil];
        ret32(cpu, objc.handleFor((void*)d));
        return true;
    }
    // kIOReturnBadArgument and kIOReturnUnsupported, which IOKit spells as macros.
    constexpr uint32_t kGuestIOBadArgument = 0xE00002C2u, kGuestIOUnsupported = 0xE00002C7u;
    if (sym == "_IOServiceGetMatchingServices" || sym == "_IORegistryEntryGetChildIterator") {
        a.next();
        a.next();
        const uint32_t out = a.next();
        if (range(out, 4)) memory.write<uint32_t>(out, 0);
        ret32(cpu, sym == "_IOServiceGetMatchingServices" ? 0 : kGuestIOBadArgument);
        return true;
    }
    if (sym == "_IOIteratorNext" || sym == "_IOServiceGetMatchingService" ||
        sym == "_IORegistryGetRootEntry" || sym == "_IOObjectConformsTo" ||
        sym == "_IOHIDEventSystemCreate" || sym == "_IOHIDEventSystemOpen" ||
        sym == "_IOHIDEventSystemClose" || sym == "_IOHIDEventGetType" ||
        sym == "_IOHIDEventGetIntegerValue") {
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_IORegistryEntryCreateCFProperties" || sym == "_IOServiceOpen") {
        // (entry, &properties, ...) and (service, task, type, &connect): the
        // out-parameter is the second and the fourth.
        const uint32_t first = a.next(), second = a.next(), third = a.next(), fourth = a.next();
        (void)first;
        (void)third;
        const uint32_t out = sym == "_IOServiceOpen" ? fourth : second;
        if (range(out, 4)) memory.write<uint32_t>(out, 0);
        ret32(cpu, kGuestIOBadArgument);
        return true;
    }
    if (sym == "_IORegistryEntryGetNameInPlane" || sym == "_IOConnectCallStructMethod") {
        ret32(cpu, kGuestIOBadArgument);
        return true;
    }
    // ---- IOSurface
    //
    // A surface is the host's, and its bytes are not in the guest's space,
    // so the guest is given a mirror of them: filled when it locks the
    // surface, written back when it unlocks a lock that was not read-only,
    // and filled once when it asks for the address without locking. The
    // accelerator that copies the screen into one is private and answers
    // that it is unsupported.
    if (sym == "_IOSurfaceCreate" || sym == "_IOSurfaceGetBaseAddress" || sym == "_IOSurfaceLock" ||
        sym == "_IOSurfaceUnlock" || sym == "_IOSurfaceGetAllocSize") {
        static void* lib = dlopen("/System/Library/Frameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
        static auto create = lib ? (void* (*)(CFDictionaryRef))dlsym(lib, "IOSurfaceCreate") : nullptr;
        static auto base = lib ? (void* (*)(void*))dlsym(lib, "IOSurfaceGetBaseAddress") : nullptr;
        static auto alloc_size = lib ? (size_t (*)(void*))dlsym(lib, "IOSurfaceGetAllocSize") : nullptr;
        static auto lock = lib ? (int32_t (*)(void*, uint32_t, uint32_t*))dlsym(lib, "IOSurfaceLock") : nullptr;
        static auto unlock = lib ? (int32_t (*)(void*, uint32_t, uint32_t*))dlsym(lib, "IOSurfaceUnlock") : nullptr;
        const uint32_t first = a.next();
        if (sym == "_IOSurfaceCreate") {
            auto props = (CFDictionaryRef)objc.objectFor(first);
            void* made = create && props ? create(props) : nullptr;
            ret32(cpu, made ? objc.handleFor(made) : 0);
            return true;
        }
        void* surface = objc.objectFor(first);
        const size_t size = surface && alloc_size ? alloc_size(surface) : 0;
        if (sym == "_IOSurfaceGetAllocSize") {
            ret32(cpu, static_cast<uint32_t>(size));
            return true;
        }
        if (!surface || !size || size > (512u << 20)) {
            ret32(cpu, sym == "_IOSurfaceGetBaseAddress" ? 0 : kGuestIOBadArgument);
            return true;
        }
        IoSurfaceMirror& m = io_surfaces_[surface];
        if (!m.at && !(m.at = heap_.alloc(static_cast<uint32_t>(size)))) {
            ret32(cpu, sym == "_IOSurfaceGetBaseAddress" ? 0 : kGuestIOBadArgument);
            return true;
        }
        auto fill = [&] { if (base) memcpy(memory.host(m.at), base(surface), size); };
        if (sym == "_IOSurfaceGetBaseAddress") {
            if (!m.locked) fill();
            ret32(cpu, m.at);
            return true;
        }
        const uint32_t options = a.next(), seed_at = a.next();
        uint32_t seed = 0;
        int32_t st = static_cast<int32_t>(kGuestIOUnsupported);
        if (sym == "_IOSurfaceLock") {
            st = lock ? lock(surface, options, &seed) : st;
            if (st == 0) {
                fill();
                m.locked = true;
                m.read_only = (options & 1) != 0;  // kIOSurfaceLockReadOnly
            }
        } else {
            if (m.locked && !m.read_only && base) memcpy(base(surface), memory.host(m.at), size);
            m.locked = false;
            st = unlock ? unlock(surface, options, &seed) : st;
        }
        if (seed_at && range(seed_at, 4)) memory.write<uint32_t>(seed_at, seed);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_IOSurfaceAcceleratorCreate") {
        a.next();
        a.next();
        const uint32_t out = a.next();
        if (range(out, 4)) memory.write<uint32_t>(out, 0);
        ret32(cpu, kGuestIOUnsupported);
        return true;
    }

// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: random numbers, time, CommonCrypto, and libxml2's parser and text reader.
    // copysign, modf, modff, pow, fmod, hypot and atan2 are the library's
    // (rust/crates/ios32-interpreter/src/imports.rs), with the rest of libm.

    // ---- random
    case 107: {
    if (sym == "_rand" || sym == "_random") { ret32(cpu, static_cast<uint32_t>(::random())); return true; }
    // The caller's own state, a guest unsigned, stepped by the same generator
    // the guest's libc used. libxml2 seeds its hash tables with it.
    if (sym == "_rand_r") {
        uint32_t ctx = a.next();
        if (!range(ctx, 4)) { ret32(cpu, 0); return true; }
        unsigned seed = memory.read<uint32_t>(ctx);
        ret32(cpu, static_cast<uint32_t>(::rand_r(&seed)));
        memory.write<uint32_t>(ctx, seed);
        return true;
    }
    }  // and on into case 108
    case 108: {
    if (sym == "_srand" || sym == "_srandom") { ::srandom(a.next()); return true; }
    }  // and on into case 109
    case 109: {
    if (sym == "_srandomdev" || sym == "_sranddev") { ::srandomdev(); return true; }
    }  // and on into case 110
    // Full 32 bits where random() gives 31, which is the whole reason a caller
    // reaches for it -- and it seeds itself, so there is nothing beside it to
    // bridge.
    case 110: {
    if (sym == "_arc4random") { ret32(cpu, ::arc4random()); return true; }
    // Stirring is asking the generator to reseed itself from the kernel,
    // which the host's does on its own schedule and no longer offers by name.
    // There is nothing to answer.
    if (sym == "_arc4random_stir") return true;
    }  // and on into case 111
    case 111: {
    if (sym == "_arc4random_uniform") {
        ret32(cpu, ::arc4random_uniform(a.next()));
        return true;
    }
    }  // and on into case 112
    case 112: {
    if (sym == "_arc4random_buf") {
        uint32_t buf = a.next(), len = a.next();
        if (range(buf, len)) ::arc4random_buf(memory.host(buf), len);
        return true;
    }
    }  // and on into case 113

    // ---- time
    // struct tm, which is nine ints on both sides and then tm_gmtoff (a long,
    // four bytes here) and tm_zone (a pointer, four bytes here) -- so it is
    // read and written a field at a time (readGuestTm, writeGuestTm) rather
    // than copied. tm_zone points at the zone's abbreviation in guest memory,
    // one copy of each for the session (zoneName), as the C library's point
    // into its own zone and are not made afresh each call.
    //
    // Every conversion is in the guest's zone: the one its TZ names, or the
    // process's own while it names none. See libc_bridge/guest_time.mm.
    //
    // localtime and gmtime answer with a pointer to storage they own; the
    // guest keeps reading through it, so it has to be storage the guest can
    // read. One cell per session is what the real ones give too.
    //
    // The _r forms are the same conversion into a cell the caller owns, and
    // answer with that cell -- or with NULL, as the real ones do, when there
    // is no cell to write. They are the ones a library that runs on more than
    // one thread calls, which by the first corpus is 49 apps for localtime_r
    // and 39 for gmtime_r. All four fill all eleven fields: the offset and the
    // zone's name are the device's (libc.locale.strftime:C,<zone>), and gmtime's
    // name is "UTC".
    case 113: {
    if (sym == "_localtime" || sym == "_gmtime" || sym == "_localtime_r" ||
        sym == "_gmtime_r") {
        const bool reentrant = sym == "_localtime_r" || sym == "_gmtime_r";
        uint32_t tp = a.next();
        uint32_t cell = reentrant ? a.next() : 0;
        const int64_t t = tp ? static_cast<int32_t>(memory.read<uint32_t>(tp)) : 0;
        tz::Tm out;
        const bool converted = sym == "_localtime" || sym == "_localtime_r" ? guestLocaltime(t, &out)
                                                                             : tz::gmtsub(t, &out);
        if (!reentrant) {
            if (!tm_cell_) tm_cell_ = heap_.alloc(44);
            cell = tm_cell_;
        } else if (!tp || !range(cell, 44)) {
            ret32(cpu, 0);
            return true;
        }
        if (!converted) {
            ret32(cpu, 0);
            return true;
        }
        if (cell) writeGuestTm(cell, out);
        ret32(cpu, cell);
        return true;
    }
    }  // and on into case 114
    // mktime and timegm write the tm back normalised, as C has them do: the
    // nine fields -- a 13th month, a day 0 and a 61st second carried into the
    // ones above them, tm_wday and tm_yday worked out, tm_isdst the zone's
    // answer -- and the offset and zone's name. The answer is a 32-bit
    // time_t's, -1 for an instant it cannot hold (as for one there is no
    // answer for, where only tm_isdst may change).
    case 114: {
    if (sym == "_mktime" || sym == "_timegm") {
        uint32_t tp = a.next();
        tz::Tm in;
        uint32_t zone_at = 0;
        if (!readGuestTm(tp, &in, &zone_at)) {
            ret32(cpu, UINT32_MAX);
            return true;
        }
        int64_t t = -1;
        bool ok;
        if (sym == "_mktime") {
            ok = guestMktime(&in, &t);
        } else {
            t = tz::timegm(&in, 32, &ok);
        }
        if (ok) writeGuestTm(tp, in);
        else memory.write<uint32_t>(tp + 32, static_cast<uint32_t>(in.isdst));
        ret32(cpu, static_cast<uint32_t>(ok ? t : -1));
        return true;
    }
    }  // and on into case 115
    case 115: {
    // The format is the guest's with the conversions that read a zone -- %Z,
    // %z, %s, %+ -- written out from the guest's tm and zone
    // (guestTimeFormat); the host's strftime does the rest, which reads only
    // the fields. Out of room, the answer is 0 and what fitted is in the
    // buffer all the same, without a terminator, as the device left it
    // ("size4:%Y-%m": "2010" in four bytes).
    //
    // wcsftime is the same answer in four-byte characters: the format goes to
    // the host's strftime as UTF-8 and the text comes back a code point to a
    // character, counted -- and refused with zero when it does not fit -- in
    // characters, as the C library's is. A guest may stamp its log with it as
    // it launches.
    if (sym == "_strftime" || sym == "_wcsftime") {
        const bool wide = sym == "_wcsftime";
        uint32_t out = a.next(), cap = a.next();
        std::string fmt = wide ? utf8OfWide(memory, a.next()) : gstr(a.next());
        uint32_t tp = a.next();
        tz::Tm guest;
        uint32_t zone_at = 0;
        readGuestTm(tp, &guest, &zone_at);
        fmt = guestTimeFormat(fmt, guest, zone_at);
        struct tm in {};
        in.tm_sec = guest.sec;
        in.tm_min = guest.min;
        in.tm_hour = guest.hour;
        in.tm_mday = guest.mday;
        in.tm_mon = guest.mon;
        in.tm_year = guest.year;
        in.tm_wday = guest.wday;
        in.tm_yday = guest.yday;
        in.tm_isdst = guest.isdst;
        in.tm_gmtoff = guest.gmtoff;
        if (wide) {
            char text[1024];
            const size_t n = ::strftime(text, sizeof text, fmt.c_str(), &in);
            const std::vector<uint32_t> points = pointsOfUtf8(std::string(text, n));
            const uint64_t need = (points.size() + 1) * 4ull;
            if (!out || points.size() + 1 > cap || !range(out, need)) {
                ret32(cpu, 0);
                return true;
            }
            for (size_t i = 0; i < points.size(); ++i)
                memory.write<uint32_t>(out + 4 * static_cast<uint32_t>(i), points[i]);
            memory.write<uint32_t>(out + 4 * static_cast<uint32_t>(points.size()), 0);
            ret32(cpu, static_cast<uint32_t>(points.size()));
            return true;
        }
        size_t limit = std::min<size_t>(cap, room(out));
        std::vector<char> buf(limit ? limit : 1, 0);
        size_t n = limit ? ::strftime(buf.data(), limit, fmt.c_str(), &in) : 0;
        // What was written: the text and its terminator, or, with no room for
        // them, as much of the text as fitted.
        const size_t wrote = n ? n + 1 : std::min(limit, strnlen(buf.data(), limit) + 1);
        if (out && limit) memory.writeBytes(out, buf.data(), wrote);
        ret32(cpu, static_cast<uint32_t>(n));
        return true;
    }
    }  // and on into case 116
    // The other direction: the host's parser reads the text, and the guest's
    // libc's answers are kept where they differ -- only the fields the format
    // names are written (the host's works out tm_wday and tm_yday from a
    // date, and the device left them as they were), and a time read with
    // %z, %s or %Z GMT is converted to local time in the guest's zone, not the
    // host's (libc.locale.strptime). See LibcBridge::guestStrptime.
    //
    // The tm is read before the parse as well as written after it, because
    // strptime fills in only what the format names: a caller that parses a
    // date and then a time into the same struct depends on the first call's
    // fields still being there after the second.
    case 116: {
    if (sym == "_strptime") {
        uint32_t src = a.next();
        std::string text = gstr(src);
        std::string fmt = gstr(a.next());
        uint32_t tp = a.next();
        if (!tp || !range(tp, 36)) {
            ret32(cpu, 0);
            return true;
        }
        const char* stopped = guestStrptime(text.c_str(), fmt, tp);
        if (!stopped) {
            ret32(cpu, 0);  // the format did not match, and nothing is written
            return true;
        }
        // Where it stopped, said as a guest address: the text was copied out
        // of guest memory to be parsed, so the host's pointer has to be turned
        // back into the offset it stands for.
        ret32(cpu, src + static_cast<uint32_t>(stopped - text.c_str()));
        return true;
    }
    }  // and on into case 118
    // The twenty-six characters ctime and asctime spell a time in, which are
    // the same twenty-six either way -- ctime is asctime over localtime, the
    // guest's. The two that answer by pointer share one cell, rewritten each
    // call, which is what the real ones share too; the _r pair write into the
    // caller's twenty-six bytes and are bounded by what it really has.
    case 118: {
    if (sym == "_ctime" || sym == "_asctime" || sym == "_ctime_r" ||
        sym == "_asctime_r") {
        const bool from_time = sym.compare(0, 6, "_ctime") == 0;
        const bool reentrant = sym.size() > 2 && sym.compare(sym.size() - 2, 2, "_r") == 0;
        uint32_t src = a.next();
        struct tm when {};
        if (from_time) {
            const int64_t t = src ? static_cast<int32_t>(memory.read<uint32_t>(src)) : 0;
            tz::Tm local;
            if (guestLocaltime(t, &local)) {
                when.tm_sec = local.sec;
                when.tm_min = local.min;
                when.tm_hour = local.hour;
                when.tm_mday = local.mday;
                when.tm_mon = local.mon;
                when.tm_year = local.year;
                when.tm_wday = local.wday;
                when.tm_yday = local.yday;
                when.tm_isdst = local.isdst;
            }
        } else if (src) {
            when.tm_sec = static_cast<int32_t>(memory.read<uint32_t>(src));
            when.tm_min = static_cast<int32_t>(memory.read<uint32_t>(src + 4));
            when.tm_hour = static_cast<int32_t>(memory.read<uint32_t>(src + 8));
            when.tm_mday = static_cast<int32_t>(memory.read<uint32_t>(src + 12));
            when.tm_mon = static_cast<int32_t>(memory.read<uint32_t>(src + 16));
            when.tm_year = static_cast<int32_t>(memory.read<uint32_t>(src + 20));
            when.tm_wday = static_cast<int32_t>(memory.read<uint32_t>(src + 24));
            when.tm_yday = static_cast<int32_t>(memory.read<uint32_t>(src + 28));
            when.tm_isdst = static_cast<int32_t>(memory.read<uint32_t>(src + 32));
        }
        char text[32] = {};
        if (!::asctime_r(&when, text)) {
            // asctime refuses a tm whose fields do not name a date, which is
            // a thing a guest reading a corrupt file hands it.
            ret32(cpu, 0);
            return true;
        }
        const size_t n = strnlen(text, sizeof text - 1);
        uint32_t out;
        if (reentrant) {
            out = a.next();
            // Null rather than a short write: the caller promised twenty-six
            // bytes, and a date cut in half is one it would go on to parse.
            if (!out || room(out) <= n) { ret32(cpu, 0); return true; }
        } else {
            auto& cell = string_cells_["\1ctime"];
            if (!cell) cell = heap_.alloc(sizeof text);
            out = cell;
            if (!out) { ret32(cpu, 0); return true; }
        }
        memory.writeBytes(out, text, n + 1);
        ret32(cpu, out);
        return true;
    }
    }  // and on into case 119
    // Two times subtracted, which is arithmetic the guest cannot do itself
    // because the answer is a double and the operands are its own four-byte
    // time_t. Signed on the way in: a difference taken the other way round is
    // a negative number and not four billion seconds.
    case 119: {
    if (sym == "_difftime") {
        const int32_t later = static_cast<int32_t>(a.next());
        const int32_t earlier = static_cast<int32_t>(a.next());
        retd(cpu, static_cast<double>(later) - static_cast<double>(earlier));
        return true;
    }
    }  // and on into case 120
    // Processor time, in the millionths CLOCKS_PER_SEC counts on this system.
    //
    // The host's own, and that is the honest answer rather than a convenient
    // one: the CPU this process burns interpreting the guest *is* the guest's
    // processor time, near enough, and there is no separate accounting to take
    // it from. It carries the launcher's own work with it, which is real time
    // the guest's frame waited for too. Truncated to the guest's four-byte
    // clock_t, which wraps after about seventy-one minutes of CPU -- the same
    // wrap a 32-bit device had, and the reason every caller of this takes a
    // difference rather than reading it once.
    case 120: {
    if (sym == "_clock") {
        ret32(cpu, static_cast<uint32_t>(::clock()));
        return true;
    }
    }  // and on into case 121
    // CommonCrypto's one-shot digests. Whatever the guest is hashing, the
    // bytes are its own and the answer has to be the real one -- these turn up
    // in score submission, where a digest that does not match what the server
    // computes is indistinguishable from a digest that is not there.
    case 121: {
    if (sym.compare(0, 4, "_CC_") == 0) {
        struct Digest { const char* name; unsigned len; };
        static const Digest kDigests[] = {
            {"_CC_MD4", CC_MD4_DIGEST_LENGTH},
            {"_CC_MD5", CC_MD5_DIGEST_LENGTH},
            {"_CC_SHA1", CC_SHA1_DIGEST_LENGTH},
            {"_CC_SHA224", CC_SHA224_DIGEST_LENGTH},
            {"_CC_SHA256", CC_SHA256_DIGEST_LENGTH},
            {"_CC_SHA384", CC_SHA384_DIGEST_LENGTH},
            {"_CC_SHA512", CC_SHA512_DIGEST_LENGTH},
        };
        for (const Digest& d : kDigests) {
            if (sym != d.name) continue;
            uint32_t data = a.next(), len = a.next(), out = a.next();
            // A length the guest got wrong would otherwise read to the end of
            // the window; bound it the way every other guest buffer is.
            uint32_t end = memory.regionEnd(data);
            if (data && end > data && len > end - data) len = end - data;
            std::vector<uint8_t> digest(d.len, 0);
            const void* src = data ? static_cast<const void*>(memory.host(data))
                                   : static_cast<const void*>("");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            if (sym == "_CC_MD4") CC_MD4(src, len, digest.data());
            else if (sym == "_CC_MD5") CC_MD5(src, len, digest.data());
#pragma clang diagnostic pop
            else if (sym == "_CC_SHA1") CC_SHA1(src, len, digest.data());
            else if (sym == "_CC_SHA224") CC_SHA224(src, len, digest.data());
            else if (sym == "_CC_SHA256") CC_SHA256(src, len, digest.data());
            else if (sym == "_CC_SHA384") CC_SHA384(src, len, digest.data());
            else CC_SHA512(src, len, digest.data());
            if (out) memory.writeBytes(out, digest.data(), digest.size());
            ret32(cpu, out);
            return true;
        }
    }
    }  // and on into case 122

    // Keyed hashing, one shot. The algorithm arrives as CommonCrypto's own
    // enumeration, which is the host's too, so it travels as itself; the sizes
    // come from the same table because a caller that under-sizes its output
    // buffer would otherwise be written past.
    case 122: {
    if (sym == "_CCHmac") {
        uint32_t algo = a.next(), key = a.next(), key_len = a.next();
        uint32_t data = a.next(), data_len = a.next(), out = a.next();
        static const unsigned kLen[] = {
            CC_SHA1_DIGEST_LENGTH,   CC_MD5_DIGEST_LENGTH,
            CC_SHA256_DIGEST_LENGTH, CC_SHA384_DIGEST_LENGTH,
            CC_SHA512_DIGEST_LENGTH, CC_SHA224_DIGEST_LENGTH,
        };
        if (algo >= sizeof kLen / sizeof *kLen) return true;
        auto bound = [&](uint32_t p, uint32_t n) {
            uint32_t end = memory.regionEnd(p);
            return (p && end > p && n > end - p) ? end - p : n;
        };
        key_len = bound(key, key_len);
        data_len = bound(data, data_len);
        std::vector<uint8_t> digest(kLen[algo], 0);
        auto at = [&](uint32_t p) -> const void* {
            return p ? static_cast<const void*>(memory.host(p))
                     : static_cast<const void*>("");
        };
        CCHmac(algo, at(key), key_len, at(data), data_len, digest.data());
        if (out) memory.writeBytes(out, digest.data(), digest.size());
        return true;
    }
    }  // and on into case 123

    // The same HMAC in three calls, for a caller that streams what it signs.
    //
    // The context belongs to the caller and lives in guest memory. Its layout
    // is a plain array of words in the header -- no pointers, no sizes that
    // differ -- so the host's own CommonCrypto operates on the guest's bytes
    // where they sit, and a context started in one call is still the same
    // context in the next. That is the whole of what makes these three
    // bridgeable when the generator refused them: it could not know the
    // struct is layout-identical, and the header is where that is written.
    case 123: {
    if (sym == "_CCHmacInit" || sym == "_CCHmacUpdate" || sym == "_CCHmacFinal") {
        const uint32_t ctx = a.next();
        if (!range(ctx, sizeof(CCHmacContext))) return bail(sym.c_str());
        auto* c = reinterpret_cast<CCHmacContext*>(memory.host(ctx));
        auto bound = [&](uint32_t p, uint32_t n) {
            uint32_t end = memory.regionEnd(p);
            return (p && end > p && n > end - p) ? end - p : n;
        };
        if (sym == "_CCHmacInit") {
            uint32_t algo = a.next(), key = a.next(), key_len = a.next();
            key_len = bound(key, key_len);
            static const uint8_t kNothing = 0;
            CCHmacInit(c, algo, key ? memory.host(key) : &kNothing, key_len);
            // Remembered for CCHmacFinal, which is not told. In
            // CCHmacAlgorithm's order: SHA1, MD5, SHA256, SHA384, SHA512,
            // SHA224.
            static const uint32_t kLen[] = {
                CC_SHA1_DIGEST_LENGTH,   CC_MD5_DIGEST_LENGTH,
                CC_SHA256_DIGEST_LENGTH, CC_SHA384_DIGEST_LENGTH,
                CC_SHA512_DIGEST_LENGTH, CC_SHA224_DIGEST_LENGTH,
            };
            if (algo < sizeof kLen / sizeof *kLen) hmac_digest_len_[ctx] = kLen[algo];
            else hmac_digest_len_.erase(ctx);
        } else if (sym == "_CCHmacUpdate") {
            uint32_t data = a.next(), len = a.next();
            len = bound(data, len);
            if (data && len) CCHmacUpdate(c, memory.host(data), len);
        } else {
            uint32_t out = a.next();
            // Computed into room for the longest, and written at the length
            // of the algorithm the context was started with -- which is all
            // the caller's buffer is sized for. It used to be written at the
            // longest a digest can be, whatever was asked for, bounded only
            // by where the guest's region ends: a 20-byte SHA-1 digest and 44
            // zeros, and a buffer on the stack has the rest of the stack after
            // it. A guest that calls CCHmacFinal into a 20-byte local had the
            // zeros go over the saved registers above it, and returned to
            // address 0.
            //
            // A context this side never saw started -- one the guest copied
            // to fork the hash -- is taken to be SHA-1, the algorithm the
            // apps of this era sign with, and said once.
            uint8_t digest[CC_SHA512_DIGEST_LENGTH] = {};
            CCHmacFinal(c, digest);
            uint32_t want = CC_SHA1_DIGEST_LENGTH;
            if (auto it = hmac_digest_len_.find(ctx); it != hmac_digest_len_.end()) {
                want = it->second;
                hmac_digest_len_.erase(it);
            } else {
                static bool said = false;
                if (!said) {
                    said = true;
                    NSLog(@"ios32: CCHmacFinal on a context no CCHmacInit started here; "
                          @"written as SHA-1's %u bytes", want);
                }
            }
            const uint32_t room = out ? memory.regionEnd(out) - out : 0;
            const uint32_t n = room < want ? room : want;
            if (out && n) memory.writeBytes(out, digest, n);
        }
        return true;
    }
    }  // and on into case 124
    // Turning a password into a key, which is one call and four buffers.
    case 124: {
    if (sym == "_CCKeyDerivationPBKDF") {
        uint32_t algorithm = a.next(), password = a.next(), password_len = a.next();
        uint32_t salt = a.next(), salt_len = a.next(), prf = a.next();
        uint32_t rounds = a.next(), derived = a.next(), derived_len = a.next();
        auto bound = [&](uint32_t p, uint32_t n) {
            uint32_t end = memory.regionEnd(p);
            return (p && end > p && n > end - p) ? end - p : n;
        };
        password_len = bound(password, password_len);
        salt_len = bound(salt, salt_len);
        derived_len = bound(derived, derived_len);
        int rc = -1;
        if (derived && derived_len) {
            rc = CCKeyDerivationPBKDF(
                algorithm,
                password ? reinterpret_cast<const char*>(memory.host(password)) : "",
                password_len,
                salt ? reinterpret_cast<const uint8_t*>(memory.host(salt)) : nullptr,
                salt_len, prf, rounds,
                reinterpret_cast<uint8_t*>(memory.host(derived)), derived_len);
        }
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    }  // and on into case 125
    // Symmetric encryption in one call. Operation, algorithm and options are
    // CommonCrypto's own enumerations on both sides, so they travel as
    // themselves; only the four buffers have to be translated, and each is
    // bounded before it is handed over -- a length the guest got wrong would
    // otherwise be a read or a write past the end of guest memory made by the
    // host's own crypto library, several frames from anything that could name
    // it.
    case 125: {
    if (sym == "_CCCrypt") {
        uint32_t op = a.next(), alg = a.next(), options = a.next();
        uint32_t key = a.next(), key_len = a.next(), iv = a.next();
        uint32_t in = a.next(), in_len = a.next();
        uint32_t out = a.next(), out_room = a.next(), moved = a.next();
        if (!range(key, key_len) || !range(in, in_len) || !range(out, out_room)) {
            return bail(sym.c_str());
        }
        // The initialisation vector's length is the algorithm's block size,
        // which the caller does not pass; sixteen bytes covers every block
        // cipher CommonCrypto has, and a null one means the electronic
        // codebook mode that needs none.
        if (iv && !range(iv, 16)) return bail(sym.c_str());
        size_t got = 0;
        CCCryptorStatus st = CCCrypt(
            op, alg, options, memory.host(key), key_len, iv ? memory.host(iv) : nullptr,
            memory.host(in), in_len, memory.host(out), out_room, &got);
        if (moved && range(moved, 4)) memory.write<uint32_t>(moved, static_cast<uint32_t>(got));
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    }  // and on into case 126

    // ---- libxml2's pull parser
    //
    // Three of the staged apps step through a document with xmlTextReader, and
    // every one of them stopped at the first import.
    //
    // The generator refuses libxml2 and the note in tools/generate_bridges.py says
    // why: half of it would marshal and half of it hands back a `const
    // xmlChar *`, which is a host address the guest cannot hold. That is the
    // whole of the work here -- the reader itself travels as a token, the
    // integers travel as themselves, and the two string returns are copied
    // into the guest's own memory.
    case 126: {
    if (sym == "_xmlInitParser" || sym == "_xmlCleanupParser") {
        // Cleanup is deliberately not forwarded. It tears down process-wide
        // state -- the encoding handlers, the entity tables, the allocator's
        // own bookkeeping -- and this process is not the guest's alone: the
        // launcher runs one guest after another, and WebKit and Foundation
        // are libxml2 callers of their own. An app calling this at exit is
        // tidying up after itself in a process it does not own.
        if (sym == "_xmlInitParser") xmlInitParser();
        cpu.r[0] = 0;
        return true;
    }
    }  // and on into case 127
    case 127: {
    if (sym == "_xmlReaderForMemory") {
        const uint32_t buffer = a.next(), size = a.next();
        const uint32_t url = a.next(), encoding = a.next(), options = a.next();
        if (!range(buffer, size)) return bail(sym.c_str());
        // The buffer is the guest's and the reader keeps reading from it, so
        // it has to stay put for the reader's life -- which it does: it is
        // the guest's own allocation and the guest owns it until it frees it,
        // exactly as libxml2 documents for the native call.
        const std::string url_s = gstr(url), enc_s = gstr(encoding);
        xmlTextReaderPtr reader = xmlReaderForMemory(
            buffer ? reinterpret_cast<const char*>(memory.host(buffer)) : nullptr,
            static_cast<int>(size), url ? url_s.c_str() : nullptr,
            encoding ? enc_s.c_str() : nullptr, static_cast<int>(options));
        ret32(cpu, reader ? objc.opaqueHandle(reader) : 0);
        return true;
    }
    }  // and on into case 128
    case 128: {
    if (sym == "_xmlFreeTextReader") {
        auto reader = (xmlTextReaderPtr)objc.opaqueFor(a.next());
        if (reader) xmlFreeTextReader(reader);
        // Only once the reader is gone, since it read out of this.
        if (reader) xml_reader_buffers_.erase(reader);
        cpu.r[0] = 0;
        return true;
    }
    }  // and on into case 129
    case 129: {
    if (sym == "_xmlTextReaderRead" || sym == "_xmlTextReaderNodeType" ||
        sym == "_xmlTextReaderIsEmptyElement" ||
        sym == "_xmlTextReaderDepth" || sym == "_xmlTextReaderHasValue" ||
        sym == "_xmlTextReaderHasAttributes" ||
        sym == "_xmlTextReaderAttributeCount" || sym == "_xmlTextReaderNext" ||
        sym == "_xmlTextReaderIsValid") {
        auto reader = (xmlTextReaderPtr)objc.opaqueFor(a.next());
        int v = -1;
        if (reader) {
            if (sym == "_xmlTextReaderRead") v = xmlTextReaderRead(reader);
            else if (sym == "_xmlTextReaderNodeType") v = xmlTextReaderNodeType(reader);
            else if (sym == "_xmlTextReaderIsEmptyElement") v = xmlTextReaderIsEmptyElement(reader);
            else if (sym == "_xmlTextReaderDepth") v = xmlTextReaderDepth(reader);
            else if (sym == "_xmlTextReaderHasValue") v = xmlTextReaderHasValue(reader);
            else if (sym == "_xmlTextReaderHasAttributes") v = xmlTextReaderHasAttributes(reader);
            else if (sym == "_xmlTextReaderAttributeCount") v = xmlTextReaderAttributeCount(reader);
            else if (sym == "_xmlTextReaderNext") v = xmlTextReaderNext(reader);
            else v = xmlTextReaderIsValid(reader);
        }
        ret32(cpu, static_cast<uint32_t>(v));
        return true;
    }
    }  // and on into case 130
    // The two string returns, and the difference between them is who owns the
    // answer. A `Const` name belongs to the reader and is only good until the
    // next Read, so the guest gets a copy in a buffer kept per reader and
    // reused -- which is the same lifetime, expressed in the only way the
    // guest can be given one. A Value belongs to the caller and is freed with
    // xmlFree, so it comes out of the guest heap, where the guest's own free
    // can take it back.
    case 130: {
    if (sym == "_xmlTextReaderConstName" || sym == "_xmlTextReaderConstValue" ||
        sym == "_xmlTextReaderValue" || sym == "_xmlTextReaderName") {
        const uint32_t reader_handle = a.next();
        auto reader = (xmlTextReaderPtr)objc.opaqueFor(reader_handle);
        const bool owned = sym == "_xmlTextReaderValue" ||
                           sym == "_xmlTextReaderName";
        xmlChar* answer = nullptr;
        const xmlChar* borrowed = nullptr;
        if (reader) {
            if (sym == "_xmlTextReaderConstName") borrowed = xmlTextReaderConstName(reader);
            else if (sym == "_xmlTextReaderConstValue") borrowed = xmlTextReaderConstValue(reader);
            else if (sym == "_xmlTextReaderValue") answer = xmlTextReaderValue(reader);
            else answer = xmlTextReaderName(reader);
        }
        const char* text = owned ? reinterpret_cast<const char*>(answer)
                                 : reinterpret_cast<const char*>(borrowed);
        uint32_t at = 0;
        if (text) {
            const size_t n = strlen(text);
            if (owned) {
                at = heap_.alloc(static_cast<uint32_t>(n) + 1);
            } else {
                // One buffer per reader per call site, grown as needed. The
                // reader's own string dies at the next Read and so does this.
                auto& kept = xml_reader_strings_[reader_handle * 2 +
                                                 (sym == "_xmlTextReaderConstValue")];
                if (kept.room < n + 1) {
                    kept.at = heap_.alloc(static_cast<uint32_t>(n) + 1);
                    kept.room = kept.at ? static_cast<uint32_t>(n) + 1 : 0;
                }
                at = kept.at;
            }
            if (at) {
                memory.writeBytes(at, text, n);
                memory.write<uint8_t>(at + static_cast<uint32_t>(n), 0);
            }
        }
        if (answer) xmlFree(answer);
        ret32(cpu, at);
        return true;
    }
    }  // and on into case 131
    case 131: {
    if (sym == "_xmlStrEqual" || sym == "_xmlStrcmp") {
        const std::string x = gstr(a.next()), y = gstr(a.next());
        // xmlStrEqual answers 1 for equal; xmlStrcmp answers the difference.
        ret32(cpu, sym == "_xmlStrEqual" ? (x == y ? 1u : 0u)
                                         : static_cast<uint32_t>(x.compare(y)));
        return true;
    }
    }  // and on into case 132
    case 132: {
    if (sym == "_xmlDetectCharEncoding" || sym == "_xmlParseCharEncoding") {
        if (sym == "_xmlDetectCharEncoding") {
            const uint32_t p = a.next(), n = a.next();
            if (!range(p, n)) return bail(sym.c_str());
            ret32(cpu, static_cast<uint32_t>(xmlDetectCharEncoding(
                           p ? reinterpret_cast<const unsigned char*>(memory.host(p))
                             : nullptr,
                           static_cast<int>(n))));
        } else {
            const std::string name = gstr(a.next());
            ret32(cpu, static_cast<uint32_t>(
                           xmlParseCharEncoding(name.empty() ? nullptr : name.c_str())));
        }
        return true;
    }
    }  // and on into case 133

    // The same encryption a piece at a time, which is what CCCryptorCreate is
    // for -- and what nothing here answered. The generator refuses both of
    // these because the last argument is `size_t *`: it is four bytes in the
    // guest and eight here, so it cannot be handed over as the guest's own
    // address, and nothing in the signature says whether it is one value or an
    // array of them. It is one value, and the header is where that is written,
    // which is the same reason the HMAC three above are here.
    //
    // Without them a guest creates a cryptor and then has no way to put
    // anything through it: CCCryptorCreate, CCCryptorRelease, CCCryptorReset
    // and CCCryptorGetOutputLength were all answered and the two that do the
    // work were not.
    case 133: {
    if (sym == "_CCCryptorUpdate" || sym == "_CCCryptorFinal") {
        // The cryptor travels as a handle, because that is what the generated
        // CCCryptorCreate wrote into the guest's slot.
        auto cryptor = (CCCryptorRef)objc.objectFor(a.next());
        uint32_t in = 0, in_len = 0;
        if (sym == "_CCCryptorUpdate") {
            in = a.next();
            in_len = a.next();
            if (!range(in, in_len)) return bail(sym.c_str());
        }
        uint32_t out = a.next(), out_room = a.next(), moved = a.next();
        if (!range(out, out_room)) return bail(sym.c_str());
        if (!cryptor) {
            ret32(cpu, kCCParamError);
            return true;
        }
        size_t got = 0;
        CCCryptorStatus st =
            sym == "_CCCryptorUpdate"
                ? CCCryptorUpdate(cryptor, in ? memory.host(in) : nullptr, in_len,
                                  out ? memory.host(out) : nullptr, out_room, &got)
                : CCCryptorFinal(cryptor, out ? memory.host(out) : nullptr,
                                 out_room, &got);
        if (moved && range(moved, 4)) {
            memory.write<uint32_t>(moved, static_cast<uint32_t>(got));
        }
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    }  // and on into case 134

    // RFC 3394 key wrapping: a key encrypted under another key, which is how
    // a keychain item's own key travels. Four entry points and two constants,
    // which a guest imports together, and the generator refuses the four for
    // the same `size_t *` reason as the two above.
    //
    // The initialisation vector is the caller's and its length is passed, so
    // unlike CCCrypt above there is nothing to assume about it: the default is
    // the six bytes CCrfc3394_iv names, and a caller that passes its own says
    // how many.
    case 134: {
    if (sym == "_CCSymmetricKeyWrap" || sym == "_CCSymmetricKeyUnwrap") {
        uint32_t algorithm = a.next(), iv = a.next(), iv_len = a.next();
        uint32_t kek = a.next(), kek_len = a.next();
        uint32_t raw = a.next(), raw_len = a.next();
        uint32_t out = a.next(), out_room_at = a.next();
        if (!range(iv, iv_len) || !range(kek, kek_len) || !range(raw, raw_len)) {
            return bail(sym.c_str());
        }
        // The room is in-out: the caller says how much it has and the callee
        // says how much it used, through the same four guest bytes.
        if (!out_room_at || !range(out_room_at, 4)) return bail(sym.c_str());
        size_t room = memory.read<uint32_t>(out_room_at);
        if (!range(out, static_cast<uint32_t>(room))) return bail(sym.c_str());
        int st = sym == "_CCSymmetricKeyWrap"
                     ? CCSymmetricKeyWrap(algorithm, memory.host(iv), iv_len,
                                          memory.host(kek), kek_len, memory.host(raw),
                                          raw_len, memory.host(out), &room)
                     : CCSymmetricKeyUnwrap(algorithm, memory.host(iv), iv_len,
                                            memory.host(kek), kek_len,
                                            memory.host(raw), raw_len,
                                            memory.host(out), &room);
        memory.write<uint32_t>(out_room_at, static_cast<uint32_t>(room));
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    }  // and on into case 135
    case 135: {
    if (sym == "_CCSymmetricWrappedSize" || sym == "_CCSymmetricUnwrappedSize") {
        uint32_t algorithm = a.next(), len = a.next();
        const size_t n = sym == "_CCSymmetricWrappedSize"
                             ? CCSymmetricWrappedSize(algorithm, len)
                             : CCSymmetricUnwrappedSize(algorithm, len);
        ret32(cpu, static_cast<uint32_t>(n));
        return true;
    }
    }  // and on into case 136

    // The same digests fed a piece at a time. The context the guest allocated
    // is worked on where it lies: CommonCrypto's context structs are all
    // CC_LONG and CC_LONG64 members, so they occupy the same bytes in the
    // same order on both sides, and a context copied in and out instead would
    // have to be copied on every call to stay in step.
    //
    // The nine names are written out rather than parsed out of the symbol, and
    // that is worth the four lines. Three of them -- the SHA-1 set, which six
    // of the twenty-six staged apps import -- were reported as unanswered by
    // the census (tools/census.py) while this bridge was answering them
    // correctly, because tools/census.py looks for a name in a string literal
    // and this block used to compose the name it answered at run time out of a
    // prefix and a suffix. A work queue that lists nine entry points somebody
    // has already written is a queue somebody writes twice.
    //
    // It also settles what happens to a digest this does not have: the suffix
    // test alone claimed every `_CC_*_Init` in CommonCrypto, so `_CC_SHA512_Init`
    // fell through the three algorithms below and out of the bottom of the
    // block -- answered by nothing, but only by accident of there being no
    // fourth branch. Now the guard says which nine, and anything else reaches
    // the unimplemented-import trap that names it.
    case 136: {
    static const char* const kIncrementalDigests[] = {
        "_CC_MD5_Init",    "_CC_MD5_Update",    "_CC_MD5_Final",
        "_CC_SHA1_Init",   "_CC_SHA1_Update",   "_CC_SHA1_Final",
        "_CC_SHA256_Init", "_CC_SHA256_Update", "_CC_SHA256_Final",
        "_CC_SHA224_Init", "_CC_SHA224_Update", "_CC_SHA224_Final",
        "_CC_SHA384_Init", "_CC_SHA384_Update", "_CC_SHA384_Final",
        "_CC_SHA512_Init", "_CC_SHA512_Update", "_CC_SHA512_Final",
        // And the two old ones four apps of the 1,346 still hash with. Their
        // contexts are 32-bit words and bytes, the same on both sides.
        "_CC_MD2_Init",    "_CC_MD2_Update",    "_CC_MD2_Final",
        "_CC_MD4_Init",    "_CC_MD4_Update",    "_CC_MD4_Final",
    };
    bool incremental_digest = false;
    for (const char* name : kIncrementalDigests) {
        if (sym.str() == name) incremental_digest = true;
    }
    if (incremental_digest) {
        const std::string body = sym.substr(4);
        const std::string algo = body.substr(0, body.find('_'));
        const std::string op = body.substr(body.find('_') + 1);
        // Final is the one of the three that does not lead with the context:
        // it is CC_SHA1_Final(md, ctx). Taking the first argument as the
        // context for all three handed CommonCrypto the guest's twenty-byte
        // digest buffer to finalise into -- and finalising writes a `num`
        // field ninety-two bytes in, seventy-two bytes past the end of that
        // buffer and into the saved registers behind it, where a pointer
        // spilled there comes back zero.
        uint32_t out_addr = op == "Final" ? a.next() : 0;
        uint32_t ctx_addr = a.next();
        void* ctx = ctx_addr ? memory.host(ctx_addr) : nullptr;
        if (!ctx) {
            ret32(cpu, 0);
            return true;
        }
        // The digest length doubles as the output size Final writes. The
        // context length is checked as well, because all three of these have
        // the host's crypto library writing into guest memory through a
        // pointer the guest chose, and the struct it writes is larger than the
        // digest a caller sizes its frame for.
        auto run = [&](auto init, auto update, auto final_fn, unsigned len,
                       uint32_t ctx_len) {
            if (!range(ctx_addr, ctx_len)) return bail(sym.c_str());
            if (op == "Init") {
                init(ctx);
            } else if (op == "Update") {
                uint32_t data = a.next(), n = a.next();
                uint32_t end = memory.regionEnd(data);
                if (data && end > data && n > end - data) n = end - data;
                update(ctx,
                       data ? static_cast<const void*>(memory.host(data))
                            : static_cast<const void*>(""),
                       n);
            } else {
                std::vector<uint8_t> digest(len, 0);
                final_fn(digest.data(), ctx);
                if (out_addr) {
                    if (!range(out_addr, len)) return bail(sym.c_str());
                    memory.writeBytes(out_addr, digest.data(), digest.size());
                }
            }
            ret32(cpu, 1);
            return true;
        };
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        if (algo == "MD2") {
            return run([](void* c) { CC_MD2_Init((CC_MD2_CTX*)c); },
                       [](void* c, const void* d, uint32_t n) { CC_MD2_Update((CC_MD2_CTX*)c, d, n); },
                       [](uint8_t* o, void* c) { CC_MD2_Final(o, (CC_MD2_CTX*)c); },
                       CC_MD2_DIGEST_LENGTH, sizeof(CC_MD2_CTX));
        }
        if (algo == "MD4") {
            return run([](void* c) { CC_MD4_Init((CC_MD4_CTX*)c); },
                       [](void* c, const void* d, uint32_t n) { CC_MD4_Update((CC_MD4_CTX*)c, d, n); },
                       [](uint8_t* o, void* c) { CC_MD4_Final(o, (CC_MD4_CTX*)c); },
                       CC_MD4_DIGEST_LENGTH, sizeof(CC_MD4_CTX));
        }
#pragma clang diagnostic pop
        if (algo == "MD5") {
            return run([](void* c) { CC_MD5_Init((CC_MD5_CTX*)c); },
                       [](void* c, const void* d, uint32_t n) {
                           CC_MD5_Update((CC_MD5_CTX*)c, d, n);
                       },
                       [](uint8_t* o, void* c) { CC_MD5_Final(o, (CC_MD5_CTX*)c); },
                       CC_MD5_DIGEST_LENGTH, sizeof(CC_MD5_CTX));
        }
        if (algo == "SHA1") {
            return run([](void* c) { CC_SHA1_Init((CC_SHA1_CTX*)c); },
                       [](void* c, const void* d, uint32_t n) {
                           CC_SHA1_Update((CC_SHA1_CTX*)c, d, n);
                       },
                       [](uint8_t* o, void* c) { CC_SHA1_Final(o, (CC_SHA1_CTX*)c); },
                       CC_SHA1_DIGEST_LENGTH, sizeof(CC_SHA1_CTX));
        }
        if (algo == "SHA256") {
            return run([](void* c) { CC_SHA256_Init((CC_SHA256_CTX*)c); },
                       [](void* c, const void* d, uint32_t n) {
                           CC_SHA256_Update((CC_SHA256_CTX*)c, d, n);
                       },
                       [](uint8_t* o, void* c) { CC_SHA256_Final(o, (CC_SHA256_CTX*)c); },
                       CC_SHA256_DIGEST_LENGTH, sizeof(CC_SHA256_CTX));
        }
        // SHA-224 shares SHA-256's context and SHA-384 SHA-512's, whose
        // members are all CC_LONG64 -- the same bytes on both sides too.
        if (algo == "SHA224") {
            return run([](void* c) { CC_SHA224_Init((CC_SHA256_CTX*)c); },
                       [](void* c, const void* d, uint32_t n) {
                           CC_SHA224_Update((CC_SHA256_CTX*)c, d, n);
                       },
                       [](uint8_t* o, void* c) { CC_SHA224_Final(o, (CC_SHA256_CTX*)c); },
                       CC_SHA224_DIGEST_LENGTH, sizeof(CC_SHA256_CTX));
        }
        if (algo == "SHA384") {
            return run([](void* c) { CC_SHA384_Init((CC_SHA512_CTX*)c); },
                       [](void* c, const void* d, uint32_t n) {
                           CC_SHA384_Update((CC_SHA512_CTX*)c, d, n);
                       },
                       [](uint8_t* o, void* c) { CC_SHA384_Final(o, (CC_SHA512_CTX*)c); },
                       CC_SHA384_DIGEST_LENGTH, sizeof(CC_SHA512_CTX));
        }
        if (algo == "SHA512") {
            return run([](void* c) { CC_SHA512_Init((CC_SHA512_CTX*)c); },
                       [](void* c, const void* d, uint32_t n) {
                           CC_SHA512_Update((CC_SHA512_CTX*)c, d, n);
                       },
                       [](uint8_t* o, void* c) { CC_SHA512_Final(o, (CC_SHA512_CTX*)c); },
                       CC_SHA512_DIGEST_LENGTH, sizeof(CC_SHA512_CTX));
        }
    }
    }  // and on into case 137

    // Seconds since the epoch, in the guest's four bytes. It answers through
    // the pointer as well as the return value because callers use both, and
    // the commonest caller of all is seeding the random number generator --
    // an app that cannot get the time gets the same game every launch.
    case 137: {
    if (sym == "_time") {
        uint32_t out = a.next();
        uint32_t now = static_cast<uint32_t>(::time(nullptr));
        if (out) memory.write<uint32_t>(out, now);
        ret32(cpu, now);
        return true;
    }
    }  // and on into case 138
    // ---- zlib's stream interface
    //
    // The generator refuses all of it -- see docs/generated_bridges_refused.txt --
    // because a z_stream is the guest's own struct: fourteen words it fills in
    // and reads back, laid out for a 32-bit pointer, and no signature says how
    // much of it to copy or when. So the shape is written out here and a host
    // stream is kept beside each guest one, keyed on its address.
    //
    // A guest may unpack its loading screen through this.
    // Guest field offsets, in the order zlib declares them.
    case 138: {
    enum : uint32_t {
        kZNextIn = 0, kZAvailIn = 4, kZTotalIn = 8,
        kZNextOut = 12, kZAvailOut = 16, kZTotalOut = 20,
        kZMsg = 24, kZState = 28, kZDataType = 44, kZAdler = 48, kZSize = 56,
    };

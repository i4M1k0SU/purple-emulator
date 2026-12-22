// Part of core/src/bridge/cg_bridge.mm: CgBridge::foundation()'s chain, second half: property lists, calendars, SecureTransport, vImage, vDSP and CFDictionary.
    // A property list read from a stream the guest opened, with the format
    // and any error string handed back through its out-parameters.
    if (sym == "_CFPropertyListCreateFromStream") {
        a.u();  // allocator
        auto stream = static_cast<CFReadStreamRef>(obj(a.u()));
        const uint32_t length = a.u(), option = a.u(), format_out = a.u(), error_out = a.u();
        CFPropertyListFormat format = kCFPropertyListXMLFormat_v1_0;
        CFStringRef error = nullptr;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        CFPropertyListRef pl = stream ? CFPropertyListCreateFromStream(nullptr, stream, length,
                                                                       option, &format, &error)
                                      : nullptr;
#pragma clang diagnostic pop
        if (format_out && memory.regionEnd(format_out) >= uint64_t(format_out) + 4)
            memory.write<uint32_t>(format_out, static_cast<uint32_t>(format));
        if (error_out && memory.regionEnd(error_out) >= uint64_t(error_out) + 4)
            memory.write<uint32_t>(error_out, error ? objc.handleFor((void*)error) : 0);
        give((void*)pl);
        return true;
    }
    // A CFGregorianDate by value is sixteen bytes in r0-r3 -- an SInt32 year,
    // four SInt8s, and the seconds as a double at offset 8 -- and the unit
    // flags follow on the stack.
    if (sym == "_CFGregorianDateIsValid") {
        uint32_t w[4];
        for (uint32_t& v : w) v = a.u();
        const CFOptionFlags flags = a.u();
        CFGregorianDate g{};
        g.year = static_cast<int32_t>(w[0]);
        g.month = static_cast<int8_t>(w[1] & 0xFF);
        g.day = static_cast<int8_t>((w[1] >> 8) & 0xFF);
        g.hour = static_cast<int8_t>((w[1] >> 16) & 0xFF);
        g.minute = static_cast<int8_t>((w[1] >> 24) & 0xFF);
        const uint64_t bits = w[2] | (static_cast<uint64_t>(w[3]) << 32);
        memcpy(&g.second, &bits, 8);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ret(CFGregorianDateIsValid(g, flags) ? 1 : 0);
#pragma clang diagnostic pop
        return true;
    }
    // (calendar, time, components, int*...): one pointer per letter of the
    // component string, on the stack after the time. Decomposed one letter at
    // a time, which the real one allows and which keeps the variadic call to
    // one argument.
    if (sym == "_CFCalendarDecomposeAbsoluteTime") {
        auto cal = static_cast<CFCalendarRef>(obj(a.u()));
        const uint64_t lo = a.u();
        const uint64_t bits = lo | (static_cast<uint64_t>(a.u()) << 32);
        CFAbsoluteTime at;
        memcpy(&at, &bits, 8);
        std::string desc;
        for (uint32_t p = a.u(); p && memory.regionEnd(p) > p && desc.size() < 32; ++p) {
            const char ch = static_cast<char>(memory.read<uint8_t>(p));
            if (!ch) break;
            desc += ch;
        }
        bool ok = cal != nullptr;
        for (char c : desc) {
            const uint32_t out = a.u();
            const char one[2] = {c, 0};
            int v = 0;
            ok = ok && CFCalendarDecomposeAbsoluteTime(cal, at, one, &v);
            if (ok && out && memory.regionEnd(out) >= uint64_t(out) + 4)
                memory.write<uint32_t>(out, static_cast<uint32_t>(v));
        }
        ret(ok ? 1 : 0);
        return true;
    }
    // ---- CGFunction, whose evaluator is guest code
    //
    // (info, domain dimension, domain, range dimension, range, callbacks):
    // the last two on the stack. The domain and range are CGFloats, four bytes
    // here; the evaluator is handed the inputs and fills the outputs in the
    // guest's own floats, in a buffer of the record's, and they are widened
    // back for CoreGraphics.
    if (sym == "_CGFunctionCreate") {
        const uint32_t info = a.u(), dd = a.u(), domain = a.u(), rd = a.u();
        const uint32_t range = a.u(), callbacks = a.u();
        auto floats = [&](uint32_t at, uint32_t n, std::vector<CGFloat>* out) {
            out->clear();
            if (!at || memory.regionEnd(at) < uint64_t(at) + n * 4ull) return false;
            for (uint32_t i = 0; i < n; ++i) {
                float f;
                const uint32_t bits = memory.read<uint32_t>(at + i * 4);
                memcpy(&f, &bits, 4);
                out->push_back(f);
            }
            return true;
        };
        if (dd > 64 || rd > 64 || !callbacks || memory.regionEnd(callbacks) < uint64_t(callbacks) + 12) {
            ret(0);
            return true;
        }
        std::vector<CGFloat> d, r;
        floats(domain, 2 * dd, &d);
        const bool has_range = floats(range, 2 * rd, &r);
        cg_functions_.push_back({&objc, memory.read<uint32_t>(callbacks + 4),
                                 memory.read<uint32_t>(callbacks + 8), info, dd, rd,
                                 objc.allocGuest((dd + rd) * 4 + 16)});
        static const CGFunctionCallbacks kHost = {
            0,
            [](void* i, const CGFloat* in, CGFloat* out) {
                auto* f = static_cast<GuestCGFunction*>(i);
                GuestMemory& gm = f->bridge->memory();
                if (!f->evaluate || !f->scratch) return;
                for (uint32_t k = 0; k < f->dd; ++k) {
                    const float v = static_cast<float>(in[k]);
                    uint32_t bits;
                    memcpy(&bits, &v, 4);
                    gm.write<uint32_t>(f->scratch + k * 4, bits);
                }
                const uint32_t outs = f->scratch + f->dd * 4;
                for (uint32_t k = 0; k < f->rd; ++k) gm.write<uint32_t>(outs + k * 4, 0);
                std::string why;
                if (!f->bridge->callGuestPointer(f->evaluate, {f->info, f->scratch, outs}, {},
                                          nullptr, &why)) {
                    NSLog(@"ios32: a CGFunction's evaluator FAILED: %s", why.c_str());
                    return;
                }
                for (uint32_t k = 0; k < f->rd; ++k) {
                    const uint32_t bits = gm.read<uint32_t>(outs + k * 4);
                    float v;
                    memcpy(&v, &bits, 4);
                    out[k] = v;
                }
            },
            [](void* i) {
                auto* f = static_cast<GuestCGFunction*>(i);
                if (!f->release) return;
                std::string why;
                f->bridge->callGuestPointer(f->release, {f->info}, {}, nullptr, &why);
            },
        };
        give((void*)CGFunctionCreate(&cg_functions_.back(), dd, d.data(), rd,
                                     has_range ? r.data() : nullptr, &kHost));
        return true;
    }

    // ---- SecureTransport's I/O, which is guest code
    //
    // SSLSetIOFuncs hands over two guest functions and SSLSetConnection the
    // word they are called with; SecureTransport calls the pair from inside
    // the handshake, a read or a write. What it is given as the connection is
    // a record of this side's, which knows both functions and the guest's own
    // word, and the bytes go through a guest buffer each way because a guest
    // function can only write into guest memory. size_t is four bytes here.
    auto sslRecord = [&](uint32_t ctx) -> GuestSsl* {
        void* c = objc.tokenFor(ctx);
        if (!c) return nullptr;
        auto it = ssl_records_.find(c);
        if (it == ssl_records_.end()) it = ssl_records_.emplace(c, GuestSsl{&objc, 0, 0, 0}).first;
        // A context at an address an earlier one had is a different context:
        // what SecureTransport holds as its connection says whether this
        // record is the one it was given.
        SSLConnectionRef held = nullptr;
        SSLGetConnection((SSLContextRef)c, &held);
        if (held != &it->second) {
            it->second = GuestSsl{&objc, 0, 0, 0};
            SSLSetConnection((SSLContextRef)c, &it->second);
        }
        return &it->second;
    };
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (sym == "_SSLSetIOFuncs") {
        const uint32_t ctx = a.u(), rd = a.u(), wr = a.u();
        GuestSsl* s = sslRecord(ctx);
        if (!s) { ret(static_cast<uint32_t>(errSecParam)); return true; }
        s->read_fn = rd;
        s->write_fn = wr;
        ret(static_cast<uint32_t>(SSLSetIOFuncs(
            (SSLContextRef)objc.tokenFor(ctx),
            [](SSLConnectionRef c, void* data, size_t* len) -> OSStatus {
                return GuestSsl::io(static_cast<GuestSsl*>(const_cast<void*>(c)), data, len, true);
            },
            [](SSLConnectionRef c, const void* data, size_t* len) -> OSStatus {
                return GuestSsl::io(static_cast<GuestSsl*>(const_cast<void*>(c)),
                                    const_cast<void*>(data), len, false);
            })));
        return true;
    }
    if (sym == "_SSLSetConnection") {
        const uint32_t ctx = a.u(), conn = a.u();
        GuestSsl* s = sslRecord(ctx);
        if (!s) { ret(static_cast<uint32_t>(errSecParam)); return true; }
        s->conn = conn;
        ret(0);
        return true;
    }
    if (sym == "_SSLGetConnection") {
        const uint32_t ctx = a.u(), out = a.u();
        GuestSsl* s = sslRecord(ctx);
        if (out && memory.regionEnd(out) >= uint64_t(out) + 4) memory.write<uint32_t>(out, s ? s->conn : 0);
        ret(s ? 0 : static_cast<uint32_t>(errSecParam));
        return true;
    }
    if (sym == "_SSLRead" || sym == "_SSLWrite") {
        const uint32_t ctx = a.u(), data = a.u(), len = a.u(), processed = a.u();
        auto c = (SSLContextRef)(objc.tokenFor(ctx));
        size_t moved = 0;
        OSStatus st = errSecParam;
        if (c && (!len || memory.regionEnd(data) >= uint64_t(data) + len)) {
            st = sym == "_SSLRead" ? SSLRead(c, len ? memory.host(data) : nullptr, len, &moved)
                                   : SSLWrite(c, len ? memory.host(data) : nullptr, len, &moved);
        }
        if (processed && memory.regionEnd(processed) >= uint64_t(processed) + 4)
            memory.write<uint32_t>(processed, static_cast<uint32_t>(moved));
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // What a session settled on and is in, and the suites it could offer:
    // enums are words on both sides, an SSLCipherSuite is two bytes on iOS,
    // and a count is a size_t, four bytes here.
    if (sym == "_SSLGetNegotiatedProtocolVersion" || sym == "_SSLGetSessionState" ||
        sym == "_SSLGetNumberSupportedCiphers") {
        const uint32_t ctx = a.u(), out = a.u();
        auto c = (SSLContextRef)(objc.tokenFor(ctx));
        OSStatus st = errSecParam;
        uint32_t v = 0;
        if (c && sym == "_SSLGetNegotiatedProtocolVersion") {
            SSLProtocol p = kSSLProtocolUnknown;
            st = SSLGetNegotiatedProtocolVersion(c, &p);
            v = static_cast<uint32_t>(p);
        } else if (c && sym == "_SSLGetSessionState") {
            SSLSessionState state = kSSLIdle;
            st = SSLGetSessionState(c, &state);
            v = static_cast<uint32_t>(state);
        } else if (c) {
            size_t n = 0;
            st = SSLGetNumberSupportedCiphers(c, &n);
            v = static_cast<uint32_t>(n);
        }
        if (out && memory.regionEnd(out) >= uint64_t(out) + 4) memory.write<uint32_t>(out, v);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_SSLGetSupportedCiphers") {
        const uint32_t ctx = a.u(), out = a.u(), n_at = a.u();
        auto c = (SSLContextRef)(objc.tokenFor(ctx));
        const uint32_t room = n_at && memory.regionEnd(n_at) >= uint64_t(n_at) + 4 ? memory.read<uint32_t>(n_at) : 0;
        std::vector<SSLCipherSuite> suites(room);
        size_t n = room;
        const OSStatus st = c && room ? SSLGetSupportedCiphers(c, suites.data(), &n) : errSecParam;
        if (st == noErr && out && memory.regionEnd(out) >= uint64_t(out) + sizeof(SSLCipherSuite) * n) {
            for (size_t i = 0; i < n; ++i)
                memory.write<uint16_t>(out + 2 * static_cast<uint32_t>(i), static_cast<uint16_t>(suites[i]));
            memory.write<uint32_t>(n_at, static_cast<uint32_t>(n));
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_SSLGetBufferedReadSize") {
        const uint32_t ctx = a.u(), out = a.u();
        auto c = (SSLContextRef)(objc.tokenFor(ctx));
        size_t n = 0;
        const OSStatus st = c ? SSLGetBufferedReadSize(c, &n) : errSecParam;
        if (out && memory.regionEnd(out) >= uint64_t(out) + 4) memory.write<uint32_t>(out, static_cast<uint32_t>(n));
        ret(static_cast<uint32_t>(st));
        return true;
    }
#pragma clang diagnostic pop

    // ---- vImage over the guest's own pixels
    //
    // A vImage_Buffer is four words here -- data, height, width, rowBytes --
    // and four eight-byte fields on the host; the pixels are the guest's and
    // are worked on where they are.
    auto vbuf = [&](uint32_t at, vImage_Buffer* out) {
        if (!at || memory.regionEnd(at) < uint64_t(at) + 16) return false;
        const uint32_t data = memory.read<uint32_t>(at), h = memory.read<uint32_t>(at + 4);
        const uint32_t w = memory.read<uint32_t>(at + 8), rb = memory.read<uint32_t>(at + 12);
        if (!data || memory.regionEnd(data) < uint64_t(data) + uint64_t(h) * rb) return false;
        *out = {memory.host(data), h, w, rb};
        return true;
    };
    if (sym == "_vImageBoxConvolve_ARGB8888" || sym == "_vImageMatrixMultiply_ARGB8888") {
        const uint32_t src = a.u(), dst = a.u();
        vImage_Buffer s{}, d{};
        const bool box = sym == "_vImageBoxConvolve_ARGB8888";
        if (box) {
            const uint32_t temp = a.u(), ox = a.u(), oy = a.u(), kh = a.u(), kw = a.u();
            const uint32_t bg = a.u(), flags = a.u();
            // Asking for the temporary buffer's size takes no destination.
            const bool sizing = flags & kvImageGetTempBufferSize;
            if (!vbuf(src, &s) || (!sizing && !vbuf(dst, &d))) {
                ret(static_cast<uint32_t>(kvImageNullPointerArgument));
                return true;
            }
            if (sizing) d = s;
            const uint8_t* fill = bg && memory.regionEnd(bg) >= uint64_t(bg) + 4 ? memory.host(bg) : nullptr;
            void* scratch = temp && memory.isMapped(temp) ? memory.host(temp) : nullptr;
            ret(static_cast<uint32_t>(vImageBoxConvolve_ARGB8888(&s, &d, scratch, ox, oy, kh, kw,
                                                                 fill, flags)));
            return true;
        }
        const uint32_t matrix = a.u(), divisor = a.u(), pre = a.u(), post = a.u(), flags = a.u();
        if (!vbuf(src, &s) || !vbuf(dst, &d) || memory.regionEnd(matrix) < uint64_t(matrix) + 32) {
            ret(static_cast<uint32_t>(kvImageNullPointerArgument));
            return true;
        }
        auto ptr = [&](uint32_t at, uint32_t bytes) -> void* {
            return at && memory.regionEnd(at) >= uint64_t(at) + bytes ? memory.host(at) : nullptr;
        };
        ret(static_cast<uint32_t>(vImageMatrixMultiply_ARGB8888(
            &s, &d, static_cast<const int16_t*>(ptr(matrix, 32)), static_cast<int32_t>(divisor),
            static_cast<const int16_t*>(ptr(pre, 8)), static_cast<const int32_t*>(ptr(post, 16)),
            flags)));
        return true;
    }

    // A histogram per channel: four guest pointers to 256 counts each, and a
    // count is an unsigned long, four bytes here.
    // A quarter turn, a scale and the tent blur, over the guest's buffers;
    // a temporary buffer is the guest's too, or vImage's own when null.
    if (sym == "_vImageRotate90_ARGB8888" || sym == "_vImageScale_ARGB8888" || sym == "_vImageTentConvolve_ARGB8888" ||
        sym == "_vImageTentConvolve_Planar8") {
        const uint32_t src = a.u(), dst = a.u();
        vImage_Buffer s{}, d{};
        const bool have = vbuf(src, &s);
        if (sym == "_vImageRotate90_ARGB8888") {
            const uint8_t turn = static_cast<uint8_t>(a.u());
            const uint32_t bg = a.u(), flags = a.u();
            if (!have || !vbuf(dst, &d)) { ret(static_cast<uint32_t>(kvImageNullPointerArgument)); return true; }
            const uint8_t* fill = bg && memory.regionEnd(bg) >= uint64_t(bg) + 4 ? memory.host(bg) : nullptr;
            uint8_t black[4] = {0, 0, 0, 0};
            ret(static_cast<uint32_t>(vImageRotate90_ARGB8888(&s, &d, turn, fill ? fill : black, flags)));
            return true;
        }
        const uint32_t temp = a.u();
        void* scratch = temp && memory.isMapped(temp) ? memory.host(temp) : nullptr;
        if (sym == "_vImageScale_ARGB8888") {
            const uint32_t flags = a.u();
            const bool sizing = flags & kvImageGetTempBufferSize;
            if (!have || (!sizing && !vbuf(dst, &d))) { ret(static_cast<uint32_t>(kvImageNullPointerArgument)); return true; }
            if (sizing && !vbuf(dst, &d)) d = s;
            ret(static_cast<uint32_t>(vImageScale_ARGB8888(&s, &d, scratch, flags)));
            return true;
        }
        const uint32_t ox = a.u(), oy = a.u(), kh = a.u(), kw = a.u();
        const bool planar = sym == "_vImageTentConvolve_Planar8";
        const uint32_t bg = a.u(), flags = a.u();
        const bool sizing = flags & kvImageGetTempBufferSize;
        if (!have || (!sizing && !vbuf(dst, &d))) { ret(static_cast<uint32_t>(kvImageNullPointerArgument)); return true; }
        if (sizing && !vbuf(dst, &d)) d = s;
        if (planar) {
            ret(static_cast<uint32_t>(vImageTentConvolve_Planar8(&s, &d, scratch, ox, oy, kh, kw, static_cast<Pixel_8>(bg), flags)));
            return true;
        }
        const uint8_t* fill = bg && memory.regionEnd(bg) >= uint64_t(bg) + 4 ? memory.host(bg) : nullptr;
        ret(static_cast<uint32_t>(vImageTentConvolve_ARGB8888(&s, &d, scratch, ox, oy, kh, kw, fill, flags)));
        return true;
    }
    // The rest of vImage the survey found, each over the guest's buffers in
    // the same way: the channel permute a guest swizzles its textures with, the
    // planar blur and histogram, the convolution and rotation, and
    // premultiplying both ways.
    if (sym == "_vImagePermuteChannels_ARGB8888") {
        const uint32_t src = a.u(), dst = a.u(), map = a.u(), flags = a.u();
        vImage_Buffer s{}, d{};
        if (!vbuf(src, &s) || !vbuf(dst, &d) || !map || memory.regionEnd(map) < uint64_t(map) + 4) {
            ret(static_cast<uint32_t>(kvImageNullPointerArgument));
            return true;
        }
        ret(static_cast<uint32_t>(vImagePermuteChannels_ARGB8888(&s, &d, memory.host(map), flags)));
        return true;
    }
    if (sym == "_vImagePremultiplyData_RGBA8888" || sym == "_vImagePremultiplyData_ARGB8888" ||
        sym == "_vImageUnpremultiplyData_ARGB8888" || sym == "_vImageUnpremultiplyData_RGBA8888") {
        const uint32_t src = a.u(), dst = a.u(), flags = a.u();
        vImage_Buffer s{}, d{};
        if (!vbuf(src, &s) || !vbuf(dst, &d)) {
            ret(static_cast<uint32_t>(kvImageNullPointerArgument));
            return true;
        }
        const vImage_Error st =
            sym == "_vImagePremultiplyData_RGBA8888"     ? vImagePremultiplyData_RGBA8888(&s, &d, flags)
            : sym == "_vImagePremultiplyData_ARGB8888"   ? vImagePremultiplyData_ARGB8888(&s, &d, flags)
            : sym == "_vImageUnpremultiplyData_ARGB8888" ? vImageUnpremultiplyData_ARGB8888(&s, &d, flags)
                                                         : vImageUnpremultiplyData_RGBA8888(&s, &d, flags);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_vImageBoxConvolve_Planar8") {
        const uint32_t src = a.u(), dst = a.u(), temp = a.u(), ox = a.u(), oy = a.u();
        const uint32_t kh = a.u(), kw = a.u(), bg = a.u(), flags = a.u();
        vImage_Buffer s{}, d{};
        const bool sizing = flags & kvImageGetTempBufferSize;
        if (!vbuf(src, &s) || (!sizing && !vbuf(dst, &d))) {
            ret(static_cast<uint32_t>(kvImageNullPointerArgument));
            return true;
        }
        if (sizing && !vbuf(dst, &d)) d = s;
        void* scratch = temp && memory.isMapped(temp) ? memory.host(temp) : nullptr;
        ret(static_cast<uint32_t>(vImageBoxConvolve_Planar8(&s, &d, scratch, ox, oy, kh, kw,
                                                            static_cast<Pixel_8>(bg), flags)));
        return true;
    }
    if (sym == "_vImageHistogramCalculation_Planar8") {
        const uint32_t src = a.u(), hist = a.u(), flags = a.u();
        vImage_Buffer s{};
        if (!vbuf(src, &s) || !hist || memory.regionEnd(hist) < uint64_t(hist) + 1024) {
            ret(static_cast<uint32_t>(kvImageNullPointerArgument));
            return true;
        }
        std::vector<vImagePixelCount> counts(256);
        const vImage_Error st = vImageHistogramCalculation_Planar8(&s, counts.data(), flags);
        for (int i = 0; i < 256; ++i)
            memory.write<uint32_t>(hist + 4 * static_cast<uint32_t>(i), static_cast<uint32_t>(counts[i]));
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_vImageConvolveWithBias_ARGB8888") {
        const uint32_t src = a.u(), dst = a.u(), temp = a.u(), ox = a.u(), oy = a.u();
        const uint32_t kernel = a.u(), kh = a.u(), kw = a.u();
        const int32_t divisor = static_cast<int32_t>(a.u()), bias = static_cast<int32_t>(a.u());
        const uint32_t bg = a.u(), flags = a.u();
        vImage_Buffer s{}, d{};
        const bool sizing = flags & kvImageGetTempBufferSize;
        if (!vbuf(src, &s) || (!sizing && !vbuf(dst, &d)) || !kernel ||
            memory.regionEnd(kernel) < uint64_t(kernel) + 2ull * kh * kw) {
            ret(static_cast<uint32_t>(kvImageNullPointerArgument));
            return true;
        }
        if (sizing && !vbuf(dst, &d)) d = s;
        void* scratch = temp && memory.isMapped(temp) ? memory.host(temp) : nullptr;
        const uint8_t* fill = bg && memory.regionEnd(bg) >= uint64_t(bg) + 4 ? memory.host(bg) : nullptr;
        ret(static_cast<uint32_t>(vImageConvolveWithBias_ARGB8888(
            &s, &d, scratch, ox, oy, reinterpret_cast<const int16_t*>(memory.host(kernel)), kh, kw,
            divisor, bias, fill, flags)));
        return true;
    }
    if (sym == "_vImageRotate_ARGB8888") {
        const uint32_t src = a.u(), dst = a.u(), temp = a.u();
        const uint32_t angle_bits = a.u();
        const uint32_t bg = a.u(), flags = a.u();
        float angle;
        memcpy(&angle, &angle_bits, 4);
        vImage_Buffer s{}, d{};
        const bool sizing = flags & kvImageGetTempBufferSize;
        if (!vbuf(src, &s) || (!sizing && !vbuf(dst, &d))) {
            ret(static_cast<uint32_t>(kvImageNullPointerArgument));
            return true;
        }
        if (sizing && !vbuf(dst, &d)) d = s;
        void* scratch = temp && memory.isMapped(temp) ? memory.host(temp) : nullptr;
        const uint8_t* fill = bg && memory.regionEnd(bg) >= uint64_t(bg) + 4 ? memory.host(bg) : nullptr;
        uint8_t black[4] = {0, 0, 0, 0};
        ret(static_cast<uint32_t>(vImageRotate_ARGB8888(&s, &d, scratch, angle, fill ? fill : black, flags)));
        return true;
    }
    if (sym == "_vImageHistogramCalculation_ARGB8888") {
        const uint32_t src = a.u(), hist = a.u(), flags = a.u();
        vImage_Buffer s{};
        if (!vbuf(src, &s) || !hist || memory.regionEnd(hist) < uint64_t(hist) + 16) {
            ret(static_cast<uint32_t>(kvImageNullPointerArgument));
            return true;
        }
        uint32_t outs[4];
        for (int c = 0; c < 4; ++c) {
            outs[c] = memory.read<uint32_t>(hist + 4 * c);
            if (!outs[c] || memory.regionEnd(outs[c]) < uint64_t(outs[c]) + 1024) {
                ret(static_cast<uint32_t>(kvImageNullPointerArgument));
                return true;
            }
        }
        std::vector<vImagePixelCount> counts(4 * 256);
        vImagePixelCount* channels[4] = {&counts[0], &counts[256], &counts[512], &counts[768]};
        const vImage_Error st = vImageHistogramCalculation_ARGB8888(&s, channels, flags);
        for (int c = 0; c < 4 && st == kvImageNoError; ++c)
            for (int i = 0; i < 256; ++i)
                memory.write<uint32_t>(outs[c] + 4 * i, static_cast<uint32_t>(channels[c][i]));
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // ---- vDSP's split-complex calls
    //
    // A DSPSplitComplex is two pointers, eight bytes here; a stride is a
    // signed long and a length an unsigned one, a word each. The arrays are
    // the guest's, measured against the stride and the count before vDSP is
    // pointed at them.
    auto floats = [&](uint32_t at, int32_t stride, uint32_t n, uint32_t per) -> float* {
        if (!at || n == 0) return nullptr;
        const uint64_t span = (uint64_t(n - 1) * uint64_t(std::abs(stride)) + 1) * per * 4;
        if (stride < 0 || memory.regionEnd(at) < uint64_t(at) + span) return nullptr;
        return reinterpret_cast<float*>(memory.host(at));
    };
    auto split = [&](uint32_t at, int32_t stride, uint32_t n, DSPSplitComplex* out) {
        if (!at || memory.regionEnd(at) < uint64_t(at) + 8) return false;
        out->realp = floats(memory.read<uint32_t>(at), stride, n, 1);
        out->imagp = floats(memory.read<uint32_t>(at + 4), stride, n, 1);
        return out->realp && out->imagp;
    };
    if (sym == "_vDSP_ctoz" || sym == "_vDSP_ztoc") {
        // ctoz(C, IC, Z, IZ, N) and ztoc(Z, IZ, C, IC, N): IC counts floats,
        // in steps of two for the interleaved side.
        const bool to_split = sym == "_vDSP_ctoz";
        const uint32_t first = a.u();
        const int32_t first_stride = static_cast<int32_t>(a.u());
        const uint32_t second = a.u();
        const int32_t second_stride = static_cast<int32_t>(a.u());
        const uint32_t n = a.u();
        const uint32_t c_at = to_split ? first : second, z_at = to_split ? second : first;
        const int32_t ic = to_split ? first_stride : second_stride, iz = to_split ? second_stride : first_stride;
        DSPSplitComplex z;
        float* c = ic % 2 == 0 ? floats(c_at, ic / 2, n, 2) : nullptr;
        if (n && c && split(z_at, iz, n, &z)) {
            if (to_split) vDSP_ctoz(reinterpret_cast<const DSPComplex*>(c), ic, &z, iz, n);
            else vDSP_ztoc(&z, iz, reinterpret_cast<DSPComplex*>(c), ic, n);
        }
        return true;
    }
    if (sym == "_vDSP_fft_zip" || sym == "_vDSP_fft_zrip") {
        // (setup, C, stride, log2n, direction): the transform is in place over
        // 2^log2n points, half that for the real form's packed halves.
        const uint32_t setup_h = a.u(), c_at = a.u();
        const int32_t stride = static_cast<int32_t>(a.u());
        const uint32_t log2n = a.u();
        const int32_t direction = static_cast<int32_t>(a.u());
        auto setup = (FFTSetup)(objc.tokenFor(setup_h));
        const bool real = sym == "_vDSP_fft_zrip";
        const uint32_t points = log2n < 24 ? (1u << log2n) >> (real ? 1 : 0) : 0;
        DSPSplitComplex z;
        if (setup && points && split(c_at, stride, points, &z)) {
            if (real) vDSP_fft_zrip(setup, &z, stride, log2n, direction);
            else vDSP_fft_zip(setup, &z, stride, log2n, direction);
        }
        return true;
    }
    if (sym == "_vDSP_fft_zop" || sym == "_vDSP_fft_zrop") {
        // (setup, A, strideA, C, strideC, log2n, direction): out of place.
        const uint32_t setup_h = a.u(), a_at = a.u();
        const int32_t sa = static_cast<int32_t>(a.u());
        const uint32_t c_at = a.u();
        const int32_t sc = static_cast<int32_t>(a.u());
        const uint32_t log2n = a.u();
        const int32_t direction = static_cast<int32_t>(a.u());
        auto setup = (FFTSetup)(objc.tokenFor(setup_h));
        const bool real = sym == "_vDSP_fft_zrop";
        const uint32_t points = log2n < 24 ? (1u << log2n) >> (real ? 1 : 0) : 0;
        DSPSplitComplex za, zc;
        if (setup && points && split(a_at, sa, points, &za) && split(c_at, sc, points, &zc)) {
            if (real) vDSP_fft_zrop(setup, &za, sa, &zc, sc, log2n, direction);
            else vDSP_fft_zop(setup, &za, sa, &zc, sc, log2n, direction);
        }
        return true;
    }
    if (sym == "_vDSP_zvadd" || sym == "_vDSP_zvmul" || sym == "_vDSP_zvcmul" || sym == "_vDSP_zvcma") {
        // Split-complex vectors element by element: (A, IA, B, IB, C, IC, N)
        // with zvmul's conjugation flag after, and zvcma's addend D before N.
        const uint32_t a_at = a.u();
        const int32_t ia = static_cast<int32_t>(a.u());
        const uint32_t b_at = a.u();
        const int32_t ib = static_cast<int32_t>(a.u());
        const uint32_t c_at = a.u();
        const int32_t ic = static_cast<int32_t>(a.u());
        uint32_t d_at = 0;
        int32_t id = 0;
        if (sym == "_vDSP_zvcma") {
            d_at = a.u();
            id = static_cast<int32_t>(a.u());
        }
        const uint32_t n = a.u();
        const int32_t conj = sym == "_vDSP_zvmul" ? static_cast<int32_t>(a.u()) : 0;
        DSPSplitComplex za, zb, zc, zd;
        if (!n || !split(a_at, ia, n, &za) || !split(b_at, ib, n, &zb) || !split(c_at, ic, n, &zc)) return true;
        if (sym == "_vDSP_zvadd") vDSP_zvadd(&za, ia, &zb, ib, &zc, ic, n);
        else if (sym == "_vDSP_zvmul") vDSP_zvmul(&za, ia, &zb, ib, &zc, ic, n, conj);
        else if (sym == "_vDSP_zvcmul") vDSP_zvcmul(&za, ia, &zb, ib, &zc, ic, n);
        else if (split(d_at, id, n, &zd)) vDSP_zvcma(&za, ia, &zb, ib, &zd, id, &zc, ic, n);
        return true;
    }
    if (sym == "_vDSP_zvmags") {
        const uint32_t a_at = a.u();
        const int32_t ia = static_cast<int32_t>(a.u());
        const uint32_t c_at = a.u();
        const int32_t ic = static_cast<int32_t>(a.u());
        const uint32_t n = a.u();
        DSPSplitComplex za;
        float* c = floats(c_at, ic, n, 1);
        if (n && c && split(a_at, ia, n, &za)) vDSP_zvmags(&za, ia, c, ic, n);
        return true;
    }
    if (sym == "_vDSP_nzcros") {
        // (A, IA, maximum, &last index, &count, N): the two answers are
        // vDSP_Lengths, words here.
        const uint32_t a_at = a.u();
        const int32_t ia = static_cast<int32_t>(a.u());
        const uint32_t most = a.u(), last_at = a.u(), count_at = a.u(), n = a.u();
        const float* v = floats(a_at, ia, n, 1);
        if (!v || memory.regionEnd(last_at) < uint64_t(last_at) + 4 || memory.regionEnd(count_at) < uint64_t(count_at) + 4)
            return true;
        vDSP_Length last = 0, count = 0;
        vDSP_nzcros(v, ia, most, &last, &count, n);
        memory.write<uint32_t>(last_at, static_cast<uint32_t>(last));
        memory.write<uint32_t>(count_at, static_cast<uint32_t>(count));
        return true;
    }
    if (sym == "_vDSP_maxvi" || sym == "_vDSP_minvi") {
        // (A, stride, &value, &index, N): the index is a vDSP_Length.
        const uint32_t a_at = a.u();
        const int32_t stride = static_cast<int32_t>(a.u());
        const uint32_t value_at = a.u(), index_at = a.u(), n = a.u();
        const float* v = floats(a_at, stride, n, 1);
        if (!v || memory.regionEnd(value_at) < uint64_t(value_at) + 4 || memory.regionEnd(index_at) < uint64_t(index_at) + 4)
            return true;
        float best = 0;
        vDSP_Length index = 0;
        if (sym == "_vDSP_maxvi") vDSP_maxvi(v, stride, &best, &index, n);
        else vDSP_minvi(v, stride, &best, &index, n);
        memory.write<float>(value_at, best);
        memory.write<uint32_t>(index_at, static_cast<uint32_t>(index));
        return true;
    }
    // Buffers vImage makes, and the image format it is told about. A
    // vImage_CGImageFormat is six words here -- the colour space a guest
    // handle -- against a pointer's width more on the host. A buffer the
    // guest will free() comes out of its own malloc heap, at the row length
    // vImage itself prefers.
    auto vformat = [&](uint32_t at, vImage_CGImageFormat* out) {
        if (!at || memory.regionEnd(at) < uint64_t(at) + 24) return false;
        *out = {};
        out->bitsPerComponent = memory.read<uint32_t>(at);
        out->bitsPerPixel = memory.read<uint32_t>(at + 4);
        out->colorSpace = static_cast<CGColorSpaceRef>(obj(memory.read<uint32_t>(at + 8)));
        out->bitmapInfo = memory.read<uint32_t>(at + 12);
        out->version = memory.read<uint32_t>(at + 16);
        out->renderingIntent = static_cast<CGColorRenderingIntent>(memory.read<uint32_t>(at + 20));
        return true;
    };
    auto putBuffer = [&](uint32_t at, uint32_t data, uint32_t h, uint32_t w, uint32_t rb) {
        memory.write<uint32_t>(at, data);
        memory.write<uint32_t>(at + 4, h);
        memory.write<uint32_t>(at + 8, w);
        memory.write<uint32_t>(at + 12, rb);
    };
    if (sym == "_vImageBuffer_Init") {
        const uint32_t at = a.u(), h = a.u(), w = a.u(), bits = a.u(), flags = a.u();
        if (!at || memory.regionEnd(at) < uint64_t(at) + 16) {
            ret(static_cast<uint32_t>(kvImageNullPointerArgument));
            return true;
        }
        vImage_Buffer sized{};
        const vImage_Error st = vImageBuffer_Init(&sized, h, w, bits, flags | kvImageNoAllocate);
        if (st < 0) { ret(static_cast<uint32_t>(st)); return true; }
        uint32_t data = 0;
        if (!(flags & kvImageNoAllocate)) {
            const uint64_t bytes = uint64_t(h) * sized.rowBytes;
            data = bytes && bytes < (512ull << 20) ? objc.libc().heap().alloc(static_cast<uint32_t>(bytes)) : 0;
            if (!data) { ret(static_cast<uint32_t>(kvImageMemoryAllocationError)); return true; }
        }
        putBuffer(at, data, h, w, static_cast<uint32_t>(sized.rowBytes));
        ret(static_cast<uint32_t>(kvImageNoError));
        return true;
    }
    if (sym == "_vImageBuffer_InitWithCGImage") {
        // (buffer, format, background, image, flags): drawn by vImage into a
        // buffer of its own and copied into one of the guest's.
        const uint32_t at = a.u(), format_at = a.u(), background = a.u(), image_at = a.u(), flags = a.u();
        vImage_CGImageFormat format;
        auto image = static_cast<CGImageRef>(obj(image_at));
        if (!at || memory.regionEnd(at) < uint64_t(at) + 16 || !vformat(format_at, &format) || !image) {
            ret(static_cast<uint32_t>(kvImageNullPointerArgument));
            return true;
        }
        CGFloat bg[4] = {0, 0, 0, 0};
        if (background && memory.regionEnd(background) >= uint64_t(background) + 16)
            for (int i = 0; i < 4; ++i) bg[i] = memory.read<float>(background + 4 * i);
        vImage_Buffer host{};
        vImage_Error st = vImageBuffer_InitWithCGImage(&host, &format, background ? bg : nullptr, image,
                                                       flags & ~kvImageNoAllocate);
        if (st != kvImageNoError) { ret(static_cast<uint32_t>(st)); return true; }
        const uint64_t bytes = uint64_t(host.height) * host.rowBytes;
        const uint32_t data = bytes && bytes < (512ull << 20) ? objc.libc().heap().alloc(static_cast<uint32_t>(bytes)) : 0;
        if (data) {
            memcpy(memory.host(data), host.data, bytes);
            putBuffer(at, data, static_cast<uint32_t>(host.height), static_cast<uint32_t>(host.width),
                      static_cast<uint32_t>(host.rowBytes));
        } else {
            st = kvImageMemoryAllocationError;
        }
        free(host.data);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_vImageCreateCGImageFromBuffer") {
        // (buffer, format, callback, userData, flags, &error). The pixels are
        // always copied: a guest that asked for its buffer to be kept is told
        // it is finished with at once, through its own callback, which is
        // what being kept and then let go would come to.
        const uint32_t at = a.u(), format_at = a.u(), callback = a.u(), user = a.u(), flags = a.u();
        const uint32_t error_at = a.u();
        vImage_Buffer b{};
        vImage_CGImageFormat format;
        vImage_Error st = kvImageNullPointerArgument;
        CGImageRef made = nullptr;
        if (vbuf(at, &b) && vformat(format_at, &format))
            made = vImageCreateCGImageFromBuffer(&b, &format, nullptr, nullptr, flags & ~kvImageNoAllocate, &st);
        if (callback && (flags & kvImageNoAllocate)) {
            std::string why;
            if (!objc.callGuestPointer(callback, {user, memory.read<uint32_t>(at)}, {}, nullptr, &why))
                NSLog(@"ios32: vImage's release callback FAILED: %s", why.c_str());
        }
        if (error_at && memory.regionEnd(error_at) >= uint64_t(error_at) + 4)
            memory.write<int32_t>(error_at, static_cast<int32_t>(st));
        give(made);
        return true;
    }

    // CFDictionary, in the toll-free-bridged forms. Its two callbacks
    // arguments decide what each side *is*, the way CFArray's one decides what
    // its members are -- and apart, because string keys over plain-pointer
    // values is an ordinary thing to ask for. Given the CFType callbacks on
    // both sides, a guest that asks for exactly that has its first
    // CFDictionarySetValue retain a struct, and the launcher dies in
    // objc_retain inside -[__NSDictionaryM __setObject:forKey:].
    //
    // As with the array, each argument is read as objects or plain pointers
    // (see holdsObjects; the copy-string key callbacks are objects, holding
    // strings either way), and the answer is told to the Objective-C bridge,
    // because nothing about the dictionary says it afterwards. Each side then crosses on its own terms: a plain one as the
    // guest's own word, an object one as a handle.
    //
    // Here rather than with the iOS-only bridges because nothing in it is
    // iOS's, and the macOS harness can then ask it.
    auto keyOf = [&](const void* d, uint32_t g) -> const void* {
        return objc.holdsPlainKeys(d) ? reinterpret_cast<const void*>(uintptr_t(g)) : asObject(g);
    };
    auto keyWord = [&](const void* d, const void* k) -> uint32_t {
        if (objc.holdsPlainKeys(d)) return static_cast<uint32_t>(reinterpret_cast<uintptr_t>(k));
        return k ? objc.handleFor(const_cast<void*>(k)) : 0;
    };
    // Whether a value may go in: a null one only where nothing will retain it.
    auto storable = [&](const void* d, const void* v) { return v || objc.holdsPlainPointers(d); };
    // The guest's own retain and release, if its value callbacks are code of
    // its own: see guestValueCallback.
    if (sym == "_CFDictionaryCreateMutable" || sym == "_CFDictionaryCreate") {
        ++calls_;
        a.u();  // allocator
        const bool from_pairs = sym == "_CFDictionaryCreate";
        const uint32_t keys_at = from_pairs ? a.u() : 0;
        const uint32_t values_at = from_pairs ? a.u() : 0;
        const uint32_t n = a.u();  // the count of pairs, or a capacity that is only a hint
        const bool object_keys = holdsObjects(
            a.u(), {"_kCFTypeDictionaryKeyCallBacks", "_kCFCopyStringDictionaryKeyCallBacks"});
        const uint32_t value_callbacks = a.u();
        const bool object_values = holdsObjects(value_callbacks, {"_kCFTypeDictionaryValueCallBacks"});
        CFMutableDictionaryRef made = CFDictionaryCreateMutable(
            nullptr, 0, object_keys ? &kCFTypeDictionaryKeyCallBacks : nullptr,
            object_values ? &kCFTypeDictionaryValueCallBacks : nullptr);
        objc.noteHoldsPlainPointers(made, !object_keys, !object_values);
        ObjCBridge::GuestValueCallbacks guest_values;
        if (!object_values) {
            guest_values = guestValueCallbacksAt(value_callbacks);
            objc.noteGuestValueCallbacks(made, guest_values);
        }
        // A dictionary built from two parallel arrays of words. `void **` is
        // what the generator sees and refuses -- a host pointer array is not a
        // guest pointer array -- and what each word is, the callbacks said.
        if (from_pairs && keys_at && n <= (1u << 16) &&
            memory.regionEnd(keys_at) >= uint64_t(keys_at) + n * 4ull &&
            (!values_at || memory.regionEnd(values_at) >= uint64_t(values_at) + n * 4ull)) {
            for (uint32_t i = 0; i < n; ++i) {
                const void* k = keyOf(made, memory.read<uint32_t>(keys_at + i * 4));
                uint32_t word = values_at ? memory.read<uint32_t>(values_at + i * 4) : 0;
                if (k && guest_values.retain && !CFDictionaryContainsKey(made, k))
                    word = guestValueCallback(guest_values.retain, word);
                const void* v = values_at ? member(made, word) : nullptr;
                if (k && storable(made, v)) CFDictionarySetValue(made, k, v);
            }
        }
        give((void*)made);
        return true;
    }
    // Add leaves an existing key alone, Replace touches only one that is
    // there, and Set does either -- which is the whole difference between them
    // and the reason all three are written.
    if (sym == "_CFDictionarySetValue" || sym == "_CFDictionaryGetValue" ||
        sym == "_CFDictionaryAddValue" || sym == "_CFDictionaryReplaceValue" ||
        sym == "_CFDictionaryRemoveValue") {
        ++calls_;
        auto d = static_cast<CFMutableDictionaryRef>(obj(a.u()));
        const uint32_t key_word = a.u();
        const void* key = d ? keyOf(d, key_word) : nullptr;
        if (!d || !key) {
            if (sym == "_CFDictionaryGetValue") ret(0);
            return true;
        }
        if (sym == "_CFDictionaryGetValue") {
            ret(guestWord(d, CFDictionaryGetValue(d, key)));
            return true;
        }
        const uint32_t value_word = sym == "_CFDictionaryRemoveValue" ? 0 : a.u();
        const ObjCBridge::GuestValueCallbacks guest_values = objc.guestValueCallbacks(d);
        if (!guest_values.retain && !guest_values.release) {
            if (sym == "_CFDictionaryRemoveValue") {
                CFDictionaryRemoveValue(d, key);
            } else if (const void* value = member(d, value_word); storable(d, value)) {
                if (sym == "_CFDictionaryAddValue") CFDictionaryAddValue(d, key, value);
                else if (sym == "_CFDictionaryReplaceValue") CFDictionaryReplaceValue(d, key, value);
                else CFDictionarySetValue(d, key, value);
            }
            return true;
        }
        const void* old = nullptr;
        const bool had = CFDictionaryGetValueIfPresent(d, key, &old);
        const uint32_t old_word = had ? guestWord(d, old) : 0;
        if (sym == "_CFDictionaryRemoveValue") {
            CFDictionaryRemoveValue(d, key);
            if (had && guest_values.release) guestValueCallback(guest_values.release, old_word);
            return true;
        }
        // Add leaves a key that is there alone and Replace one that is not, so
        // neither takes the new value -- nor retains it.
        if ((sym == "_CFDictionaryAddValue" && had) ||
            (sym == "_CFDictionaryReplaceValue" && !had)) {
            return true;
        }
        const uint32_t kept = guest_values.retain
                                  ? guestValueCallback(guest_values.retain, value_word)
                                  : value_word;
        if (const void* value = member(d, kept); storable(d, value)) {
            if (sym == "_CFDictionaryAddValue") CFDictionaryAddValue(d, key, value);
            else if (sym == "_CFDictionaryReplaceValue") CFDictionaryReplaceValue(d, key, value);
            else CFDictionarySetValue(d, key, value);
            if (had && guest_values.release) guestValueCallback(guest_values.release, old_word);
        }
        return true;
    }
    // The same lookup, told apart from "present and null" -- which a
    // dictionary of plain pointers can hold, and the caller reads the BOOL
    // rather than the pointer.
    if (sym == "_CFDictionaryGetValueIfPresent") {
        ++calls_;
        auto d = static_cast<CFDictionaryRef>(obj(a.u()));
        const uint32_t key_word = a.u();
        const uint32_t out = a.u();
        const void* key = d ? keyOf(d, key_word) : nullptr;
        const void* value = nullptr;
        const Boolean got = d && key ? CFDictionaryGetValueIfPresent(d, key, &value) : false;
        if (got && out && memory.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
            memory.write<uint32_t>(out, guestWord(d, value));
        }
        ret(got ? 1 : 0);
        return true;
    }
    // ...and taken apart into two arrays the caller made room for. The count
    // comes from the dictionary, because the API gives the caller nowhere to
    // say -- so the room is checked before anything is written, exactly as
    // CFSetGetValues does and for the same reason.
    if (sym == "_CFDictionaryGetKeysAndValues") {
        ++calls_;
        auto d = static_cast<CFDictionaryRef>(obj(a.u()));
        const uint32_t keys_at = a.u(), values_at = a.u();
        if (!d) return true;
        const CFIndex n = CFDictionaryGetCount(d);
        if (n <= 0 || n > (1 << 20)) return true;
        const uint64_t span = static_cast<uint64_t>(n) * 4;
        if (keys_at && memory.regionEnd(keys_at) < keys_at + span) return true;
        if (values_at && memory.regionEnd(values_at) < values_at + span) return true;
        std::vector<const void*> keys(static_cast<size_t>(n));
        std::vector<const void*> values(static_cast<size_t>(n));
        CFDictionaryGetKeysAndValues(d, keys.data(), values.data());
        for (CFIndex i = 0; i < n; ++i) {
            const uint32_t at = static_cast<uint32_t>(i) * 4;
            if (keys_at) memory.write<uint32_t>(keys_at + at, keyWord(d, keys[i]));
            if (values_at) memory.write<uint32_t>(values_at + at, guestWord(d, values[i]));
        }
        return true;
    }

    // The dictionary's questions that take a key or a value rather than
    // setting one, each read on the side it asks about.
    if (sym == "_CFDictionaryContainsKey" || sym == "_CFDictionaryContainsValue" ||
        sym == "_CFDictionaryGetCountOfKey" || sym == "_CFDictionaryGetCountOfValue") {
        ++calls_;
        auto d = static_cast<CFDictionaryRef>(obj(a.u()));
        const uint32_t word = a.u();
        const bool of_key = sym == "_CFDictionaryContainsKey" || sym == "_CFDictionaryGetCountOfKey";
        const void* item = !d ? nullptr : of_key ? keyOf(d, word) : member(d, word);
        if (!d || !item) { ret(0); return true; }
        if (sym == "_CFDictionaryContainsKey") ret(CFDictionaryContainsKey(d, item) ? 1 : 0);
        else if (sym == "_CFDictionaryContainsValue") ret(CFDictionaryContainsValue(d, item) ? 1 : 0);
        else if (sym == "_CFDictionaryGetCountOfKey")
            ret(static_cast<uint32_t>(CFDictionaryGetCountOfKey(d, item)));
        else ret(static_cast<uint32_t>(CFDictionaryGetCountOfValue(d, item)));
        return true;
    }

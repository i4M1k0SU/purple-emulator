// Part of core/src/bridge/cg_bridge.mm: CgBridge::call()'s chain: colours, vImage, MapKit, Core Text, reachability and the names that came last.
    // A colour from its components. How many there are is not in the
    // signature -- it is the colour space's own answer plus one for alpha --
    // which is the other half of why this could not be generated.
    if (sym == "_CGColorCreate") {
        ++calls_;
        auto space = static_cast<CGColorSpaceRef>(obj(a.u()));
        const uint32_t at = a.u();
        if (!space || !at) { ret(0); return true; }
        const size_t n = CGColorSpaceGetNumberOfComponents(space) + 1;
        if (memory.regionEnd(at) < static_cast<uint64_t>(at) + n * 4) { ret(0); return true; }
        std::vector<CGFloat> wide(n);
        for (size_t i = 0; i < n; ++i) {
            float v;
            const uint32_t bits = memory.read<uint32_t>(at + static_cast<uint32_t>(i) * 4);
            memcpy(&v, &bits, 4);
            wide[i] = v;
        }
        give((void*)CGColorCreate(space, wide.data()));
        return true;
    }
    // ...and back the other way. The array belongs to the colour and the guest
    // is entitled to read it for as long as the colour lives, so the mirror is
    // kept per colour and refreshed here -- the same arrangement, and for the
    // same reason, as CFDataGetBytePtr above.
    if (sym == "_CGColorGetComponents") {
        ++calls_;
        auto c = static_cast<CGColorRef>(obj(a.u()));
        if (!c) { ret(0); return true; }
        const size_t n = CGColorGetNumberOfComponents(c);
        const CGFloat* from = CGColorGetComponents(c);
        if (!from || !n) { ret(0); return true; }
        uint32_t& mirror = color_components_[c];
        if (!mirror) mirror = objc.allocGuest(n * 4);
        if (!mirror) { ret(0); return true; }
        for (size_t i = 0; i < n; ++i) {
            const float narrow = static_cast<float>(from[i]);
            uint32_t bits;
            memcpy(&bits, &narrow, 4);
            memory.write<uint32_t>(mirror + static_cast<uint32_t>(i) * 4, bits);
        }
        ret(mirror);
        return true;
    }
    // A transform through a pointer: six CGFloats, twenty-four guest bytes
    // against forty-eight here. Null means the identity in every one of these,
    // which is what CoreGraphics documents and what a guest that has no
    // transform passes.
    auto transformAt = [&](uint32_t at, CGAffineTransform* out) -> bool {
        if (!at) return false;
        if (memory.regionEnd(at) < static_cast<uint64_t>(at) + 24) return false;
        CGFloat v[6];
        for (int i = 0; i < 6; ++i) {
            float f;
            const uint32_t bits = memory.read<uint32_t>(at + static_cast<uint32_t>(i) * 4);
            memcpy(&f, &bits, 4);
            v[i] = f;
        }
        *out = CGAffineTransformMake(v[0], v[1], v[2], v[3], v[4], v[5]);
        return true;
    };
    // An array of CGPoints: two CGFloats each, eight guest bytes against
    // sixteen. The count is passed, so unlike the transform there is nothing
    // to work out -- only to convert.
    auto pointsAt = [&](uint32_t at, size_t n) {
        std::vector<CGPoint> out;
        if (!at || !n || n > (1u << 20)) return out;
        if (memory.regionEnd(at) < static_cast<uint64_t>(at) + n * 8) return out;
        out.reserve(n);
        for (size_t i = 0; i < n; ++i) {
            float x, y;
            uint32_t bits = memory.read<uint32_t>(at + static_cast<uint32_t>(i) * 8);
            memcpy(&x, &bits, 4);
            bits = memory.read<uint32_t>(at + static_cast<uint32_t>(i) * 8 + 4);
            memcpy(&y, &bits, 4);
            out.push_back(CGPointMake(x, y));
        }
        return out;
    };
    if (sym == "_CGPathAddPath") {
        ++calls_;
        auto path = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform m;
        const bool has_m = transformAt(a.u(), &m);
        auto other = static_cast<CGPathRef>(obj(a.u()));
        if (path && other) CGPathAddPath(path, has_m ? &m : nullptr, other);
        return true;
    }
    if (sym == "_CGPathAddLines") {
        ++calls_;
        auto path = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform m;
        const bool has_m = transformAt(a.u(), &m);
        const uint32_t at = a.u();
        const size_t n = a.u();
        std::vector<CGPoint> pts = pointsAt(at, n);
        if (path && !pts.empty()) {
            CGPathAddLines(path, has_m ? &m : nullptr, pts.data(), pts.size());
        }
        return true;
    }
    if (sym == "_CGContextAddLines") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        const uint32_t at = a.u();
        const size_t n = a.u();
        std::vector<CGPoint> pts = pointsAt(at, n);
        if (c && !pts.empty()) CGContextAddLines(c, pts.data(), pts.size());
        return true;
    }
    // An image straight out of encoded bytes. The decode array is a per-channel
    // remapping almost nobody passes -- and when it is null there is nothing to
    // convert, which is why these two are here rather than refused outright.
    if (sym == "_CGImageCreateWithJPEGDataProvider" ||
        sym == "_CGImageCreateWithPNGDataProvider") {
        ++calls_;
        auto provider = static_cast<CGDataProviderRef>(obj(a.u()));
        const uint32_t decode_at = a.u();
        const bool interpolate = a.u() != 0;
        const auto intent = static_cast<CGColorRenderingIntent>(a.i());
        std::vector<CGFloat> decode;
        if (decode_at) {
            // Eight is the widest any of these takes: four channels, a low and
            // a high for each. Bounded by what is readable, because the length
            // really is not in the signature.
            const uint32_t end = memory.regionEnd(decode_at);
            const size_t room = end > decode_at ? (end - decode_at) / 4 : 0;
            const size_t n = room < 8 ? room : 8;
            for (size_t i = 0; i < n; ++i) {
                float f;
                const uint32_t bits = memory.read<uint32_t>(decode_at + static_cast<uint32_t>(i) * 4);
                memcpy(&f, &bits, 4);
                decode.push_back(f);
            }
        }
        CGImageRef made =
            !provider ? nullptr
            : sym == "_CGImageCreateWithJPEGDataProvider"
                ? CGImageCreateWithJPEGDataProvider(
                      provider, decode.empty() ? nullptr : decode.data(),
                      interpolate, intent)
                : CGImageCreateWithPNGDataProvider(
                      provider, decode.empty() ? nullptr : decode.data(),
                      interpolate, intent);
        // In the device's space, as iOS 9 drew a decoded image's samples;
        // see CgBridge::deviceSpacedImage.
        made = static_cast<CGImageRef>(deviceSpacedImage((void*)made));
        give((void*)made);
        return true;
    }

    // The rectangle of one aspect ratio fitted inside another, which is the
    // whole of AVFoundation's geometry helper. Refused because a CGSize and a
    // CGRect are CGFloats through and through.
    if (sym == "_AVMakeRectWithAspectRatioInsideRect") {
        ++calls_;
        const uint32_t out = a.u();
        const CGFloat aw = a.cgf(), ah = a.cgf();
        const CGRect bounds = rect();
        const CGRect got = AVMakeRectWithAspectRatioInsideRect(
            CGSizeMake(aw, ah), bounds);
        stret(out, {got.origin.x, got.origin.y, got.size.width, got.size.height});
        return true;
    }
    // A calendar date from an absolute time. CFGregorianDate is sixteen bytes
    // on both sides -- an SInt32 year, four SInt8s, and a double that is
    // eight-byte aligned in either ABI -- so the only thing the generator
    // could not do with it is read it as a run of whole words, which is what
    // its refusal says.
    if (sym == "_CFAbsoluteTimeGetGregorianDate" ||
        sym == "_CFGregorianDateGetAbsoluteTime") {
        ++calls_;
        if (sym == "_CFAbsoluteTimeGetGregorianDate") {
            const uint32_t out = a.u();
            // A CFAbsoluteTime is a double and is a double on both sides.
            const uint32_t lo = a.u(), hi = a.u();
            uint64_t bits = static_cast<uint64_t>(lo) |
                            (static_cast<uint64_t>(hi) << 32);
            double when;
            memcpy(&when, &bits, 8);
            auto tz = static_cast<CFTimeZoneRef>(obj(a.u()));
            const CFGregorianDate d = CFAbsoluteTimeGetGregorianDate(when, tz);
            if (out && memory.regionEnd(out) >= static_cast<uint64_t>(out) + 16) {
                memory.write<uint32_t>(out, static_cast<uint32_t>(d.year));
                memory.write<uint8_t>(out + 4, static_cast<uint8_t>(d.month));
                memory.write<uint8_t>(out + 5, static_cast<uint8_t>(d.day));
                memory.write<uint8_t>(out + 6, static_cast<uint8_t>(d.hour));
                memory.write<uint8_t>(out + 7, static_cast<uint8_t>(d.minute));
                uint64_t sec;
                memcpy(&sec, &d.second, 8);
                memory.write<uint32_t>(out + 8, static_cast<uint32_t>(sec));
                memory.write<uint32_t>(out + 12, static_cast<uint32_t>(sec >> 32));
            }
            ret(out);
        } else {
            // Sixteen bytes by value, which is four guest words and then the
            // double -- read in the order the fields sit.
            CFGregorianDate d{};
            d.year = static_cast<SInt32>(a.u());
            const uint32_t packed = a.u();
            d.month = static_cast<SInt8>(packed & 0xff);
            d.day = static_cast<SInt8>((packed >> 8) & 0xff);
            d.hour = static_cast<SInt8>((packed >> 16) & 0xff);
            d.minute = static_cast<SInt8>((packed >> 24) & 0xff);
            const uint32_t lo = a.u(), hi = a.u();
            uint64_t bits = static_cast<uint64_t>(lo) |
                            (static_cast<uint64_t>(hi) << 32);
            memcpy(&d.second, &bits, 8);
            auto tz = static_cast<CFTimeZoneRef>(obj(a.u()));
            const CFAbsoluteTime when = CFGregorianDateGetAbsoluteTime(d, tz);
            memcpy(&bits, &when, 8);
            cpu.r[0] = static_cast<uint32_t>(bits);
            cpu.r[1] = static_cast<uint32_t>(bits >> 32);
        }
        return true;
    }
    // Where the paragraph containing a range begins and ends. Both answers are
    // CFIndexes through pointers, which is four bytes there and eight here.
    if (sym == "_CFStringGetParagraphBounds") {
        ++calls_;
        auto s = static_cast<CFStringRef>(obj(a.u()));
        const CFIndex loc = static_cast<int32_t>(a.u());
        const CFIndex len = static_cast<int32_t>(a.u());
        const uint32_t begin_at = a.u(), end_at = a.u(), contents_at = a.u();
        CFIndex begin = 0, end = 0, contents = 0;
        if (s && loc >= 0 && len >= 0 && loc + len <= CFStringGetLength(s)) {
            CFStringGetParagraphBounds(s, CFRangeMake(loc, len), &begin, &end,
                                       &contents);
        }
        auto put = [&](uint32_t at, CFIndex v) {
            if (at && memory.regionEnd(at) >= static_cast<uint64_t>(at) + 4) {
                memory.write<uint32_t>(at, static_cast<uint32_t>(v));
            }
        };
        put(begin_at, begin);
        put(end_at, end);
        put(contents_at, contents);
        return true;
    }

    // ---- vImage, where the descriptor is the whole difference
    //
    // A vImage_Buffer is a pointer and three lengths: sixteen bytes in the
    // guest and thirty-two here, and the pointer inside it is a guest address.
    // That is why the generator refuses five hundred and thirty-one vImage
    // entry points -- more than every other refusal in that file put together
    // -- and why the three a staged app actually calls are written out here.
    auto bufferAt = [&](uint32_t at, vImage_Buffer* out) -> bool {
        if (!at || memory.regionEnd(at) < static_cast<uint64_t>(at) + 16) return false;
        const uint32_t data = memory.read<uint32_t>(at);
        out->height = memory.read<uint32_t>(at + 4);
        out->width = memory.read<uint32_t>(at + 8);
        out->rowBytes = memory.read<uint32_t>(at + 12);
        if (!data || !out->height || !out->width || !out->rowBytes) return false;
        // Every byte the operation may touch has to be inside the guest's
        // window, because what walks it is Accelerate and not this side: a
        // height and a stride the guest got wrong would be a read or a write
        // past the end made several frames from anything that could name it.
        const uint64_t span =
            static_cast<uint64_t>(out->height) * out->rowBytes;
        if (span > (1u << 28) || memory.regionEnd(data) < data + span) return false;
        out->data = memory.host(data);
        return true;
    };
    if (sym == "_vImageConvert_RGBA8888toRGB888" ||
        sym == "_vImageHorizontalReflect_ARGB8888" ||
        sym == "_vImageVerticalReflect_ARGB8888") {
        ++calls_;
        constexpr int32_t kvImageInvalidParameter = -21772;
        vImage_Buffer src{}, dst{};
        const bool ok_src = bufferAt(a.u(), &src);
        const bool ok_dst = bufferAt(a.u(), &dst);
        const vImage_Flags flags = a.u();
        if (!ok_src || !ok_dst) {
            ret(static_cast<uint32_t>(kvImageInvalidParameter));
            return true;
        }
        vImage_Error e =
            sym == "_vImageConvert_RGBA8888toRGB888"
                ? vImageConvert_RGBA8888toRGB888(&src, &dst, flags)
            : sym == "_vImageHorizontalReflect_ARGB8888"
                ? vImageHorizontalReflect_ARGB8888(&src, &dst, flags)
                : vImageVerticalReflect_ARGB8888(&src, &dst, flags);
        ret(static_cast<uint32_t>(e));
        return true;
    }

    // ---- Core Text's seven, which are refused for the same reason
    //
    // The rest of Core Text is generated. These are the ones whose signature
    // reaches a CGFloat, a CGPoint or a CFRange through a pointer.

    // A CFIndex is four bytes in the guest and eight here, so a CFRange
    // arrives as two guest words and leaves as four guest bytes each.
    auto cfrange = [&]() -> CFRange {
        CFIndex loc = static_cast<int32_t>(a.u());
        CFIndex len = static_cast<int32_t>(a.u());
        return CFRangeMake(loc, len);
    };
    // A CGFloat out-parameter: eight bytes here, four there, and null means
    // the caller does not want it -- which every one of these documents.
    auto putf = [&](uint32_t at, CGFloat v) {
        if (!at || memory.regionEnd(at) < static_cast<uint64_t>(at) + 4) return;
        const float narrow = static_cast<float>(v);
        uint32_t bits;
        memcpy(&bits, &narrow, 4);
        memory.write<uint32_t>(at, bits);
    };
    // A data provider over the guest's own callbacks, read whole at creation:
    // the callbacks are guest code, and a provider is drained later on
    // whichever thread decodes the image -- not one guest code may run on.
    // So the sequential one is rewound and read through getBytes into a
    // scratch block of the guest's until it answers nothing, the direct one
    // through getBytesAtPosition over the size it states, and releaseInfo is
    // called once the bytes are this side's. CGDataProviderSequentialCallbacks
    // is the version and four functions; the direct ones the version, four
    // functions and the release.
    //
    // Except a direct provider that has a getBytePointer, which is not read
    // whole and is not read here. A device's CoreGraphics asked that function
    // for the bytes each time an image was drawn, and read from the pointer
    // as far as the image's own geometry ran -- the size the provider was
    // made with is not what bounded it. One engine makes its one frame image
    // over such a provider, states the size of its own bookkeeping struct
    // (forty bytes), and draws that image in every drawRect: expecting what
    // its frame buffer holds by then. Forty bytes copied once was an image
    // CGImageCreate would not make, and a black screen.
    //
    // So getBytePointer is asked once, here, where guest code may run -- on
    // the guest's thread, inside this call -- and the provider is the kind
    // CGDataProviderCreateWithData makes over the address it answers: a copy
    // this side owns, made again at the length an image needs when one is
    // made from it (guestProviderAtLeast) and read again from the guest's
    // buffer each time such an image is made or drawn (refreshGuestProvider).
    // releaseBytePointer ends the one access that was asked for. releaseInfo
    // is not called: the buffer the pointer names is read for as long as the
    // provider lives, and the info is what the guest would free it through.
    //
    // A getBytePointer that answers null has no pointer to give, which is
    // what the callback is documented to say, and the provider is then read
    // through getBytesAtPosition as before.
    if (sym == "_CGDataProviderCreateSequential" || sym == "_CGDataProviderCreateDirect") {
        ++calls_;
        const bool direct = sym == "_CGDataProviderCreateDirect";
        const uint32_t info = a.u();
        const int64_t size = direct ? static_cast<int64_t>(a.u64()) : -1;
        const uint32_t cbs = a.u();
        if (!cbs || memory.regionEnd(cbs) < uint64_t(cbs) + 20) { cpu.r[0] = 0; return true; }
        const uint32_t get = memory.read<uint32_t>(cbs + 4);
        if (direct && get) {
            const uint32_t release_pointer = memory.read<uint32_t>(cbs + 8);
            std::string said;
            uint64_t answered = 0;
            const bool asked = objc.callGuestPointer(get, {info}, {}, &answered, &said);
            const uint32_t bytes_at = asked ? static_cast<uint32_t>(answered) : 0;
            // The length the guest stated, held to what is there to read: an
            // image that needs more is given more when it is made.
            const uint64_t there = bytes_at ? memory.regionEnd(bytes_at) : 0;
            const uint64_t room = there > bytes_at ? there - bytes_at : 0;
            const uint32_t told = static_cast<uint32_t>(
                std::min<uint64_t>({size > 0 ? static_cast<uint64_t>(size) : 1, room, 64u << 20}));
            CGDataProviderRef over = told ? makeGuestProvider(memory, bytes_at, told) : nullptr;
            if (bytes_at && release_pointer) {
                uint64_t ignored = 0;
                objc.callGuestPointer(release_pointer, {info, bytes_at}, {}, &ignored, &said);
            }
            if (!said.empty())
                NSLog(@"ios32: CGDataProviderCreateDirect: the guest's callback: %s", said.c_str());
            if (over) {
                static std::atomic<int> noted{0};
                if (noted.fetch_add(1, std::memory_order_relaxed) < 4)
                    NSLog(@"ios32: a direct data provider reads the guest's bytes at %#x, which "
                          @"getBytePointer answered; %lld bytes stated", bytes_at, (long long)size);
                give((void*)over);
                return true;
            }
        }
        const uint32_t rewind = direct ? 0 : memory.read<uint32_t>(cbs + 12);
        const uint32_t get_at = direct ? memory.read<uint32_t>(cbs + 12) : 0;
        const uint32_t release = memory.read<uint32_t>(cbs + 16);
        constexpr uint32_t kChunk = 64 * 1024;
        constexpr uint64_t kMost = 256ull << 20;
        const uint32_t scratch = objc.allocGuest(kChunk);
        NSMutableData* bytes = [NSMutableData data];
        std::string why;
        uint64_t r = 0;
        if (scratch && rewind) objc.callGuestPointer(rewind, {info}, {}, &r, &why);
        while (scratch && bytes.length < kMost) {
            if (direct) {
                if (!get_at || static_cast<int64_t>(bytes.length) >= size) break;
                const uint64_t pos = bytes.length;
                const uint32_t want = static_cast<uint32_t>(
                    std::min<int64_t>(kChunk, size - static_cast<int64_t>(pos)));
                if (!objc.callGuestPointer(get_at, {info, scratch, static_cast<uint32_t>(pos),
                                                   static_cast<uint32_t>(pos >> 32)},
                                    {want}, &r, &why))
                    break;
            } else {
                if (!get || !objc.callGuestPointer(get, {info, scratch, kChunk}, {}, &r, &why)) break;
            }
            const uint32_t got = std::min<uint32_t>(static_cast<uint32_t>(r), kChunk);
            if (!got) break;
            [bytes appendBytes:memory.host(scratch) length:got];
        }
        if (release) objc.callGuestPointer(release, {info}, {}, &r, &why);
        if (!why.empty()) NSLog(@"ios32: %s: the guest's callback: %s", sym.c_str() + 1, why.c_str());
        give((void*)CGDataProviderCreateWithCFData((__bridge CFDataRef)bytes));
        return true;
    }
    // MapKit's region for a map rect, done as MapKit does it: the corners
    // through the spherical Mercator map points are measured in -- a world
    // 2^28 points square -- and the region is their midpoint and their
    // difference. MKMapRect and MKCoordinateRegion are four doubles each, the
    // rect by value in r1 onward and the region back through r0.
    if (sym == "_MKCoordinateRegionForMapRect") {
        ++calls_;
        const uint32_t out = a.u();
        double v[4];
        for (double& d : v) {
            const uint64_t bits = a.u64();
            memcpy(&d, &bits, 8);
        }
        constexpr double kWorld = 268435456.0;
        auto lon = [&](double x) { return x / kWorld * 360.0 - 180.0; };
        auto lat = [&](double y) {
            return atan(sinh(M_PI * (1.0 - 2.0 * y / kWorld))) * 180.0 / M_PI;
        };
        const double top = lat(v[1]), bottom = lat(v[1] + v[3]);
        const double left = lon(v[0]), right = lon(v[0] + v[2]);
        const double region[4] = {lat(v[1] + v[3] / 2), lon(v[0] + v[2] / 2), top - bottom,
                                  right - left};
        if (out && memory.regionEnd(out) >= uint64_t(out) + 32) memory.writeBytes(out, region, 32);
        cpu.r[0] = out;
        return true;
    }
    if (sym == "_CTFontCreateWithName") {
        ++calls_;
        auto name = static_cast<CFStringRef>(obj(a.u()));
        const CGFloat size = a.cgf();
        CGAffineTransform m;
        const bool has_m = transformAt(a.u(), &m);
        give((void*)CTFontCreateWithName(name ? name : CFSTR("Helvetica"), size,
                                         has_m ? &m : nullptr));
        return true;
    }
    // Per-glyph rectangles and advances, which come back in CGFloats of four
    // bytes; the union of the rectangles and the sum of the advances are the
    // answers. The bounding rect is sixteen bytes and so comes back through
    // the caller's room in r0.
    if (sym == "_CTFontGetBoundingRectsForGlyphs" || sym == "_CTFontGetAdvancesForGlyphs") {
        ++calls_;
        const bool rects = sym == "_CTFontGetBoundingRectsForGlyphs";
        const uint32_t out = rects ? a.u() : 0;
        auto font = static_cast<CTFontRef>(obj(a.u()));
        const CTFontOrientation orientation = static_cast<CTFontOrientation>(a.u());
        const uint32_t glyphs_at = a.u(), each_at = a.u();
        const int32_t count = static_cast<int32_t>(a.u());
        std::vector<CGGlyph> glyphs(count > 0 ? static_cast<size_t>(count) : 0);
        if (count > 0) {
            if (count > (1 << 20) || memory.regionEnd(glyphs_at) < uint64_t(glyphs_at) + 2ull * count) {
                cpu.r[0] = out;
                return true;
            }
            memcpy(glyphs.data(), memory.host(glyphs_at), 2ull * count);
        }
        if (rects) {
            std::vector<CGRect> each(glyphs.size());
            const CGRect all = font ? CTFontGetBoundingRectsForGlyphs(font, orientation, glyphs.data(),
                                                                       each_at ? each.data() : nullptr,
                                                                       count)
                                    : CGRectZero;
            for (size_t i = 0; each_at && i < each.size(); ++i) {
                const float f[4] = {(float)each[i].origin.x, (float)each[i].origin.y,
                                    (float)each[i].size.width, (float)each[i].size.height};
                if (memory.regionEnd(each_at + 16 * i) >= uint64_t(each_at + 16 * i) + 16)
                    memory.writeBytes(each_at + 16 * static_cast<uint32_t>(i), f, 16);
            }
            const float f[4] = {(float)all.origin.x, (float)all.origin.y, (float)all.size.width,
                                (float)all.size.height};
            if (out && memory.regionEnd(out) >= uint64_t(out) + 16) memory.writeBytes(out, f, 16);
            cpu.r[0] = out;
            return true;
        }
        std::vector<CGSize> each(glyphs.size());
        const double total = font ? CTFontGetAdvancesForGlyphs(font, orientation, glyphs.data(),
                                                              each_at ? each.data() : nullptr, count)
                                  : 0;
        for (size_t i = 0; each_at && i < each.size(); ++i) {
            const float f[2] = {(float)each[i].width, (float)each[i].height};
            if (memory.regionEnd(each_at + 8 * i) >= uint64_t(each_at + 8 * i) + 8)
                memory.writeBytes(each_at + 8 * static_cast<uint32_t>(i), f, 8);
        }
        uint64_t bits;
        memcpy(&bits, &total, 8);
        cpu.r[0] = static_cast<uint32_t>(bits);
        cpu.r[1] = static_cast<uint32_t>(bits >> 32);
        return true;
    }
    if (sym == "_CTFontCreateCopyWithSymbolicTraits") {
        ++calls_;
        auto font = static_cast<CTFontRef>(obj(a.u()));
        const CGFloat size = a.cgf();
        CGAffineTransform m;
        const bool has_m = transformAt(a.u(), &m);
        const CTFontSymbolicTraits value = a.u(), mask = a.u();
        give(font ? (void*)CTFontCreateCopyWithSymbolicTraits(font, size, has_m ? &m : nullptr,
                                                              value, mask)
                  : nullptr);
        return true;
    }
    if (sym == "_CTLineGetTypographicBounds" ||
        sym == "_CTRunGetTypographicBounds") {
        ++calls_;
        const bool run = sym == "_CTRunGetTypographicBounds";
        void* which = obj(a.u());
        CFRange r = run ? cfrange() : CFRangeMake(0, 0);
        const uint32_t ascent_at = a.u(), descent_at = a.u(), leading_at = a.u();
        CGFloat ascent = 0, descent = 0, leading = 0;
        double width = 0;
        if (which) {
            width = run ? CTRunGetTypographicBounds((CTRunRef)which, r, &ascent,
                                                    &descent, &leading)
                        : CTLineGetTypographicBounds((CTLineRef)which, &ascent,
                                                     &descent, &leading);
        }
        putf(ascent_at, ascent);
        putf(descent_at, descent);
        putf(leading_at, leading);
        // The width comes back as a double on both sides -- it is a `double`
        // in the header and not a CGFloat -- so it rides home in the pair the
        // guest reads a double out of.
        uint64_t bits;
        memcpy(&bits, &width, 8);
        cpu.r[0] = static_cast<uint32_t>(bits);
        cpu.r[1] = static_cast<uint32_t>(bits >> 32);
        return true;
    }
    if (sym == "_CTRunDelegateCreate") {
        ++calls_;
        const uint32_t cbs = a.u();
        const uint32_t refcon = a.u();
        // Version 1 is the only one Core Text has ever defined, and the field
        // offsets below are its layout. A guest that says anything else is not
        // describing this struct, and reading it as though it were would take
        // four function pointers out of the wrong words.
        const uint32_t version = cbs ? memory.read<uint32_t>(cbs) : 0;
        if (!cbs || version != kCTRunDelegateVersion1) {
            if (cbs) {
                NSLog(@"ios32: CTRunDelegateCreate refused: callbacks say "
                      @"version %u and only 1 has a known layout", version);
            }
            ret(0);
            return true;
        }
        auto* d = new GuestRunDelegate();
        d->objc = &objc;
        d->refcon = refcon;
        d->dealloc_fn = memory.read<uint32_t>(cbs + 4);
        d->ascent_fn = memory.read<uint32_t>(cbs + 8);
        d->descent_fn = memory.read<uint32_t>(cbs + 12);
        d->width_fn = memory.read<uint32_t>(cbs + 16);
        CTRunDelegateCallbacks host = {};
        host.version = kCTRunDelegateVersion1;
        // dealloc unconditionally, because it is what frees the record above
        // whether or not the guest asked to be told. The three measurements
        // are only offered when the guest supplied one: Core Text has its own
        // answer for a callback that is absent, and a thunk that returned zero
        // instead would be a different answer wearing the same face.
        host.dealloc = runDelegateDealloc;
        host.getAscent = d->ascent_fn ? runDelegateAscent : nullptr;
        host.getDescent = d->descent_fn ? runDelegateDescent : nullptr;
        host.getWidth = d->width_fn ? runDelegateWidth : nullptr;
        CTRunDelegateRef del = CTRunDelegateCreate(&host, d);
        if (!del) {
            delete d;
            ret(0);
            return true;
        }
        give((void*)del);
        return true;
    }
    if (sym == "_CTRunDelegateGetRefCon") {
        ++calls_;
        // The guest's own refCon and not the record's address: the guest gave
        // a word and expects that word back. A delegate this side did not make
        // has no record behind it, so it answers zero rather than a host
        // pointer the guest would go on to dereference.
        auto del = static_cast<CTRunDelegateRef>(obj(a.u()));
        void* refcon = del ? CTRunDelegateGetRefCon(del) : nullptr;
        auto* d = static_cast<GuestRunDelegate*>(refcon);
        ret(d && d->objc ? d->refcon : 0);
        return true;
    }
    if (sym == "_CTLineGetOffsetForStringIndex") {
        ++calls_;
        auto line = static_cast<CTLineRef>(obj(a.u()));
        const CFIndex index = static_cast<int32_t>(a.u());
        const uint32_t secondary_at = a.u();
        CGFloat secondary = 0;
        const CGFloat primary =
            line ? CTLineGetOffsetForStringIndex(line, index, &secondary) : 0;
        putf(secondary_at, secondary);
        retf(primary);
        return true;
    }
    if (sym == "_CTFrameGetLineOrigins") {
        ++calls_;
        auto frame = static_cast<CTFrameRef>(obj(a.u()));
        CFRange r = cfrange();
        const uint32_t out = a.u();
        if (!frame || !out) return true;
        // A zero length means "to the end", which is what the caller almost
        // always passes and what decides how much of its array to fill.
        CFIndex n = r.length;
        if (n <= 0) {
            CFArrayRef lines = CTFrameGetLines(frame);
            n = lines ? CFArrayGetCount(lines) - r.location : 0;
        }
        if (n <= 0 || n > (1 << 20)) return true;
        if (memory.regionEnd(out) <
            static_cast<uint64_t>(out) + static_cast<uint64_t>(n) * 8) {
            return true;
        }
        std::vector<CGPoint> origins(static_cast<size_t>(n));
        CTFrameGetLineOrigins(frame, CFRangeMake(r.location, n), origins.data());
        for (CFIndex i = 0; i < n; ++i) {
            const float x = static_cast<float>(origins[i].x);
            const float y = static_cast<float>(origins[i].y);
            uint32_t bits;
            memcpy(&bits, &x, 4);
            memory.write<uint32_t>(out + static_cast<uint32_t>(i) * 8, bits);
            memcpy(&bits, &y, 4);
            memory.write<uint32_t>(out + static_cast<uint32_t>(i) * 8 + 4, bits);
        }
        return true;
    }
    if (sym == "_CTFramesetterSuggestFrameSizeWithConstraints") {
        ++calls_;
        // A CGSize is two words and does not fit in one, so the caller's
        // buffer comes first and everything shifts along.
        const uint32_t out = a.u();
        auto fs = static_cast<CTFramesetterRef>(obj(a.u()));
        CFRange r = cfrange();
        auto attrs = static_cast<CFDictionaryRef>(obj(a.u()));
        const CGFloat w = a.cgf(), h = a.cgf();
        const uint32_t fit_at = a.u();
        CFRange fit = CFRangeMake(0, 0);
        CGSize got = CGSizeZero;
        if (fs) {
            got = CTFramesetterSuggestFrameSizeWithConstraints(
                fs, r, attrs, CGSizeMake(w, h), &fit);
        }
        if (fit_at && memory.regionEnd(fit_at) >= static_cast<uint64_t>(fit_at) + 8) {
            memory.write<uint32_t>(fit_at, static_cast<uint32_t>(fit.location));
            memory.write<uint32_t>(fit_at + 4, static_cast<uint32_t>(fit.length));
        }
        stret(out, {got.width, got.height});
        return true;
    }
    // A paragraph style from an array of {specifier, size, pointer-to-value}
    // is made in foundation() (foundation_typed_values.mm), beside the
    // asking of a value back, by one table of what each specifier names.
    // A font copied with a different size, transform or descriptor, and the
    // outline of one glyph. All three take the transform through a pointer,
    // which is the refusal.
    if (sym == "_CTFontCreateCopyWithAttributes" ||
        sym == "_CTFontCreateWithFontDescriptor" ||
        sym == "_CTFontCreatePathForGlyph") {
        ++calls_;
        void* first = obj(a.u());
        if (sym == "_CTFontCreatePathForGlyph") {
            const auto glyph = static_cast<CGGlyph>(a.u());
            CGAffineTransform m;
            const bool has_m = transformAt(a.u(), &m);
            give(first ? (void*)CTFontCreatePathForGlyph((CTFontRef)first, glyph,
                                                         has_m ? &m : nullptr)
                       : nullptr);
            return true;
        }
        const CGFloat size = a.cgf();
        CGAffineTransform m;
        const bool has_m = transformAt(a.u(), &m);
        if (sym == "_CTFontCreateWithFontDescriptor") {
            give(first ? (void*)CTFontCreateWithFontDescriptor(
                             (CTFontDescriptorRef)first, size,
                             has_m ? &m : nullptr)
                       : nullptr);
        } else {
            auto descriptor = static_cast<CTFontDescriptorRef>(obj(a.u()));
            give(first ? (void*)CTFontCreateCopyWithAttributes(
                             (CTFontRef)first, size, has_m ? &m : nullptr,
                             descriptor)
                       : nullptr);
        }
        return true;
    }
    // A run's glyph positions, into the caller's own array.
    if (sym == "_CTRunGetPositions") {
        ++calls_;
        auto run = static_cast<CTRunRef>(obj(a.u()));
        CFRange r = cfrange();
        const uint32_t out = a.u();
        if (!run || !out) return true;
        CFIndex n = r.length;
        if (n <= 0) n = CTRunGetGlyphCount(run) - r.location;
        if (n <= 0 || n > (1 << 20)) return true;
        if (memory.regionEnd(out) < out + static_cast<uint64_t>(n) * 8) return true;
        std::vector<CGPoint> pts(static_cast<size_t>(n));
        CTRunGetPositions(run, CFRangeMake(r.location, n), pts.data());
        for (CFIndex i = 0; i < n; ++i) {
            const float x = static_cast<float>(pts[i].x);
            const float y = static_cast<float>(pts[i].y);
            uint32_t bits;
            memcpy(&bits, &x, 4);
            memory.write<uint32_t>(out + static_cast<uint32_t>(i) * 8, bits);
            memcpy(&bits, &y, 4);
            memory.write<uint32_t>(out + static_cast<uint32_t>(i) * 8 + 4, bits);
        }
        return true;
    }
    // The run's string indices, CFIndex each -- a word here -- and its
    // advances, CGSizes of two floats, into the caller's arrays.
    if (sym == "_CTRunGetStringIndices" || sym == "_CTRunGetAdvances") {
        ++calls_;
        const bool indices = sym == "_CTRunGetStringIndices";
        auto run = static_cast<CTRunRef>(obj(a.u()));
        CFRange r = cfrange();
        const uint32_t out = a.u();
        if (!run || !out) return true;
        CFIndex n = r.length;
        if (n <= 0) n = CTRunGetGlyphCount(run) - r.location;
        if (n <= 0 || n > (1 << 20)) return true;
        const uint32_t width = indices ? 4u : 8u;
        if (memory.regionEnd(out) < out + static_cast<uint64_t>(n) * width) return true;
        if (indices) {
            std::vector<CFIndex> each(static_cast<size_t>(n));
            CTRunGetStringIndices(run, CFRangeMake(r.location, n), each.data());
            for (CFIndex i = 0; i < n; ++i)
                memory.write<int32_t>(out + static_cast<uint32_t>(i) * 4, static_cast<int32_t>(each[i]));
        } else {
            std::vector<CGSize> each(static_cast<size_t>(n));
            CTRunGetAdvances(run, CFRangeMake(r.location, n), each.data());
            for (CFIndex i = 0; i < n; ++i) {
                memory.write<float>(out + static_cast<uint32_t>(i) * 8, static_cast<float>(each[i].width));
                memory.write<float>(out + static_cast<uint32_t>(i) * 8 + 4, static_cast<float>(each[i].height));
            }
        }
        return true;
    }
    // Glyphs drawn at positions of the caller's: CGPoints of two floats,
    // widened. CTFontDrawGlyphs names its font and context and leaves the
    // text matrix to the context. (The CG spelling of it,
    // CGContextShowGlyphsAtPositions, uses the font and size the context was
    // given; it and CGContextShowGlyphsWithAdvances are answered with
    // CGContextShowGlyphsAtPoint, in oldGlyphs.)
    if (sym == "_CTFontDrawGlyphs") {
        ++calls_;
        auto font = static_cast<CTFontRef>(obj(a.u()));
        const uint32_t glyphs_at = a.u(), positions_at = a.u();
        const size_t count = a.u();
        auto c = static_cast<CGContextRef>(obj(a.u()));
        if (!c || !count || count > (1 << 20) ||
            memory.regionEnd(glyphs_at) < glyphs_at + 2ull * count ||
            memory.regionEnd(positions_at) < positions_at + 8ull * count)
            return true;
        std::vector<CGGlyph> g(count);
        memcpy(g.data(), memory.host(glyphs_at), 2 * count);
        std::vector<CGPoint> pos(count);
        for (size_t i = 0; i < count; ++i)
            pos[i] = CGPointMake(memory.read<float>(positions_at + 8 * static_cast<uint32_t>(i)),
                                 memory.read<float>(positions_at + 8 * static_cast<uint32_t>(i) + 4));
        if (font) CTFontDrawGlyphs(font, g.data(), pos.data(), count, c);
        return true;
    }
    // Where each glyph is moved to when set vertically: CGSizes, narrowed.
    if (sym == "_CTFontGetVerticalTranslationsForGlyphs") {
        ++calls_;
        auto font = static_cast<CTFontRef>(obj(a.u()));
        const uint32_t glyphs_at = a.u(), out = a.u();
        const int32_t count = static_cast<int32_t>(a.u());
        if (!font || count <= 0 || count > (1 << 20) ||
            memory.regionEnd(glyphs_at) < glyphs_at + 2ull * count ||
            memory.regionEnd(out) < out + 8ull * count)
            return true;
        std::vector<CGGlyph> g(static_cast<size_t>(count));
        memcpy(g.data(), memory.host(glyphs_at), 2ull * count);
        std::vector<CGSize> each(static_cast<size_t>(count));
        CTFontGetVerticalTranslationsForGlyphs(font, g.data(), each.data(), count);
        for (int32_t i = 0; i < count; ++i) {
            memory.write<float>(out + 8 * static_cast<uint32_t>(i), static_cast<float>(each[i].width));
            memory.write<float>(out + 8 * static_cast<uint32_t>(i) + 4, static_cast<float>(each[i].height));
        }
        return true;
    }
    if (sym == "_CTFontCreateWithGraphicsFont") {
        ++calls_;
        auto graphics = static_cast<CGFontRef>(obj(a.u()));
        const CGFloat size = a.cgf();
        CGAffineTransform m;
        const bool has_m = transformAt(a.u(), &m);
        auto descriptor = static_cast<CTFontDescriptorRef>(obj(a.u()));
        give(graphics ? (void*)CTFontCreateWithGraphicsFont(graphics, size, has_m ? &m : nullptr, descriptor)
                      : nullptr);
        return true;
    }
    // An image with a range of colours keyed out: a minimum and a maximum per
    // component of its colour space, as CGFloats, widened.
    if (sym == "_CGImageCreateWithMaskingColors") {
        ++calls_;
        auto img = static_cast<CGImageRef>(obj(a.u()));
        const uint32_t at = a.u();
        CGColorSpaceRef cs = img ? CGImageGetColorSpace(img) : nullptr;
        const size_t n = cs ? 2 * CGColorSpaceGetNumberOfComponents(cs) : 0;
        if (!img || !n || memory.regionEnd(at) < at + 4ull * n) { ret(0); return true; }
        std::vector<CGFloat> range(n);
        for (size_t i = 0; i < n; ++i) range[i] = memory.read<float>(at + 4 * static_cast<uint32_t>(i));
        give((void*)CGImageCreateWithMaskingColors(img, range.data()));
        return true;
    }
    // The decode array, two CGFloats per component, mirrored into guest
    // memory once per image as CGColorGetComponents' are; null when the image
    // has none, which is most of them.
    if (sym == "_CGImageGetDecode") {
        ++calls_;
        auto img = static_cast<CGImageRef>(obj(a.u()));
        const CGFloat* from = img ? CGImageGetDecode(img) : nullptr;
        CGColorSpaceRef cs = img ? CGImageGetColorSpace(img) : nullptr;
        const size_t n = cs ? 2 * CGColorSpaceGetNumberOfComponents(cs) : 2;
        if (!from) { ret(0); return true; }
        uint32_t& mirror = image_decodes_[img];
        if (!mirror) mirror = objc.allocGuest(static_cast<uint32_t>(n) * 4);
        if (!mirror) { ret(0); return true; }
        for (size_t i = 0; i < n; ++i)
            memory.write<float>(mirror + 4 * static_cast<uint32_t>(i), static_cast<float>(from[i]));
        ret(mirror);
        return true;
    }
    // The three direct pointers into a run's own storage. Each is a host
    // address the guest cannot follow, so each is mirrored -- one mirror per
    // run per kind, refreshed on every call, exactly as CFDataGetBytePtr and
    // CGColorGetComponents are. A run's arrays do not change once it is made,
    // and null is a real answer for all three: it means the run does not keep
    // that array and the caller must ask for a copy instead.
    //
    // And the advances, which are CGSizes where the positions are CGPoints:
    // the same two floats a glyph, kept in a mirror of their own. A guest may
    // lay its text out from them.
    if (sym == "_CTRunGetPositionsPtr" || sym == "_CTRunGetGlyphsPtr" ||
        sym == "_CTRunGetStringIndicesPtr" || sym == "_CTRunGetAdvancesPtr") {
        ++calls_;
        auto run = static_cast<CTRunRef>(obj(a.u()));
        if (!run) { ret(0); return true; }
        const CFIndex n = CTRunGetGlyphCount(run);
        if (n <= 0 || n > (1 << 20)) { ret(0); return true; }
        const bool advances = sym == "_CTRunGetAdvancesPtr";
        const uint32_t width = sym == "_CTRunGetPositionsPtr" || advances ? 8u
                               : sym == "_CTRunGetGlyphsPtr"              ? 2u
                                                                          : 4u;
        const void* from = sym == "_CTRunGetPositionsPtr"
                               ? (const void*)CTRunGetPositionsPtr(run)
                           : advances ? (const void*)CTRunGetAdvancesPtr(run)
                           : sym == "_CTRunGetGlyphsPtr"
                               ? (const void*)CTRunGetGlyphsPtr(run)
                               : (const void*)CTRunGetStringIndicesPtr(run);
        if (!from) { ret(0); return true; }
        // Keyed apart from the positions, which are the same width.
        uint32_t& mirror = run_arrays_[{run, advances ? 9u : width}];
        if (!mirror) mirror = objc.allocGuest(static_cast<size_t>(n) * width);
        if (!mirror) { ret(0); return true; }
        for (CFIndex i = 0; i < n; ++i) {
            const uint32_t at = mirror + static_cast<uint32_t>(i) * width;
            if (width == 2) {
                memory.write<uint16_t>(at, static_cast<const CGGlyph*>(from)[i]);
            } else if (width == 4) {
                memory.write<uint32_t>(at, static_cast<uint32_t>(
                                            static_cast<const CFIndex*>(from)[i]));
            } else {
                const CGPoint p = static_cast<const CGPoint*>(from)[i];
                const float x = static_cast<float>(p.x);
                const float y = static_cast<float>(p.y);
                uint32_t bits;
                memcpy(&bits, &x, 4);
                memory.write<uint32_t>(at, bits);
                memcpy(&bits, &y, 4);
                memory.write<uint32_t>(at + 4, bits);
            }
        }
        ret(mirror);
        return true;
    }

    // A run of an array into the caller's own buffer, member by member as
    // handles. Same statement as CFDictionaryGetKeysAndValues, with the count
    // in the signature this time.
    if (sym == "_CFArrayGetValues") {
        ++calls_;
        auto arr = static_cast<CFArrayRef>(obj(a.u()));
        const CFIndex loc = static_cast<int32_t>(a.u());
        const CFIndex len = static_cast<int32_t>(a.u());
        const uint32_t out = a.u();
        if (!arr || !out || len <= 0 || len > (1 << 20)) return true;
        if (loc < 0 || loc + len > CFArrayGetCount(arr)) return true;
        if (memory.regionEnd(out) < out + static_cast<uint64_t>(len) * 4) return true;
        std::vector<const void*> members(static_cast<size_t>(len));
        CFArrayGetValues(arr, CFRangeMake(loc, len), members.data());
        // An array of plain pointers holds the guest's own words, and they go
        // back as themselves -- what CFArrayGetValueAtIndex answers for one.
        const bool plain = objc.holdsPlainPointers(arr);
        for (CFIndex i = 0; i < len; ++i) {
            const void* m = members[i];
            memory.write<uint32_t>(out + static_cast<uint32_t>(i) * 4,
                                plain ? static_cast<uint32_t>(reinterpret_cast<uintptr_t>(m))
                                      : m ? objc.handleFor(const_cast<void*>(m)) : 0);
        }
        return true;
    }
    // Characters out of a string in a named encoding. The `usedBufLen`
    // out-parameter is a CFIndex, which is four bytes there and eight here --
    // the refusal -- and everything else travels as itself.
    if (sym == "_CFStringGetBytes") {
        ++calls_;
        auto s = static_cast<CFStringRef>(obj(a.u()));
        const CFIndex loc = static_cast<int32_t>(a.u());
        const CFIndex len = static_cast<int32_t>(a.u());
        const auto encoding = static_cast<CFStringEncoding>(a.u());
        const auto lossByte = static_cast<UInt8>(a.u());
        const bool external = a.u() != 0;
        const uint32_t buffer_at = a.u();
        const CFIndex max = static_cast<int32_t>(a.u());
        const uint32_t used_at = a.u();
        CFIndex used = 0;
        CFIndex converted = 0;
        if (s && len >= 0 && loc >= 0 && loc + len <= CFStringGetLength(s)) {
            const bool room = !buffer_at || max <= 0 ||
                              memory.regionEnd(buffer_at) >=
                                  buffer_at + static_cast<uint64_t>(max);
            if (room) {
                converted = CFStringGetBytes(
                    s, CFRangeMake(loc, len), encoding, lossByte, external,
                    buffer_at ? static_cast<UInt8*>(memory.host(buffer_at)) : nullptr,
                    buffer_at ? max : 0, &used);
            }
        }
        if (used_at && memory.regionEnd(used_at) >= static_cast<uint64_t>(used_at) + 4) {
            memory.write<uint32_t>(used_at, static_cast<uint32_t>(used));
        }
        ret(static_cast<uint32_t>(converted));
        return true;
    }
    // A path that is one rectangle, with an optional transform through a
    // pointer -- the same six CGFloats as CGPathAddPath's.
    if (sym == "_CGPathCreateWithRect") {
        ++calls_;
        const CGRect r = rect();
        CGAffineTransform m;
        const bool has_m = transformAt(a.u(), &m);
        give((void*)CGPathCreateWithRect(r, has_m ? &m : nullptr));
        return true;
    }
    // A dash pattern: an array of CGFloats whose length is passed, so there is
    // nothing to work out here either -- only to widen.
    if (sym == "_CGContextSetLineDash") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        const CGFloat phase = a.cgf();
        const uint32_t at = a.u();
        const size_t n = a.u();
        std::vector<CGFloat> lengths;
        if (at && n && n <= (1u << 16) &&
            memory.regionEnd(at) >= at + static_cast<uint64_t>(n) * 4) {
            for (size_t i = 0; i < n; ++i) {
                float f;
                const uint32_t bits = memory.read<uint32_t>(at + static_cast<uint32_t>(i) * 4);
                memcpy(&f, &bits, 4);
                lengths.push_back(f);
            }
        }
        if (c) {
            CGContextSetLineDash(c, phase,
                                 lengths.empty() ? nullptr : lengths.data(),
                                 lengths.size());
        }
        return true;
    }

    // ----------------------------------------- SystemConfiguration
    //
    // Reachability, answered rather than measured. An app of this era asks at
    // launch whether it can reach its scoreboard, and one can refuse to
    // finish launching if it cannot even ask -- so the question has to be
    // answerable. What it is told is that the network is there: the request
    // that follows either works or fails on its own, which is the same thing
    // the app would have seen on a phone whose signal dropped a moment after
    // the check. Telling it the opposite would mean exercising an offline
    // path that the real API almost never reported on a device with wifi.
    //
    // The target is a real CFAllocator-managed object only so that CFRelease
    // has something valid to take back; nothing reads it.
    if (sym == "_SCNetworkReachabilityCreateWithName" ||
        sym == "_SCNetworkReachabilityCreateWithAddress" ||
        sym == "_SCNetworkReachabilityCreateWithAddressPair") {
        ++calls_;
        a.u();  // allocator
        a.u();  // the name or sockaddr, which is not consulted
        if (sym == "_SCNetworkReachabilityCreateWithAddressPair") a.u();  // and the remote one
        give((void*)CFStringCreateWithCString(nullptr, "ios32.reachability",
                                              kCFStringEncodingUTF8));
        return true;
    }
    // The proxy dictionary, which SystemConfiguration only ever published on
    // the Mac and an app of 2010 imported anyway. CFNetwork's own answer has
    // the same keys -- HTTPEnable, HTTPProxy, HTTPPort -- and is what an iOS
    // caller is told to ask instead. A game reads it before its score server's
    // request.
    if (sym == "_SCDynamicStoreCopyProxies") {
        ++calls_;
        a.u();  // the store, which may be null for "a temporary session"
        give((void*)CFNetworkCopySystemProxySettings());
        return true;
    }
    if (sym == "_SCNetworkReachabilityGetFlags") {
        ++calls_;
        a.u();  // the target
        uint32_t out = a.u();
        // kSCNetworkReachabilityFlagsReachable, and nothing else: no demand
        // for a connection, no transient state, no cellular caveat.
        if (out) memory.write<uint32_t>(out, 1u << 1);
        ret(1);  // TRUE -- the flags could be determined
        return true;
    }
    // The callback would report a change that never comes, so registering one
    // is remembering nothing. Answering TRUE keeps the caller on the path it
    // takes when reachability is working.
    if (sym == "_SCNetworkReachabilitySetCallback" ||
        sym == "_SCNetworkReachabilityScheduleWithRunLoop" ||
        sym == "_SCNetworkReachabilityUnscheduleFromRunLoop" ||
        // The queue form of the same registration. Reachability's own
        // documentation says a null queue unschedules, so a caller that
        // passes one is asking for exactly what this does anyway, and one
        // that passes a queue gets the same silence as the run-loop form.
        sym == "_SCNetworkReachabilitySetDispatchQueue") {
        ++calls_;
        ret(1);
        return true;
    }
    // The byte range of one part of a URL, inside the string the URL was made
    // from. A CFRange is two CFIndexes, four bytes each in the guest against
    // eight here, so it neither returns nor writes back as itself.
    if (sym == "_CFURLGetByteRangeForComponent") {
        ++calls_;
        const uint32_t out = a.u();
        auto url = static_cast<CFURLRef>(obj(a.u()));
        const auto part = static_cast<CFURLComponentType>(a.i());
        const uint32_t with_separators_at = a.u();
        CFRange separators = CFRangeMake(kCFNotFound, 0);
        CFRange got = url ? CFURLGetByteRangeForComponent(url, part, &separators)
                          : CFRangeMake(kCFNotFound, 0);
        if (with_separators_at &&
            memory.regionEnd(with_separators_at) >=
                static_cast<uint64_t>(with_separators_at) + 8) {
            memory.write<uint32_t>(with_separators_at,
                                static_cast<uint32_t>(separators.location));
            memory.write<uint32_t>(with_separators_at + 4,
                                static_cast<uint32_t>(separators.length));
        }
        // Two integers rather than two CGFloats, so this is not stret's shape:
        // it writes floats.
        if (out && memory.regionEnd(out) >= static_cast<uint64_t>(out) + 8) {
            memory.write<uint32_t>(out, static_cast<uint32_t>(got.location));
            memory.write<uint32_t>(out + 4, static_cast<uint32_t>(got.length));
        }
        ret(out);
        return true;
    }
    // Which version of a library this image was linked against, and which one
    // it found. A guest of this age asks in order to decide whether a symbol
    // it wants exists -- and the honest answer is about *this* process, which
    // is the one the call will actually reach.
    if (sym == "_NSVersionOfLinkTimeLibrary" ||
        sym == "_NSVersionOfRunTimeLibrary") {
        ++calls_;
        const uint32_t name_at = a.u();
        std::string name;
        for (uint32_t i = 0; name_at && i < 256; ++i) {
            const uint32_t at = name_at + i;
            if (memory.regionEnd(at) < static_cast<uint64_t>(at) + 1) break;
            const char c = static_cast<char>(memory.read<uint8_t>(at));
            if (!c) break;
            name.push_back(c);
        }
        const int32_t v =
            name.empty() ? -1
            : sym == "_NSVersionOfLinkTimeLibrary"
                ? NSVersionOfLinkTimeLibrary(name.c_str())
                : NSVersionOfRunTimeLibrary(name.c_str());
        ret(static_cast<uint32_t>(v));
        return true;
    }
    // Everything in a set, into an array the caller owns. A bounce, and it has
    // to be: what CFSetGetValues writes are host pointers, sixty-four bits
    // each and meaningless to a guest that holds thirty-two -- so the values
    // are taken here and put over one word at a time as handles, exactly the
    // way -getObjects:range: and -getObjects:andKeys: are done in
    // objc_bridge.mm. Writing the host's own pointers into a guest buffer is a
    // defect this project has shipped once already: libswiftCore's array
    // subscript retained one of them and read an isa out of an address nothing
    // maps. libswiftFoundation is what imports this, turning a CFSet into a
    // Swift Set.
    //
    // The count comes from the set rather than from the caller, because the
    // API has nowhere for the caller to say -- CFSetGetValues fills as many as
    // the set holds and the caller is required to have made room. So the room
    // is checked before anything is written, and a buffer that is too small
    // for what the set holds is left alone rather than run off the end of.
    if (sym == "_CFSetGetValues") {
        ++calls_;
        auto set = static_cast<CFSetRef>(obj(a.u()));
        const uint32_t out = a.u();
        const CFIndex n = set ? CFSetGetCount(set) : 0;
        if (!set || !out || n <= 0) return true;
        if (memory.regionEnd(out) < static_cast<uint64_t>(out) + n * 4) {
            if (err) {
                *err = "CFSetGetValues: the guest's array has no room for the "
                       "set's " + std::to_string(static_cast<long long>(n)) +
                       " values";
            }
            return false;
        }
        std::vector<const void*> values(static_cast<size_t>(n), nullptr);
        CFSetGetValues(set, values.data());
        // A set made with no retain is a set of the guest's own words, and
        // they go back as they came in -- the rule foundation()'s CFSet arms
        // keep, which this one, reached first, did not. Titanium's
        // +[KrollBridge krollBridgeExists:] walks its registry this way and
        // compares each word with a bridge pointer; handed handles instead, it
        // never finds its own bridge, and every module require() returns comes
        // back to JavaScript as null.
        const bool plain = objc.holdsPlainPointers(set);
        for (CFIndex k = 0; k < n; ++k) {
            const uint32_t word =
                plain ? static_cast<uint32_t>(reinterpret_cast<uintptr_t>(values[k]))
                : values[k] ? objc.handleFor(const_cast<void*>(values[k]))
                            : 0u;
            memory.write<uint32_t>(out + static_cast<uint32_t>(k) * 4, word);
        }
        return true;
    }
    // Where one string occurs inside another. The range to search arrives as
    // two guest words the way CFStringTransform's does, and the answer goes
    // back through a CFRange the caller allocated -- which is eight bytes over
    // there and sixteen here, because a CFIndex is a long. Written as two
    // words for that reason: the host's own struct copied out would put the
    // location in the first two words and the length past the end of what the
    // guest reserved.
    if (sym == "_CFStringFindWithOptions") {
        ++calls_;
        auto s = static_cast<CFStringRef>(obj(a.u()));
        auto find = static_cast<CFStringRef>(obj(a.u()));
        CFRange within = CFRangeMake(a.i(), a.i());
        CFStringCompareFlags options = a.u();
        const uint32_t out = a.u();
        CFRange got = CFRangeMake(kCFNotFound, 0);
        // Only within the string, because CFStringFindWithOptions raises on a
        // range that runs past the end and a raise out of here is not
        // something the guest asked for.
        const CFIndex len = s ? CFStringGetLength(s) : 0;
        const bool sane = s && find && within.location >= 0 &&
                          within.length >= 0 &&
                          within.location + within.length <= len;
        const Boolean found = sane && CFStringFindWithOptions(s, find, within,
                                                              options, &got);
        if (out && memory.regionEnd(out) >= static_cast<uint64_t>(out) + 8) {
            memory.write<int32_t>(out, static_cast<int32_t>(found ? got.location
                                                               : kCFNotFound));
            memory.write<int32_t>(out + 4,
                               static_cast<int32_t>(found ? got.length : 0));
        }
        ret(found ? 1 : 0);
        return true;
    }
    if (sym == "_CFStringTransform") {
        ++calls_;
        CFMutableStringRef s = static_cast<CFMutableStringRef>(obj(a.u()));
        // The range is a CFRange of two CFIndex, four bytes each in the guest.
        CFRange range = CFRangeMake(a.i(), a.i());
        CFStringRef t = static_cast<CFStringRef>(obj(a.u()));
        Boolean reverse = a.u() != 0;
        ret(s && t ? CFStringTransform(s, &range, t, reverse) : false);
        return true;
    }

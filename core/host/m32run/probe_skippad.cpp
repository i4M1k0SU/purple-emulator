// Part of core/host/m32run.cpp: main's probe --skippad.
        if (do_skippad) {
            hdr("the byte a pixel format skips, in what the host draws from");
            // A pixel of eight bits a component and thirty-two in all, with an
            // alpha info that says the fourth byte is skipped. iPhone OS
            // skipped it; a guest that filled its frame itself left it zero;
            // and the simulator's CoreGraphics composites such an image, into
            // a destination without alpha, as if the byte were its alpha. See
            // SkipPad in core/src/bridge/cg_bridge.mm.
            //
            // This host's CoreGraphics skips the byte, so no picture drawn
            // here shows the difference. What can be asked is what the bridge
            // hands the host: the bytes of the image it made, read back from
            // the image's provider. Every skipped byte is 0xFF, every colour
            // byte is the guest's, and the guest's buffer is as the guest
            // left it.
            //
            // The C calls themselves are in the half of the bridge built for
            // the phone. What they end in is not, and is asked here as they
            // ask it: CgBridge::bitmapContextImage is the whole of
            // _CGBitmapContextCreateImage, guestProvider of
            // _CGDataProviderCreateWithData, providerForImage what
            // _CGImageCreate makes its image from, and refreshImage what
            // _CGContextDrawImage does before it draws.
            const uint32_t scratch = 0xC0300000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            constexpr uint32_t kW = 4, kH = 3;
            // The guest's frame: three colour bytes that differ from pixel to
            // pixel and from each other, and in the byte the format skips a
            // value that is neither -- zero in the first pixel, as the frame
            // that was added onto itself had it everywhere.
            auto fill = [&](uint32_t at, uint32_t bpr, int pad_byte, uint8_t turn) {
                uint8_t* b = static_cast<uint8_t*>(memory.host(at));
                memset(b, 0xEE, bpr * kH);
                for (uint32_t y = 0; y < kH; ++y)
                    for (uint32_t x = 0; x < kW; ++x) {
                        const uint32_t n = y * kW + x;
                        uint8_t* p = b + y * bpr + x * 4;
                        uint8_t colour = static_cast<uint8_t>(0x10 + n * 3 + turn);
                        for (int k = 0; k < 4; ++k)
                            p[k] = k == pad_byte ? static_cast<uint8_t>(n * 2)
                                                 : static_cast<uint8_t>(colour += 0x20);
                    }
            };
            // An image's bytes against the guest's: the first pixel, how many
            // pixels have the skipped byte 0xFF, how many have the guest's
            // three colour bytes.
            auto read_back = [&](CGImageRef image, uint32_t at, uint32_t bpr, int pad_byte) {
                if (!image) return std::string("no image");
                CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(image));
                if (!data) return std::string("no bytes");
                const uint8_t* got = CFDataGetBytePtr(data);
                const uint8_t* own = static_cast<const uint8_t*>(memory.host(at));
                const size_t have = static_cast<size_t>(CFDataGetLength(data));
                unsigned pads = 0, colours = 0;
                char first[16] = "short";
                for (uint32_t y = 0; y < kH; ++y)
                    for (uint32_t x = 0; x < kW; ++x) {
                        const size_t i = y * bpr + x * 4;
                        if (i + 4 > have) continue;
                        if (!i)
                            snprintf(first, sizeof first, "%02x%02x%02x%02x", got[0], got[1],
                                     got[2], got[3]);
                        bool same = true;
                        for (int k = 0; k < 4; ++k)
                            if (k != pad_byte) same = same && got[i + k] == own[i + k];
                        colours += same;
                        pads += pad_byte >= 0 && got[i + pad_byte] == 0xFF;
                    }
                CFRelease(data);
                return std::string(first) + " pads " + std::to_string(pads) + "/12 colours " +
                       std::to_string(colours) + "/12";
            };
            auto say = [](const std::string& label, const std::string& v) {
                printf("  %-52s  %s\n", label.c_str(), v.c_str());
            };
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            // Where the guest's draws land: a destination of the host's.
            CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef screen = CGBitmapContextCreate(
                nullptr, 8, 6, 8, 32, srgb,
                static_cast<uint32_t>(kCGImageAlphaNoneSkipFirst) | kCGBitmapByteOrder32Little);
            CGColorSpaceRelease(srgb);
            // _CGBitmapContextCreate: the guest's bytes where they are.
            auto context_over = [&](uint32_t at, uint32_t bpr, uint32_t info) {
                return CGBitmapContextCreate(at ? memory.host(at) : nullptr, kW, kH, 8, bpr, space,
                                             info);
            };
            auto context_image = [&](CGContextRef c) {
                return static_cast<CGImageRef>(CgBridge::bitmapContextImage(c));
            };
            auto provider_over = [&](uint32_t at, uint32_t bytes) {
                return static_cast<CGDataProviderRef>(CgBridge::guestProvider(memory, at, bytes));
            };
            // _CGImageCreate, as the call makes it: from the provider the
            // bridge chose where it chose one, and asked again as skip last
            // where no alpha with a spare byte is refused.
            auto image_of = [&](CGDataProviderRef provider, uint32_t bpr, uint32_t info) {
                auto own = static_cast<CGDataProviderRef>(CgBridge::providerForImage(
                    memory, provider, kW, kH, 8, 32, bpr, 3, info));
                CGImageRef made = CGImageCreate(kW, kH, 8, 32, bpr, space, info,
                                                own ? own : provider, nullptr, false,
                                                kCGRenderingIntentDefault);
                if (!made && (info & kCGBitmapAlphaInfoMask) == kCGImageAlphaNone)
                    made = CGImageCreate(
                        kW, kH, 8, 32, bpr, space,
                        (info & ~kCGBitmapAlphaInfoMask) | kCGImageAlphaNoneSkipLast,
                        own ? own : provider, nullptr, false, kCGRenderingIntentDefault);
                if (own) CGDataProviderRelease(own);
                return made;
            };
            // Which byte is the skipped one is CoreGraphics' to say, not this
            // probe's table: an image drawn into a context with alpha, beside
            // one made of the guest's bytes as they are. This host skips the
            // byte, so the two are the same picture only if the byte that was
            // filled is the one it skips.
            auto picture = [&](CGImageRef image) {
                std::vector<uint8_t> px(kW * kH * 4, 0);
                CGContextRef c = CGBitmapContextCreate(px.data(), kW, kH, 8, kW * 4, space,
                                                       kCGImageAlphaPremultipliedLast);
                CGContextSetInterpolationQuality(c, kCGInterpolationNone);
                if (image) CGContextDrawImage(c, CGRectMake(0, 0, kW, kH), image);
                CGContextRelease(c);
                return px;
            };
            auto same_picture = [&](CGImageRef image, uint32_t at, uint32_t bpr, uint32_t info) {
                CFDataRef raw = CFDataCreate(nullptr, static_cast<const UInt8*>(memory.host(at)),
                                             bpr * kH);
                CGDataProviderRef provider = CGDataProviderCreateWithCFData(raw);
                CGImageRef plain = CGImageCreate(kW, kH, 8, 32, bpr, space, info, provider,
                                                 nullptr, false, kCGRenderingIntentDefault);
                const bool same = image && plain && picture(image) == picture(plain) &&
                                  picture(plain)[3] == 0xFF;
                CGImageRelease(plain);
                CGDataProviderRelease(provider);
                CFRelease(raw);
                return std::string(same ? "yes" : "no");
            };
            auto draw = [&](CGImageRef image) {
                CgBridge::refreshImage(memory, image);
                if (image) CGContextDrawImage(screen, CGRectMake(0, 0, 8, 6), image);
            };

            struct Format {
                const char* name;
                uint32_t info;
                int pad_byte;
            };
            const Format formats[] = {
                {"skip first", kCGImageAlphaNoneSkipFirst, 0},
                {"skip first, 32 big", kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Big, 0},
                {"skip first, 32 little", kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little,
                 3},
                {"skip last", kCGImageAlphaNoneSkipLast, 3},
                {"skip last, 32 big", kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big, 3},
                {"skip last, 32 little", kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Little,
                 0},
            };
            uint32_t next = scratch + 0x100;
            auto buffer = [&](uint32_t bytes) {
                const uint32_t at = next;
                next += (bytes + 0x3F) & ~0x3Fu;
                return at;
            };
            for (const Format& f : formats) {
                const std::string name = f.name;
                const uint32_t bpr = kW * 4;
                // A bitmap context over the guest's frame, and its image.
                const uint32_t frame = buffer(bpr * kH);
                fill(frame, bpr, f.pad_byte, 0);
                CGImageRef snap = context_image(context_over(frame, bpr, f.info));
                say(name + ": a context's image", read_back(snap, frame, bpr, f.pad_byte));
                // A provider over the guest's frame, and an image made of it.
                const uint32_t bytes = buffer(bpr * kH);
                fill(bytes, bpr, f.pad_byte, 0);
                CGImageRef made = image_of(provider_over(bytes, bpr * kH), bpr, f.info);
                say(name + ": a provider's image", read_back(made, bytes, bpr, f.pad_byte));
                // The guest writes its next frame and draws the same image.
                fill(bytes, bpr, f.pad_byte, 7);
                draw(made);
                say(name + ": the image drawn after the next frame",
                    read_back(made, bytes, bpr, f.pad_byte));
                say(name + ": drawn, it is the guest's picture",
                    same_picture(made, bytes, bpr, f.info));
                // And the guest's own bytes are what it wrote.
                std::vector<uint8_t> wrote(bpr * kH);
                memcpy(wrote.data(), memory.host(bytes), wrote.size());
                fill(bytes, bpr, f.pad_byte, 7);
                std::vector<uint8_t> first_frame(bpr * kH);
                memcpy(first_frame.data(), memory.host(frame), first_frame.size());
                fill(frame, bpr, f.pad_byte, 0);
                say(name + ": the guest's buffers are as it wrote them",
                    !memcmp(wrote.data(), memory.host(bytes), wrote.size()) &&
                            !memcmp(first_frame.data(), memory.host(frame), first_frame.size())
                        ? "yes"
                        : "no");
            }
            // A row that is not a whole number of words.
            {
                const uint32_t bpr = kW * 4 + 2;
                const uint32_t bytes = buffer(bpr * kH);
                fill(bytes, bpr, 0, 0);
                CGImageRef made =
                    image_of(provider_over(bytes, bpr * kH), bpr, kCGImageAlphaNoneSkipFirst);
                say("rows of 18 bytes: a provider's image", read_back(made, bytes, bpr, 0));
                CFDataRef data =
                    made ? CGDataProviderCopyData(CGImageGetDataProvider(made)) : nullptr;
                say("rows of 18 bytes: the bytes past a row's pixels",
                    data && CFDataGetLength(data) >= 18 && CFDataGetBytePtr(data)[16] == 0xEE &&
                            CFDataGetBytePtr(data)[17] == 0xEE
                        ? "kept"
                        : "changed");
                if (data) CFRelease(data);
            }
            // No alpha said at all and a byte to spare: made as skip last.
            {
                const uint32_t bpr = kW * 4;
                const uint32_t bytes = buffer(bpr * kH);
                fill(bytes, bpr, 3, 0);
                CGImageRef made = image_of(provider_over(bytes, bpr * kH), bpr, kCGImageAlphaNone);
                say("no alpha, 32 bits: a provider's image", read_back(made, bytes, bpr, 3));
            }
            // A provider that is not over a guest buffer: a CFData of the
            // host's. The image has a copy; the data is left alone.
            {
                const uint32_t bpr = kW * 4;
                const uint32_t bytes = buffer(bpr * kH);
                fill(bytes, bpr, 0, 0);
                CFDataRef data = CFDataCreate(
                    nullptr, static_cast<const UInt8*>(memory.host(bytes)), bpr * kH);
                CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
                CGImageRef made = image_of(provider, bpr, kCGImageAlphaNoneSkipFirst);
                say("a data object's provider: its image", read_back(made, bytes, bpr, 0));
                say("a data object's provider: the data itself",
                    !memcmp(CFDataGetBytePtr(data), memory.host(bytes), bpr * kH) ? "kept"
                                                                                 : "changed");
            }
            // A context CoreGraphics allocated, never drawn into: zeroes.
            {
                const uint32_t bpr = kW * 4;
                const uint32_t zeroes = buffer(bpr * kH);
                CGImageRef snap = context_image(context_over(0, bpr, kCGImageAlphaNoneSkipFirst));
                say("a context with bytes of its own: its image", read_back(snap, zeroes, bpr, 0));
            }
            // A format whose fourth byte is alpha is nobody's to fill.
            {
                const uint32_t bpr = kW * 4;
                const uint32_t frame = buffer(bpr * kH);
                fill(frame, bpr, 3, 0);
                CGImageRef snap =
                    context_image(context_over(frame, bpr, kCGImageAlphaPremultipliedLast));
                say("premultiplied last: a context's image", read_back(snap, frame, bpr, -1));
                CGImageRef made =
                    image_of(provider_over(frame, bpr * kH), bpr, kCGImageAlphaPremultipliedLast);
                say("premultiplied last: a provider's image", read_back(made, frame, bpr, -1));
            }
            // A row that is not a whole number of pixels, for a context: a
            // label's bitmap sized from a float width, 120 pixels in rows of
            // 483 bytes. iPhone OS made the context; this host's CoreGraphics
            // refuses it, which the first line says for itself, and
            // CgBridge::bitmapContext is the whole of _CGBitmapContextCreate.
            {
                constexpr size_t kLabelW = 120, kLabelH = 32, kLabelRow = 483;
                const uint32_t bytes = buffer(kLabelRow * kLabelH);
                memset(memory.host(bytes), 0, kLabelRow * kLabelH);
                const uint32_t info = kCGImageAlphaPremultipliedFirst;
                CGContextRef plain = CGBitmapContextCreate(memory.host(bytes), kLabelW, kLabelH, 8,
                                                           kLabelRow, space, info);
                say("rows of 483 bytes for 120 pixels: this host's context",
                    plain ? "made" : "refused");
                if (plain) CGContextRelease(plain);
                CGContextRef c = static_cast<CGContextRef>(CgBridge::bitmapContext(
                    memory.host(bytes), kLabelW, kLabelH, 8, kLabelRow, space, info));
                say("rows of 483 bytes for 120 pixels: the guest's context",
                    !c ? "refused"
                       : "made, " + std::to_string(CGBitmapContextGetWidth(c)) + " wide in rows of " +
                             std::to_string(CGBitmapContextGetBytesPerRow(c)) + ", over " +
                             (CGBitmapContextGetData(c) == memory.host(bytes) ? "the guest's bytes"
                                                                           : "other bytes"));
                // Filled and made an image of, as the label is: the image is
                // there and its last pixel is the fill.
                std::string drawn = "no image";
                if (c) {
                    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
                    CGContextFillRect(c, CGRectMake(0, 0, kLabelW, kLabelH));
                    if (CGImageRef image = context_image(c)) {
                        CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(image));
                        const size_t row = CGImageGetBytesPerRow(image);
                        const size_t last = row * (kLabelH - 1) + (kLabelW - 1) * 4;
                        drawn = std::to_string(CGImageGetWidth(image)) + "x" +
                                std::to_string(CGImageGetHeight(image)) + ", its last pixel " +
                                (data && static_cast<size_t>(CFDataGetLength(data)) >= last + 4 &&
                                         CFDataGetBytePtr(data)[last] == 0xFF &&
                                         CFDataGetBytePtr(data)[last + 3] == 0xFF
                                     ? "filled"
                                     : "not filled");
                        if (data) CFRelease(data);
                        CGImageRelease(image);
                    }
                    CGContextRelease(c);
                }
                say("rows of 483 bytes for 120 pixels: filled, its image", drawn);
                // What is asked again and what is not: a row short of the
                // width, a row of whole pixels, and a pixel of one byte are
                // CoreGraphics' to refuse or make as it does.
                auto row = [&](size_t w, size_t bpc, size_t bpr, CGColorSpaceRef cs, uint32_t i) {
                    return std::to_string(CgBridge::wholePixelRow(w, bpc, bpr, cs, i));
                };
                CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
                say("the row asked again with",
                    "483 for 120: " + row(120, 8, 483, space, info) +
                        ", 481 for 121: " + row(121, 8, 481, space, info) +
                        ", 484 for 120: " + row(120, 8, 484, space, info) +
                        ", 123 of gray for 121: " + row(121, 8, 123, gray, kCGImageAlphaNone) +
                        ", 121 of 16-bit pixels for 60: " +
                        row(60, 5, 121, space, kCGImageAlphaNoneSkipFirst));
                CGColorSpaceRelease(gray);
            }
            CGContextRelease(screen);
            return 0;
        }

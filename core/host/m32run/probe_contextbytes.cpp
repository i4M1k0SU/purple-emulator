// Part of core/host/m32run.cpp: main's probe --contextbytes.
        if (do_contextbytes) {
            hdr("where a bitmap context's bytes are, for the guest");
            // CGBitmapContextGetData of a context CoreGraphics allocated the
            // bytes of. The guest draws into it with calls and reads and
            // writes it through the pointer, by the context's own row, so
            // each has to see what the other did. The call itself is in the
            // graphics half of the bridge, which this harness has not; what
            // it answers with is CgBridge::contextBytes.
            const uint32_t before = bridge.libc().mappings().used();
            CGColorSpaceRef colour = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGColorSpaceRef grey = CGColorSpaceCreateDeviceGray();
            const uint32_t bgra = static_cast<uint32_t>(kCGImageAlphaPremultipliedFirst) |
                                  static_cast<uint32_t>(kCGBitmapByteOrder32Little);
            auto yes = [](bool b) { return b ? "yes" : "NO"; };
            auto in_image = [](CGContextRef c, size_t offset) {
                CGImageRef image = CGBitmapContextCreateImage(c);
                CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(image));
                uint32_t v = 0;
                memcpy(&v, CFDataGetBytePtr(data) + offset, 4);
                CFRelease(data);
                CGImageRelease(image);
                return v;
            };
            struct Case {
                const char* name;
                size_t w, h, bpc, row;
                CGColorSpaceRef space;
                uint32_t info;
            };
            const Case cases[] = {{"a screen", 640, 960, 8, 0, colour, bgra},
                                  {"a small one", 5, 4, 8, 0, colour, bgra},
                                  {"a long row", 100, 30, 8, 1024, colour, bgra},
                                  {"grey", 64, 64, 8, 0, grey, static_cast<uint32_t>(kCGImageAlphaNone)}};
            for (const Case& k : cases) {
                CGContextRef c = CGBitmapContextCreate(nullptr, k.w, k.h, k.bpc, k.row, k.space, k.info);
                const uint32_t at = CgBridge::contextBytes(c, bridge);
                const size_t row = CGBitmapContextGetBytesPerRow(c), last = row * (k.h - 1);
                printf("  %s: rows of %zu, %s\n", k.name, row, at ? "bytes" : "NO BYTES");
                if (at) {
                    const uint32_t end = static_cast<uint32_t>(at + row * k.h);
                    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
                    CGContextFillRect(c, CGRectMake(0, 0, static_cast<CGFloat>(k.w), static_cast<CGFloat>(k.h)));
                    const bool drawn = memory.read<uint32_t>(at) == 0xFFFFFFFF &&
                                       memory.read<uint32_t>(static_cast<uint32_t>(at + last)) == 0xFFFFFFFF;
                    memory.write<uint32_t>(static_cast<uint32_t>(at + last), 0xFF102030);
                    const bool written = in_image(c, last) == 0xFF102030;
                    CGContextFillRect(c, CGRectMake(0, 0, static_cast<CGFloat>(k.w), static_cast<CGFloat>(k.h)));
                    const bool again = memory.read<uint32_t>(static_cast<uint32_t>(at + last)) == 0xFFFFFFFF;
                    printf("    all of it the guest's to write: %s; drawn, and read: %s; written, and in the "
                           "image: %s; drawn over, and read: %s; the same when asked again: %s\n",
                           yes(memory.isWritable(at) && memory.regionEnd(at) >= end), yes(drawn), yes(written),
                           yes(again), yes(CgBridge::contextBytes(c, bridge) == at));
                }
                CGContextRelease(c);
            }
            // Two at once, as a blur has them, and the pages of those that
            // have gone taken out when the next is asked for.
            CGContextRef a = CGBitmapContextCreate(nullptr, 320, 480, 8, 0, colour, bgra);
            CGContextRef b = CGBitmapContextCreate(nullptr, 320, 480, 8, 0, colour, bgra);
            const uint32_t at_a = CgBridge::contextBytes(a, bridge), at_b = CgBridge::contextBytes(b, bridge);
            const uint32_t two = bridge.libc().mappings().used() - before;
            memory.write<uint32_t>(at_a, 0xFF000001);
            memory.write<uint32_t>(at_b, 0xFF000002);
            printf("  two at once are two: %s\n",
                   yes(in_image(a, 0) == 0xFF000001 && in_image(b, 0) == 0xFF000002));
            CGContextRelease(a);
            CGContextRelease(b);
            CGContextRef small = CGBitmapContextCreate(nullptr, 1, 1, 8, 0, colour, bgra);
            CgBridge::contextBytes(small, bridge);
            const uint32_t left = bridge.libc().mappings().used() - before;
            printf("  the pages of those that have gone are given back: %s\n",
                   yes(two >= 2 * 320 * 480 * 4 && left <= 2 * memory.hostPageSize()));
            CGContextRelease(small);
            // Pages given back are the arena's own again.
            const uint32_t fresh = bridge.libc().heap().alloc(4 * 4 * 4);
            CGContextRef own = CGBitmapContextCreate(memory.host(fresh), 4, 4, 8, 16, colour, bgra);
            printf("  over the guest's own buffer, the buffer: %s\n",
                   yes(CgBridge::contextBytes(own, bridge) == fresh));
            CGContextRelease(own);
            bridge.libc().heap().free(fresh);
            printf("  no context, no bytes: %s\n",
                   yes(!CgBridge::contextBytes(nullptr, bridge) && !CgBridge::contextBytes(colour, bridge)));
            CGColorSpaceRelease(colour);
            CGColorSpaceRelease(grey);
            return 0;
        }

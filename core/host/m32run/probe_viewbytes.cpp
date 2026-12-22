// Part of core/host/m32run.cpp: main's probe --viewbytes.
        if (do_viewbytes) {
            hdr("the fourth byte of a view's bytes, in what the host draws from");
            // A guest that asked CGBitmapContextGetData for its view's
            // -drawRect: context writes its frame into a buffer of its own,
            // and the bridge draws that into the context when the -drawRect:
            // returns. The buffer stands for a backing store of iPhone OS:
            // B, G, R and a fourth byte, which an opaque view's store skipped
            // and any other's read as premultiplied alpha. A game that blits
            // its own frame into an opaque view leaves there what its
            // arithmetic left: 0xFF from a plain copy, zero from a blend.
            //
            // The view and its -drawRect: are UIKit's, which the harness has
            // not. What the draw is made from is asked here as flushViewBytes
            // asks it: CgBridge::viewBytesImage is the image drawViewBytes
            // draws. Its format and bytes are read back, the guest's buffer
            // is looked at again, and the image is drawn as the view draws
            // it: over what the last frame left, into a destination without
            // alpha that is not cleared.
            const uint32_t scratch = 0xC0340000u, span = 0x1000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            constexpr uint32_t kW = 4, kH = 3;
            // The guest's frame. The fourth byte is zero in the first row, as
            // a blend leaves it, a value in between in the second and 0xFF in
            // the third; the colours differ from pixel to pixel and are not
            // multiplied by anything.
            const uint8_t fourth[kH] = {0x00, 0x80, 0xFF};
            auto fill = [&](uint32_t at) {
                uint8_t* b = static_cast<uint8_t*>(memory.host(at));
                for (uint32_t y = 0; y < kH; ++y)
                    for (uint32_t x = 0; x < kW; ++x) {
                        const uint32_t n = y * kW + x;
                        uint8_t* p = b + (y * kW + x) * 4;
                        p[0] = static_cast<uint8_t>(0x30 + n * 3);
                        p[1] = static_cast<uint8_t>(0x50 + n * 3);
                        p[2] = static_cast<uint8_t>(0x70 + n * 3);
                        p[3] = fourth[y];
                    }
            };
            auto say = [](const std::string& label, const std::string& v) {
                printf("  %-52s  %s\n", label.c_str(), v.c_str());
            };
            auto format = [](CGImageRef image) {
                if (!image) return std::string("no image");
                const uint32_t info = CGImageGetBitmapInfo(image);
                const uint32_t alpha = info & kCGBitmapAlphaInfoMask;
                const uint32_t order = info & kCGBitmapByteOrderMask;
                std::string s = alpha == kCGImageAlphaNoneSkipFirst        ? "skip first"
                                : alpha == kCGImageAlphaPremultipliedFirst ? "premultiplied first"
                                                                           : "alpha info " +
                                                                                 std::to_string(alpha);
                s += order == kCGBitmapByteOrder32Little ? ", 32 little" : ", another order";
                s += ", " + std::to_string(CGImageGetBitsPerComponent(image)) + " of " +
                     std::to_string(CGImageGetBitsPerPixel(image)) + " bits, rows of " +
                     std::to_string(CGImageGetBytesPerRow(image));
                return s;
            };
            // The image's bytes against the guest's: one pixel of each row,
            // how many fourth bytes are 0xFF and how many pixels have the
            // guest's three colour bytes.
            auto read_back = [&](CGImageRef image, uint32_t at) {
                if (!image) return std::string("no image");
                CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(image));
                if (!data) return std::string("no bytes");
                const uint8_t* got = CFDataGetBytePtr(data);
                const uint8_t* own = static_cast<const uint8_t*>(memory.host(at));
                std::string rows;
                unsigned pads = 0, colours = 0;
                if (static_cast<size_t>(CFDataGetLength(data)) >= kW * kH * 4) {
                    for (uint32_t y = 0; y < kH; ++y) {
                        char one[16];
                        const uint8_t* p = got + y * kW * 4;
                        snprintf(one, sizeof one, "%02x%02x%02x%02x ", p[0], p[1], p[2], p[3]);
                        rows += one;
                    }
                    for (uint32_t n = 0; n < kW * kH; ++n) {
                        pads += got[n * 4 + 3] == 0xFF;
                        colours += !memcmp(got + n * 4, own + n * 4, 3);
                    }
                }
                CFRelease(data);
                return rows + "pads " + std::to_string(pads) + "/12 colours " +
                       std::to_string(colours) + "/12";
            };
            // The view's store as the simulator has it for an opaque view:
            // eight bits, no alpha, and not cleared between draws. The first
            // pixel of each row after the image is drawn `times` over.
            auto drawn = [&](CGImageRef image, int times) {
                std::vector<uint8_t> px(kW * kH * 4, 0);
                CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                CGContextRef c = CGBitmapContextCreate(
                    px.data(), kW, kH, 8, kW * 4, srgb,
                    static_cast<uint32_t>(kCGImageAlphaNoneSkipFirst) | kCGBitmapByteOrder32Little);
                CGColorSpaceRelease(srgb);
                if (!c) return std::string("no context");
                CGContextSetInterpolationQuality(c, kCGInterpolationNone);
                for (int i = 0; image && i < times; ++i)
                    CGContextDrawImage(c, CGRectMake(0, 0, kW, kH), image);
                CGContextRelease(c);
                std::string rows;
                for (uint32_t y = 0; y < kH; ++y) {
                    char one[16];
                    const uint8_t* p = px.data() + y * kW * 4;
                    snprintf(one, sizeof one, "%02x%02x%02x ", p[0], p[1], p[2]);
                    rows += one;
                }
                rows.pop_back();
                return rows;
            };
            const uint32_t frame = scratch + 0x100;
            fill(frame);
            std::vector<uint8_t> wrote(kW * kH * 4);
            memcpy(wrote.data(), memory.host(frame), wrote.size());
            for (const bool opaque : {true, false}) {
                const std::string name = opaque ? "an opaque view" : "a view that is not opaque";
                CGImageRef image = static_cast<CGImageRef>(
                    CgBridge::viewBytesImage(memory.host(frame), kW, kH, opaque));
                say(name + ": the image's format", format(image));
                say(name + ": the image's bytes", read_back(image, frame));
                const std::string once = drawn(image, 1), thrice = drawn(image, 3);
                say(name + ": drawn once", once);
                say(name + ": drawn three times", thrice);
                say(name + ": the third draw shows what the first did",
                    image && once == thrice ? "yes" : "no");
                CGImageRelease(image);
            }
            say("the guest's buffer is as it wrote it",
                !memcmp(wrote.data(), memory.host(frame), wrote.size()) ? "yes" : "no");
            // Nothing to draw is no image, and not a fault.
            say("no bytes, or no size",
                !CgBridge::viewBytesImage(nullptr, kW, kH, true) &&
                        !CgBridge::viewBytesImage(memory.host(frame), 0, kH, true)
                    ? "no image"
                    : "an image");
            return 0;
        }

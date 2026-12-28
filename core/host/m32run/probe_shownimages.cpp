// Part of core/host/m32run.cpp: main's probe --shown-images.
        if (do_shownimages) {
            hdr("an image over a buffer the guest goes on writing, given to a layer");
            // A provider is a copy of the guest's bytes, and a device's was
            // the bytes: the copy is read again where an image over it is
            // given to a layer, once more as the turn ends, and, for a part
            // cut out of one, over the part's own pixels alone. What is asked
            // is the bytes the image has, drawn. No layer of this probe is on
            // a screen: the layer is one of the probe's own that keeps what
            // it is given.
            constexpr uint32_t kSide = 16, kBytes = kSide * kSide * 4;
            const uint32_t at = 0xC0300000u;
            std::string perr;
            if (!memory.mapRange(at, 0x10000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            const auto fill = [&](uint32_t colour) {
                for (uint32_t i = 0; i < kSide * kSide; ++i) memory.write<uint32_t>(at + 4 * i, colour);
            };
            constexpr uint32_t kRed = 0xffff0000, kGreen = 0xff00ff00, kBlue = 0xff0000ff, kWhite = 0xffffffff;
            CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
            const auto drawn = [&](CGImageRef image, int x, int y) -> const char* {
                uint32_t px = 0;
                CGContextRef c = CGBitmapContextCreate(&px, 1, 1, 8, 4, rgb,
                                                       kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
                const CGFloat w = CGImageGetWidth(image), h = CGImageGetHeight(image);
                // A copy: this host's CoreGraphics remembers what it drew of
                // a small image, by the image.
                CGImageRef one = CGImageCreateCopy(image);
                CGContextDrawImage(c, CGRectMake(-x, y + 1 - h, w, h), one);
                CGImageRelease(one);
                CGContextRelease(c);
                return px == kRed ? "red" : px == kGreen ? "green" : px == kBlue ? "blue" : px == kWhite ? "white" : "?";
            };
            fill(kRed);
            auto provider = static_cast<CGDataProviderRef>(CgBridge::guestProvider(memory, at, kBytes));
            const CGBitmapInfo info = kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little;
            CGImageRef image = CGImageCreate(kSide, kSide, 8, 32, kSide * 4, rgb, info, provider, nullptr, false,
                                             kCGRenderingIntentDefault);
            CGDataProviderRelease(provider);

            Class layer_class = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32ProbeKeepingLayer", 0);
            class_addMethod(layer_class, sel_registerName("setContents:"), (IMP) + [](id, SEL, id) {}, "v@:@");
            objc_registerClassPair(layer_class);
            const id layer = class_createInstance(layer_class, 0);
            Interpreter probe(img, memory, loader);
            const uint32_t send_at = loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            const auto show = [&](CGImageRef one) {
                probe.cpu().r[0] = bridge.handleFor((void*)layer);
                probe.cpu().r[1] = bridge.guestSelector("setContents:");
                probe.cpu().r[2] = bridge.handleFor((void*)one);
                probe.cpu().lr() = 0;
                if (!bridge.dispatch(probe, send_at).handled) printf("  setContents: declined\n");
            };
            const auto turn = [] { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false); };

            fill(kGreen);
            printf("  written and shown to nobody: %s\n", drawn(image, 3, 3));
            show(image);
            printf("  given to a layer: %s\n", drawn(image, 3, 3));
            fill(kBlue);
            turn();
            printf("  written after that, as the turn ends: %s\n", drawn(image, 3, 3));
            fill(kWhite);
            turn();
            printf("  written a turn later: %s\n", drawn(image, 3, 3));
            CGImageRef copy = CGImageCreateCopy(image);
            show(copy);
            printf("  a copy of it: %s\n", drawn(copy, 3, 3));
            turn();

            // Four pixels by five, from (8, 2); and two by two of those.
            CGImageRef part = CGImageCreateWithImageInRect(image, CGRectMake(8, 2, 4, 5));
            CgBridge::partOfImage(part, image, 8, 2);
            CGImageRef inner = CGImageCreateWithImageInRect(part, CGRectMake(1, 3, 2, 2));
            CgBridge::partOfImage(inner, part, 1, 3);
            fill(kRed);
            CgBridge::refreshImage(memory, inner);
            printf("  a part of a part, read again: %s, the part around it %s %s, the rest %s\n", drawn(inner, 1, 1),
                   drawn(part, 1, 3), drawn(part, 0, 3), drawn(image, 3, 3));
            CgBridge::refreshImage(memory, part);
            printf("  the part, read again: %s %s, the rest %s %s\n", drawn(part, 0, 0), drawn(part, 3, 4),
                   drawn(image, 7, 2), drawn(image, 8, 7));
            for (CGImageRef one : {inner, part, copy, image}) CGImageRelease(one);
            CGColorSpaceRelease(rgb);
            return 0;
        }

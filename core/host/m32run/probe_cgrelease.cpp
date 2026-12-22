// Part of core/host/m32run.cpp: main's probe --cgrelease.
        if (do_cgrelease) {
            hdr("a picture the guest made and let go of, in what the host still holds");
            // A game that draws its own frames makes one direct data provider
            // over its frame buffer, and then every frame an image from it --
            // 320 by 480, thirty-two bits a pixel, bitmap info 0 -- which it
            // shows and releases. The bridge makes each of those from a copy
            // of the frame with the skipped byte filled (see --skippad), and
            // the handle table took two references to every image for the
            // session: 614 KB of the host's heap a frame.
            //
            // The C calls are in the half of the bridge built for the phone.
            // What they end in is asked here as they ask it:
            // CgBridge::providerForImage is what _CGImageCreate makes its
            // image from, the handle and guestOwnsCreated are what the trap
            // answers with and what dispatch writes down for a Create,
            // guestMayRelease and guestLetGoOfItsLast are what dispatch does
            // before a typed release reaches the object, and
            // sweepTransientHandles is the end of a main turn.
            constexpr uint32_t kW = 320, kH = 480, kBytes = kW * kH * 4;
            const uint32_t frame = 0xC0400000u, span = (kBytes + 0xFFFu) & ~0xFFFu;
            std::string perr;
            if (!memory.mapRange(frame, span, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(frame), 0x40, span);
            auto say = [](const std::string& label, const std::string& v) {
                printf("  %-66s  %s\n", label.c_str(), v.c_str());
            };
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            // _CGDataProviderCreateDirect, once: a provider over the frame.
            auto provider = static_cast<CGDataProviderRef>(
                CgBridge::guestProvider(memory, frame, kBytes));
            bridge.guestOwnsCreated(bridge.handleFor(provider));
            // _CGImageCreate, and what dispatch does with its answer.
            auto create = [&]() -> uint32_t {
                auto own = static_cast<CGDataProviderRef>(
                    CgBridge::providerForImage(memory, provider, kW, kH, 8, 32, kW * 4, 3, 0));
                CGImageRef made =
                    CGImageCreate(kW, kH, 8, 32, kW * 4, space, 0, own ? own : provider, nullptr,
                                  false, kCGRenderingIntentDefault);
                if (!made)
                    made = CGImageCreate(kW, kH, 8, 32, kW * 4, space, kCGImageAlphaNoneSkipLast,
                                         own ? own : provider, nullptr, false,
                                         kCGRenderingIntentDefault);
                if (own) CGDataProviderRelease(own);
                const uint32_t handle = made ? bridge.handleFor(made) : 0;
                bridge.guestOwnsCreated(handle);
                return handle;
            };
            // _CGImageRetain: the retain, and dispatch's note of it.
            auto retain = [&](uint32_t handle) {
                if (void* obj = bridge.objectFor(handle)) {
                    CGImageRetain(static_cast<CGImageRef>(obj));
                    bridge.guestOwnsCreated(handle);
                }
            };
            // _CGImageRelease: dispatch's half, then the release. False where
            // the guest holds no reference and the release is declined.
            auto release = [&](uint32_t handle) {
                void* obj = bridge.objectFor(handle);
                if (!obj) return false;
                const bool owed = bridge.ledgered(handle) && bridge.guestMayRelease(obj);
                if (owed) bridge.guestLetGoOfItsLast(obj);
                else if (bridge.declinesUnownedRelease(obj, "_CGImageRelease", 0)) return false;
                CGImageRelease(static_cast<CGImageRef>(obj));
                return true;
            };
            auto end_of_turn = [&] { bridge.sweepTransientHandles(); };
            auto is_the_picture = [&](uint32_t handle) {
                auto image = static_cast<CGImageRef>(bridge.objectFor(handle));
                return image && CFGetTypeID(image) == CGImageGetTypeID() &&
                       CGImageGetWidth(image) == kW && CGImageGetHeight(image) == kH;
            };
            auto in_use = [] {
                malloc_statistics_t heap{};
                malloc_zone_statistics(nullptr, &heap);
                return heap.size_in_use;
            };
            auto yes = [](bool v) { return std::string(v ? "yes" : "no"); };

            // Five hundred frames.
            constexpr int kFrames = 500;
            const size_t copies_before = CgBridge::guestProvidersAlive();
            const size_t heap_before = in_use();
            std::vector<uint32_t> made;
            int let_go = 0;
            for (int i = 0; i < kFrames; ++i) {
                // The guest draws its frame, makes the image, lets it go, and
                // the main thread's turn ends.
                memset(memory.host(frame), 0x40 + (i & 0x3F), 4096);
                const uint32_t handle = create();
                made.push_back(handle);
                let_go += handle && release(handle);
                end_of_turn();
            }
            int alive = 0;
            for (uint32_t handle : made) alive += bridge.objectFor(handle) != nullptr;
            const size_t copies = CgBridge::guestProvidersAlive() - copies_before;
            const size_t heap_after = in_use();
            const size_t grew = heap_after > heap_before ? heap_after - heap_before : 0;
            say("images made, each released once", std::to_string(let_go) + " of " +
                                                       std::to_string(kFrames));
            say("...of which the handle table still has an object for", std::to_string(alive));
            say("...and copies of the frame still held", std::to_string(copies));
            say("...the host heap grew by less than 4 MB", yes(grew < (4u << 20)));
            // Not compared: the figure itself, for a person reading the run.
            printf("note: the host heap grew by %zu KB over %d frames\n", grew >> 10, kFrames);

            // An image the guest holds is the guest's for as long as it does.
            {
                // Retained before the release: one reference is still counted.
                const uint32_t kept = create();
                retain(kept);
                release(kept);
                end_of_turn();
                end_of_turn();
                say("an image retained and released once is still the picture",
                    yes(is_the_picture(kept)));
                release(kept);
                end_of_turn();
                say("...and goes with the release of its last reference",
                    yes(bridge.objectFor(kept) == nullptr));
                // Never released at all.
                const uint32_t held = create();
                for (int i = 0; i < 3; ++i) end_of_turn();
                say("an image never released is still the picture",
                    yes(is_the_picture(held)));
                // A release the guest does not own is declined, turn or no turn.
                const uint32_t once = create();
                auto image = static_cast<CGImageRef>(bridge.objectFor(once));
                CFRetain(image);  // the view showing it
                release(once);
                end_of_turn();
                const bool second = release(once);
                say("a second release of an image released once is declined",
                    yes(!second && is_the_picture(once)));
                // Held by something of the host's, its handle stays what it
                // was, and it goes when that holder lets go.
                say("an image a view still shows keeps its handle",
                    yes(is_the_picture(once) && bridge.handleFor(image) == once));
                end_of_turn();
                CFRelease(image);
                say("...and goes when the view lets go",
                    yes(bridge.objectFor(once) == nullptr));
            }
            // What the guest was only shown -- a Get, which the ledger never
            // counted -- may be in the guest's memory with no reference at
            // all, and is the table's for the session as it always was.
            {
                const uint32_t image_handle = create();
                auto image = static_cast<CGImageRef>(bridge.objectFor(image_handle));
                CGDataProviderRef shown = CGImageGetDataProvider(image);
                const CFIndex before = CFGetRetainCount(shown);
                const uint32_t shown_handle = bridge.handleFor(shown);
                const CFIndex held = CFGetRetainCount(shown);
                for (int i = 0; i < 3; ++i) end_of_turn();
                say("an object the guest was only shown is held as before",
                    yes(held > before && CFGetRetainCount(shown) == held &&
                        bridge.objectFor(shown_handle) == shown));
            }
            CGColorSpaceRelease(space);
            return 0;
        }

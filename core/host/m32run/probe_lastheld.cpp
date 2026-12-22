// Part of core/host/m32run.cpp: main's probe --lastheld.
        if (do_lastheld) {
            hdr("a data provider and a colour space the guest made and let go of, in the table");
            // An entry of the handle table is emptied by its reaper, which
            // the object holds by association. A data provider and a colour
            // space keep their own count and are freed by CoreGraphics,
            // which takes no association off, so nothing ever emptied the
            // entry of one: a game that builds a picture from bytes makes a
            // provider for it, the image, lets both go, and left an entry
            // naming the provider's address for the rest of the session --
            // and one more for a colour space of its own, a palette's.
            //
            // The C calls are in the half of the bridge built for the phone.
            // What they end in is asked here as they ask it, as --cgrelease
            // does: the Create functions, the handle and guestOwnsCreated
            // for what a Create answers, guestMayRelease and
            // guestLetGoOfItsLast before a release reaches the object, and
            // sweepTransientHandles for the end of a main turn.
            auto say = [](const std::string& label, const std::string& v) {
                printf("  %-74s  %s\n", label.c_str(), v.c_str());
            };
            auto yes = [](bool v) { return std::string(v ? "yes" : "no"); };
            static char bytes[64];
            // Which providers CoreGraphics has freed: it says so through the
            // callback a provider over bytes is made with.
            static std::vector<int> freed;
            static std::vector<int> freed_twice;
            auto make_provider = [&](int n) {
                if (static_cast<size_t>(n) >= freed.size()) freed.resize(n + 1, 0);
                CGDataProviderRef provider = CGDataProviderCreateWithData(
                    reinterpret_cast<void*>(static_cast<intptr_t>(n) + 1), bytes, sizeof bytes,
                    +[](void* info, const void*, size_t) {
                        const int which = static_cast<int>(reinterpret_cast<intptr_t>(info)) - 1;
                        if (freed[which]++) freed_twice.push_back(which);
                    });
                const uint32_t handle = bridge.handleFor((void*)provider);
                bridge.guestOwnsCreated(handle);
                return handle;
            };
            CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
            auto make_space = [&] {
                static const unsigned char table[6] = {0, 0, 0, 255, 255, 255};
                CGColorSpaceRef space = CGColorSpaceCreateIndexed(rgb, 1, table);
                const uint32_t handle = bridge.handleFor((void*)space);
                bridge.guestOwnsCreated(handle);
                return handle;
            };
            auto make_image = [&](uint32_t provider, uint32_t space) -> uint32_t {
                auto p = static_cast<CGDataProviderRef>(bridge.objectFor(provider));
                auto s = static_cast<CGColorSpaceRef>(bridge.objectFor(space));
                if (!p) return 0;
                CGImageRef made = s ? CGImageCreate(4, 4, 8, 8, 4, s, kCGImageAlphaNone, p, nullptr,
                                                    false, kCGRenderingIntentDefault)
                                    : CGImageCreate(4, 4, 8, 32, 16, rgb, kCGImageAlphaNoneSkipLast,
                                                    p, nullptr, false, kCGRenderingIntentDefault);
                const uint32_t handle = made ? bridge.handleFor((void*)made) : 0;
                bridge.guestOwnsCreated(handle);
                return handle;
            };
            // A release of the guest's: dispatch's half, then the release.
            auto release = [&](uint32_t handle) {
                void* obj = bridge.objectFor(handle);
                if (!obj) return false;
                const bool owed = bridge.ledgered(handle) && bridge.guestMayRelease(obj);
                if (owed) bridge.guestLetGoOfItsLast(obj);
                else if (bridge.declinesUnownedRelease(obj, "_CFRelease", 0)) return false;
                CFRelease((CFTypeRef)obj);
                return true;
            };
            auto end_of_turn = [&] { bridge.sweepTransientHandles(); };
            auto naming = [&](const std::vector<uint32_t>& handles) {
                int n = 0;
                for (uint32_t h : handles) n += bridge.objectFor(h) != nullptr;
                return n;
            };
            int next = 0;

            // A picture a turn: provider, colour space, image, all let go.
            // After one that is not counted: the first of anything gives its
            // class an entry too.
            constexpr int kTurns = 200;
            {
                const uint32_t provider = make_provider(next++);
                const uint32_t space = make_space();
                const uint32_t image = make_image(provider, space);
                release(provider);
                release(space);
                release(image);
                end_of_turn();
            }
            {
                const size_t before = bridge.handleEntriesNaming();
                std::vector<uint32_t> providers, spaces, images;
                const int first = next;
                bool made = true;
                for (int i = 0; i < kTurns; ++i) {
                    const uint32_t provider = make_provider(next++);
                    const uint32_t space = make_space();
                    const uint32_t image = make_image(provider, space);
                    made = made && provider && space && image;
                    providers.push_back(provider);
                    spaces.push_back(space);
                    images.push_back(image);
                    release(provider);
                    release(space);
                    release(image);
                    end_of_turn();
                }
                int went = 0;
                for (int i = first; i < next; ++i) went += freed[i] == 1;
                // The entries of providers CoreGraphics said it freed.
                int stale = 0;
                for (int i = 0; i < kTurns; ++i)
                    stale += freed[first + i] && bridge.objectFor(providers[i]) != nullptr;
                say("pictures made from a provider and a colour space, one a turn, all let go",
                    made ? std::to_string(kTurns) : "not made");
                say("...providers CoreGraphics freed", std::to_string(went));
                say("...whose entries still name the address they had", std::to_string(stale));
                say("...colour spaces whose entries still name an address",
                    std::to_string(naming(spaces)));
                say("...images whose entries do", std::to_string(naming(images)));
                say("...entries the table has more than before",
                    std::to_string(static_cast<long>(bridge.handleEntriesNaming()) -
                                   static_cast<long>(before)));
            }
            // The image outlives the turn its provider was let go in.
            {
                const size_t before = bridge.handleEntriesNaming();
                std::vector<uint32_t> providers, spaces, images;
                const int first = next;
                constexpr int kHeld = 100;
                for (int i = 0; i < kHeld; ++i) {
                    providers.push_back(make_provider(next++));
                    spaces.push_back(make_space());
                    images.push_back(make_image(providers.back(), spaces.back()));
                    release(providers.back());
                    release(spaces.back());
                }
                end_of_turn();
                end_of_turn();
                int went = 0;
                for (int i = first; i < next; ++i) went += freed[i] != 0;
                say("providers freed while the images made from them are still held",
                    std::to_string(went));
                say("...whose handles name them, as the colour spaces' do",
                    yes(naming(providers) == kHeld && naming(spaces) == kHeld));
                // Handed over again, as CGImageGetDataProvider hands one: the
                // handle it had, turn after turn.
                bool same = true;
                for (int turn = 0; turn < 3; ++turn) {
                    for (int i = 0; i < kHeld; ++i) {
                        auto image = static_cast<CGImageRef>(bridge.objectFor(images[i]));
                        same = same && image &&
                               bridge.handleFor((void*)CGImageGetDataProvider(image)) ==
                                   providers[i] &&
                               bridge.handleFor((void*)CGImageGetColorSpace(image)) == spaces[i];
                    }
                    end_of_turn();
                }
                say("...and are the handles they are handed over under again", yes(same));
                // What holds one of them then: the image, and the table once.
                {
                    auto p = static_cast<CGDataProviderRef>(bridge.objectFor(providers[0]));
                    say("...references to one of them besides the image's",
                        std::to_string(p ? (long)CFGetRetainCount(p) - 1 : -1));
                }
                went = 0;
                for (int i = first; i < next; ++i) went += freed[i] != 0;
                say("...none freed by being handed over again", yes(went == 0));
                for (uint32_t image : images) release(image);
                end_of_turn();
                went = 0;
                for (int i = first; i < next; ++i) went += freed[i] == 1;
                say("...and freed at the end of the turn the images are let go in",
                    std::to_string(went));
                say("...entries of theirs and their colour spaces' that still name an address",
                    std::to_string(naming(providers) + naming(spaces)));
                say("...entries the table has more than before",
                    std::to_string(static_cast<long>(bridge.handleEntriesNaming()) -
                                   static_cast<long>(before)));
            }
            // More of them than one turn's end looks at: every one within
            // four turns of the image going.
            {
                const size_t before = bridge.handleEntriesNaming();
                std::vector<uint32_t> providers, images;
                const int first = next;
                constexpr int kMany = 1500;
                for (int i = 0; i < kMany; ++i) {
                    providers.push_back(make_provider(next++));
                    images.push_back(make_image(providers.back(), 0));
                    release(providers.back());
                }
                end_of_turn();
                for (uint32_t image : images) release(image);
                for (int turn = 0; turn < 4; ++turn) end_of_turn();
                int went = 0;
                for (int i = first; i < next; ++i) went += freed[i] == 1;
                say("of 1500 providers whose images went in one turn, freed four turns later",
                    std::to_string(went));
                say("...entries the table has more than before",
                    std::to_string(static_cast<long>(bridge.handleEntriesNaming()) -
                                   static_cast<long>(before)));
            }
            // A provider the guest holds is the guest's for as long as it does.
            {
                const int which = next++;
                const uint32_t provider = make_provider(which);
                void* const obj = bridge.objectFor(provider);
                bool same = true;
                for (int i = 0; i < kTurns; ++i) {
                    const uint32_t image = make_image(provider, 0);
                    release(image);
                    end_of_turn();
                    same = same && bridge.objectFor(provider) == obj &&
                           bridge.handleFor(obj) == provider;
                }
                say("a provider the guest holds keeps its entry and handle across the turns",
                    yes(same && !freed[which]));
                say("...and is not one the table holds a last reference to",
                    yes(bridge.handleEntriesHeldToTheLast() == 0));
                release(provider);
                end_of_turn();
                say("...and goes at the end of the turn the guest lets go in",
                    yes(freed[which] == 1 && bridge.objectFor(provider) == nullptr));
            }
            // Retained again through its handle while only an image held it.
            {
                const int which = next++;
                const uint32_t provider = make_provider(which);
                const uint32_t image = make_image(provider, 0);
                release(provider);
                end_of_turn();
                void* const obj = bridge.objectFor(provider);
                if (obj) {
                    CFRetain((CFTypeRef)obj);
                    bridge.guestOwnsCreated(provider);
                }
                release(image);
                end_of_turn();
                end_of_turn();
                say("a provider retained again by the guest outlives the image it was held by",
                    yes(obj && !freed[which] && bridge.objectFor(provider) == obj));
                release(provider);
                end_of_turn();
                say("...and goes with the release of that reference",
                    yes(freed[which] == 1 && bridge.objectFor(provider) == nullptr));
            }
            // A shared colour space is nobody's to free: one entry, however
            // often it is made and let go.
            {
                const size_t before = bridge.handleEntriesNaming();
                uint32_t first = 0;
                bool same = true;
                for (int i = 0; i < kTurns; ++i) {
                    CGColorSpaceRef shared = CGColorSpaceCreateDeviceRGB();
                    const uint32_t handle = bridge.handleFor((void*)shared);
                    bridge.guestOwnsCreated(handle);
                    if (!first) first = handle;
                    same = same && handle == first;
                    release(handle);
                    end_of_turn();
                }
                say("the shared colour space, made and let go a turn, keeps one handle",
                    yes(same && bridge.objectFor(first) == rgb));
                say("...entries the table has more than before",
                    std::to_string(static_cast<long>(bridge.handleEntriesNaming()) -
                                   static_cast<long>(before)));
            }
            say("providers freed more than once", std::to_string(freed_twice.size()));
            CGColorSpaceRelease(rgb);
            return 0;
        }

// Part of core/host/m32run.cpp: main's probe --literals.
        if (do_literals) {
            hdr("a constant string is a constant, and no other string is it");
            // A guest compares a string it parsed out of a file with its own
            // constants by address. On a device that is never equal: the
            // parsed string is a new object and the constant is a record in
            // the image. Here the constant is an object of this side's
            // standing for the record, and a host string reaches the guest as
            // whatever word the table has for that object -- so the object
            // has to be one nothing else can be. A short ASCII string made as
            // any other string is made is a tagged pointer, which is every
            // string with those characters at once.
            //
            // Asked of the image's own __cfstring: every 8-bit constant of
            // seven characters or fewer, which is what this host can tag.
            // For each, the object the constant stands for, a substring with
            // the same text cut out of a longer string the way a parser cuts
            // one, a -copy and a +stringWithString: of the constant. One
            // line a question, with the answer wanted in brackets.
            //
            // IOS32_LITERAL_RECORDS=0 makes the constants the old way.
            const ImageSection* sec = img.findSection("__DATA", "__cfstring");
            auto num = [&](const char* what, bool v) {
                printf("  %-58s %d\n", what, v ? 1 : 0);
            };
            if (!sec) {
                printf("  this image has no constant strings\n");
                return 1;
            }
            using Copy = void* (*)(void*, SEL);
            using With = void* (*)(void*, SEL, void*);
            auto tagged = [](const void* p) {
                return (reinterpret_cast<uintptr_t>(p) >> 63) != 0;
            };
            uint32_t short_ones = 0, objects = 0, untagged = 0, constant_class = 0;
            uint32_t substrings_tagged = 0, substrings_other = 0, substrings_equal = 0;
            uint32_t copies_same = 0, withs_same = 0, lengths = 0, round_trips = 0;
            uint32_t empties = 0, empties_right = 0;
            uint32_t all = 0, all_objects = 0, all_round_trips = 0, all_equal = 0;
            void* const framework_empty = reinterpret_cast<Copy>(objc_msgSend)(
                (void*)objc_getClass("NSString"), sel_registerName("string"));
            for (uint32_t off = 0; off + 16 <= sec->size; off += 16) {
                const uint32_t addr = sec->addr + off;
                const uint32_t flags = memory.read<uint32_t>(addr + 4);
                const uint32_t data = memory.read<uint32_t>(addr + 8);
                const uint32_t len = memory.read<uint32_t>(addr + 12);
                if (!data || !memory.isMapped(data) || len > (1u << 20)) continue;
                void* lit = bridge.objectFor(addr);
                ++all;
                if (!lit) continue;
                ++all_objects;
                if (bridge.handleFor(lit) == addr) ++all_round_trips;
                // What the record says, read as CoreFoundation would read it.
                CFStringRef same =
                    (flags & 0x10)
                        ? CFStringCreateWithCharacters(nullptr, (const UniChar*)memory.host(data), len)
                        : CFStringCreateWithBytes(nullptr, memory.host(data), len,
                                                  kCFStringEncodingUTF8, false);
                if (same && CFEqual(same, (CFStringRef)lit) &&
                    CFStringGetLength((CFStringRef)lit) == CFStringGetLength(same))
                    ++all_equal;
                if (same) CFRelease(same);
                if (len == 0) {
                    ++empties;
                    if (!tagged(lit) && lit != framework_empty &&
                        CFStringGetLength((CFStringRef)lit) == 0 &&
                        bridge.handleFor(framework_empty) != addr &&
                        reinterpret_cast<Copy>(objc_msgSend)(lit, sel_registerName("copy")) == lit)
                        ++empties_right;
                    continue;
                }
                if ((flags & 0x10) || len > 7) continue;
                bool ascii = true;
                for (uint32_t k = 0; k < len; ++k)
                    if (memory.read<uint8_t>(data + k) >= 0x80 || !memory.read<uint8_t>(data + k)) ascii = false;
                if (!ascii) continue;
                ++short_ones;
                ++objects;
                if (!tagged(lit)) ++untagged;
                if (!strcmp(object_getClassName((id)lit), "__NSCFConstantString")) ++constant_class;
                if (CFStringGetLength((CFStringRef)lit) == (CFIndex)len) ++lengths;
                if (bridge.handleFor(lit) == addr) ++round_trips;
                // "x<text>x", and the middle of it.
                CFMutableStringRef longer = CFStringCreateMutable(nullptr, 0);
                CFStringAppendCString(longer, "x", kCFStringEncodingASCII);
                CFStringAppend(longer, (CFStringRef)lit);
                CFStringAppendCString(longer, "x", kCFStringEncodingASCII);
                CFStringRef sub = CFStringCreateWithSubstring(nullptr, longer, CFRangeMake(1, len));
                if (tagged(sub)) ++substrings_tagged;
                if (CFEqual(sub, (CFStringRef)lit)) ++substrings_equal;
                if (sub != lit && bridge.handleFor((void*)sub) != addr) ++substrings_other;
                CFRelease(sub);
                CFRelease(longer);
                void* copy = reinterpret_cast<Copy>(objc_msgSend)(lit, sel_registerName("copy"));
                if (copy == lit && bridge.handleFor(copy) == addr) ++copies_same;
                void* with = reinterpret_cast<With>(objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithString:"), lit);
                if (with == lit && bridge.handleFor(with) == addr) ++withs_same;
            }
            printf("  %u constant strings, %u of seven ASCII characters or fewer, %u empty\n",
                   all, short_ones, empties);
            printf("  %u substrings were tagged pointers on this host\n", substrings_tagged);
            num("there are short constants to ask (1)", short_ones > 0);
            num("every constant has an object (1)", all == all_objects);
            num("every constant's object is its address again (1)", all == all_round_trips);
            num("every constant reads as its record's text (1)", all == all_equal);
            num("a short constant is not a tagged pointer (1)", untagged == short_ones);
            num("...and is a constant string (1)", constant_class == short_ones);
            num("...of its record's length (1)", lengths == short_ones);
            num("...whose word is its address (1)", round_trips == short_ones);
            num("a substring with its text is equal to it (1)", substrings_equal == short_ones);
            num("...and is not it, here or to the guest (1)", substrings_other == short_ones);
            num("a copy of a constant is the constant (1)", copies_same == short_ones);
            num("+stringWithString: of one is the constant (1)", withs_same == short_ones);
            num("an empty constant is its own, not the framework's (1)", empties == empties_right);
            return 0;
        }

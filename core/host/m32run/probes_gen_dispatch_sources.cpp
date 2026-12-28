// Part of core/host/m32run.cpp: main's probes --gen, --dispatch and --sources.
        if (do_gen) {
            hdr("generated bridges");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0100000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            printf("  %zu entries, self test %s\n", ios32::gen::count(),
                   ios32::gen::selfTest().empty()
                       ? "clean"
                       : ios32::gen::selfTest().c_str());

            // The guest's call, as dispatch will make it: the arguments in
            // r0-r3 and then on the stack, the registers otherwise poisoned so
            // that a shim reading one it was never given cannot be mistaken for
            // one that worked.
            auto call = [&](const char* sym, std::initializer_list<uint32_t> words) {
                ios32::gen::Handler fn = ios32::gen::lookup(sym);
                if (!fn) {
                    printf("  %-34s NOT IN THE TABLE\n", sym);
                    return 0xDEADBEEFu;
                }
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = scratch + 0x7000;
                uint32_t i = 0, stack = 0;
                for (uint32_t v : words) {
                    if (i < 4) probe.cpu().r[i] = v;
                    else memory.write<uint32_t>(probe.cpu().sp() + stack, v), stack += 4;
                    ++i;
                }
                probe.cpu().lr() = 0;
                ios32::gen::Frame f(probe, memory, bridge);
                // Named as dispatch names it: what a frame does with a plain
                // container depends on whose call it is.
                f.named(sym);
                fn(f);
                return probe.cpu().r[0];
            };
            auto r1 = [&] { return probe.cpu().r[1]; };
            auto put = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            auto asFloat = [](uint32_t bits) {
                float f;
                memcpy(&f, &bits, 4);
                return f;
            };
            auto asDouble = [](uint32_t lo, uint32_t hi) {
                uint64_t b = lo | (static_cast<uint64_t>(hi) << 32);
                double d;
                memcpy(&d, &b, 8);
                return d;
            };
            auto floatBits = [](float f) {
                uint32_t b;
                memcpy(&b, &f, 4);
                return b;
            };
            const uint32_t utf8 = 0x08000100u;  // kCFStringEncodingUTF8
            const uint32_t text = scratch + 0x100;
            const uint32_t out = scratch + 0x400;

            // A token in and a token out. CFStringCreateWithCString reads the
            // guest's own bytes through a 'p' and answers with a handle, which
            // is the only thing a 32-bit guest can hold a CFString as.
            uint32_t s = call("_CFStringCreateWithCString",
                              {0, put(text, "alpha"), utf8});
            printf("  handle is a handle              %s\n",
                   ObjCBridge::isHandle(s) ? "yes" : "NO");
            // CFIndex: four bytes over there, eight here, and nothing about
            // the host type says which -- `long long` is eight in both.
            printf("  CFStringGetLength alpha         %d\n",
                   static_cast<int32_t>(call("_CFStringGetLength", {s})));
            // The other side of the same argument: a guest buffer written
            // through, with the arguments in declaration order. Reversed, the
            // length would be the encoding and the buffer would be the string.
            memset(memory.host(out), 0xA5, 32);
            uint32_t ok = call("_CFStringGetCString", {s, out, 16, utf8});
            printf("  CFStringGetCString              %u \"%s\" guard %s\n", ok,
                   reinterpret_cast<const char*>(memory.host(out)),
                   memory.read<uint8_t>(out + 16) == 0xA5 ? "intact" : "CLOBBERED");
            // A void answer, and a mutable object built by two calls.
            uint32_t m = call("_CFStringCreateMutable", {0, 0});
            call("_CFStringAppendCString", {m, put(text, "beta"), utf8});
            call("_CFStringAppendCString", {m, put(text, "gamma"), utf8});
            memset(memory.host(out), 0, 32);
            call("_CFStringGetCString", {m, out, 24, utf8});
            printf("  two appends and no return       \"%s\"\n",
                   reinterpret_cast<const char*>(memory.host(out)));
            // A double: eight bytes on both sides, so two guest words, and it
            // comes back in r0 and r1.
            printf("  CFStringGetDoubleValue 2.5      %.3f\n",
                   asDouble(call("_CFStringGetDoubleValue",
                                 {call("_CFStringCreateWithCString",
                                       {0, put(text, "2.5"), utf8})}),
                            r1()));
            // A CGFloat: four bytes over there and eight here, which is the
            // one width the host type cannot settle. Both directions at once.
            uint32_t colour = call("_CGColorCreateGenericGray",
                                   {floatBits(0.25f), floatBits(0.75f)});
            printf("  CGFloat there and back          %.4f\n",
                   asFloat(call("_CGColorGetAlpha", {colour})));
            // An out-parameter: the value lands in guest memory, and a shim
            // that wrote the host's eight bytes for a four-byte type would
            // take the guard with it. A currency's fraction digits, an
            // int32_t; the rounding beside it is a double, eight on both
            // sides. (CFNumberGetValue was this question until its type was
            // found to be its second argument's; it is answered by hand.)
            memory.write<uint32_t>(out, 1234);
            memory.write<uint32_t>(out + 4, 0xA5A5A5A5u);
            memory.write<uint32_t>(out + 8, 0);
            memory.write<uint32_t>(out + 12, 0);
            call("_CFNumberFormatterGetDecimalInfoForCurrencyCode",
                 {call("_CFStringCreateWithCString", {0, put(text, "USD"), utf8}), out, out + 8});
            printf("  an int32_t out-parameter        %u guard %s\n",
                   memory.read<uint32_t>(out),
                   memory.read<uint32_t>(out + 4) == 0xA5A5A5A5u ? "intact"
                                                              : "CLOBBERED");
            // Seventeen arguments: thirteen of them are on the stack, which is
            // the only way to find out whether the reader walks off the
            // registers in the right place. The answer is the UUID it made.
            uint32_t uuid = call("_CFUUIDCreateWithBytes",
                                 {0, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD,
                                  0xEF, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB,
                                  0xCD, 0xEF});
            uint32_t str = call("_CFUUIDCreateString", {0, uuid});
            memset(memory.host(out), 0, 64);
            call("_CFStringGetCString", {str, out, 64, utf8});
            printf("  seventeen arguments             %s\n",
                   reinterpret_cast<const char*>(memory.host(out)));
            // Five arguments, so exactly one of them is on the stack -- the
            // boundary the reader is most likely to get wrong.
            memcpy(memory.host(text), "delta", 5);
            uint32_t five = call("_CFStringCreateWithBytes",
                                 {0, text, 5, utf8, 0});
            memset(memory.host(out), 0, 32);
            call("_CFStringGetCString", {five, out, 16, utf8});
            printf("  one argument on the stack       \"%s\"\n",
                   reinterpret_cast<const char*>(memory.host(out)));
            // A CFTypeRef, which desugars to `const void *` and is a token all
            // the same. Tagged as a buffer, this would hash the guest's null
            // page instead of the string.
            printf("  CFTypeRef is a token            %s\n",
                   call("_CFEqual", {s, s}) == 1 &&
                           call("_CFEqual", {s, m}) == 0
                       ? "yes" : "NO");
            // An array made with null callbacks holds the guest's own words
            // -- here two strings' handles -- and a CoreFoundation call that
            // reads it as strings has to be handed the strings. Every CF call
            // used to be left the words, and the joining read a handle as a
            // string. The array is the guest's still: its own calls see words.
            {
                CFMutableArrayRef plain = CFArrayCreateMutable(nullptr, 0, nullptr);
                bridge.noteHoldsPlainPointers(plain);
                CFArrayAppendValue(plain, reinterpret_cast<const void*>(uintptr_t{s}));
                CFArrayAppendValue(plain, reinterpret_cast<const void*>(uintptr_t{m}));
                const uint32_t arr = bridge.handleFor(plain);
                const uint32_t dash = call("_CFStringCreateWithCString", {0, put(text, "-"), utf8});
                const uint32_t joined =
                    call("_CFStringCreateByCombiningStrings", {0, arr, dash});
                memset(memory.host(out), 0, 32);
                if (joined) call("_CFStringGetCString", {joined, out, 32, utf8});
                printf("  a plain array joined by CF      \"%s\"\n",
                       reinterpret_cast<const char*>(memory.host(out)));
                printf("  ...and left holding the words   %s\n",
                       CFArrayGetCount(plain) == 2 &&
                               CFArrayGetValueAtIndex(plain, 1) ==
                                   reinterpret_cast<const void*>(uintptr_t{m})
                           ? "yes" : "NO");
            }
            // A buffer the callee only reads, handed over as null with a length:
            // a device reads address zero and ends the app, and here the read
            // would end the process. Refused, the data is left as it was. A
            // null with no length is the empty buffer and goes through, and a
            // null the callee would write into asks how long it would be.
            {
                CFMutableDataRef bytes = CFDataCreateMutable(nullptr, 0);
                const uint32_t data = bridge.handleFor(bytes);
                call("_CFDataAppendBytes", {data, 0, 1});
                const uint32_t after_null = call("_CFDataGetLength", {data});
                call("_CFDataAppendBytes", {data, 0, 0});
                memcpy(memory.host(text), "xy", 2);
                call("_CFDataAppendBytes", {data, text, 2});
                printf("  null bytes with a length refused  %u then %u\n", after_null,
                       call("_CFDataGetLength", {data}));
                memcpy(memory.host(text), "http://a.b/", 11);
                const uint32_t url = call("_CFURLCreateWithBytes", {0, text, 11, utf8, 0});
                printf("  a null buffer written into asks   %d\n",
                       static_cast<int32_t>(call("_CFURLGetBytes", {url, 0, 5})));
            }
            // Structs passed and returned by value. Nine guest words go in --
            // the address the answer goes to, then two CGRects of four each,
            // five of them past the registers -- and the answer comes back
            // through that address rather than in a register at all. The union
            // of (0,0,10x10) and (5,5,10x10) is (0,0,15x15), which is
            // arithmetic and not this emulator's opinion.
            auto rect = [&](uint32_t at, float x, float y, float w, float h) {
                const float f[4] = {x, y, w, h};
                memory.writeBytes(at, f, sizeof f);
                return at;
            };
            auto showRect = [&](const char* what, uint32_t at) {
                float f[4];
                memcpy(f, memory.host(at), sizeof f);
                printf("  %-30s %g %g %g %g\n", what, f[0], f[1], f[2], f[3]);
            };
            const uint32_t ra = scratch + 0x500, rb = scratch + 0x520,
                           rout = scratch + 0x540;
            rect(ra, 0, 0, 10, 10);
            rect(rb, 5, 5, 10, 10);
            call("_CGRectUnion", {rout,
                                  memory.read<uint32_t>(ra), memory.read<uint32_t>(ra + 4),
                                  memory.read<uint32_t>(ra + 8), memory.read<uint32_t>(ra + 12),
                                  memory.read<uint32_t>(rb), memory.read<uint32_t>(rb + 4),
                                  memory.read<uint32_t>(rb + 8), memory.read<uint32_t>(rb + 12)});
            showRect("CGRect by value both ways", rout);
            // A negative-sized rect standardised, which moves the origin: a
            // reader that took the fields in the wrong order would still
            // answer four numbers, and they would be different ones.
            rect(ra, 10, 10, -4, -6);
            call("_CGRectStandardize", {rout,
                                        memory.read<uint32_t>(ra), memory.read<uint32_t>(ra + 4),
                                        memory.read<uint32_t>(ra + 8), memory.read<uint32_t>(ra + 12)});
            showRect("CGRect standardised", rout);

            // A struct the guest owns, read where it lies. An
            // AudioStreamBasicDescription is nine fixed-width fields and both
            // sides put them at the same offsets, which is the whole reason
            // nothing is copied and no length is needed. The offsets are
            // written out again here rather than taken from the host's own
            // struct: that makes this an independent statement of the same
            // claim, and a wrong one shows up as a converter this host will
            // not make rather than as nothing at all.
            auto asbd = [&](uint32_t at, double rate, uint32_t channels) {
                memset(memory.host(at), 0, 40);
                uint64_t bits;
                memcpy(&bits, &rate, 8);
                memory.write<uint32_t>(at, static_cast<uint32_t>(bits));
                memory.write<uint32_t>(at + 4, static_cast<uint32_t>(bits >> 32));
                memory.write<uint32_t>(at + 8, 0x6C70636Du);       // 'lpcm'
                memory.write<uint32_t>(at + 12, 0xCu);             // signed, packed
                memory.write<uint32_t>(at + 16, 2 * channels);     // bytes/packet
                memory.write<uint32_t>(at + 20, 1);                // frames/packet
                memory.write<uint32_t>(at + 24, 2 * channels);     // bytes/frame
                memory.write<uint32_t>(at + 28, channels);
                memory.write<uint32_t>(at + 32, 16);               // bits/channel
                return at;
            };
            const uint32_t fin = scratch + 0x600, fout = scratch + 0x640,
                           conv = scratch + 0x680;
            memory.write<uint32_t>(conv, 0);
            // And the out-parameter, in the same call: the converter comes
            // back through a four-byte slot the guest passed, not in r0.
            uint32_t made = call("_AudioConverterNew",
                                 {asbd(fin, 44100, 2), asbd(fout, 22050, 1), conv});
            printf("  a struct read where it lies     %s\n",
                   made == 0 ? "converter made" : "REFUSED");
            printf("  token through an out-parameter  %s\n",
                   memory.read<uint32_t>(conv) != 0 &&
                           ios32::ObjCBridge::isHandle(memory.read<uint32_t>(conv))
                       ? "handle" : "NO");
            if (made == 0 && memory.read<uint32_t>(conv)) {
                call("_AudioConverterDispose", {memory.read<uint32_t>(conv)});
            }
            // A slot passed as null, which is how a caller says it does not
            // want that answer. CFStreamCreateBoundPair takes two and either
            // may be omitted; handing the callee the guest's own null page
            // instead would have it write there and report success.
            const uint32_t wstream = scratch + 0x6A0;
            memory.write<uint32_t>(wstream - 4, 0xA5A5A5A5u);
            memory.write<uint32_t>(wstream, 0);
            memory.write<uint32_t>(wstream + 4, 0xA5A5A5A5u);
            call("_CFStreamCreateBoundPair", {0, 0, wstream, 512});
            printf("  a null slot stays null          %s\n",
                   memory.read<uint32_t>(wstream) != 0 &&
                           memory.read<uint32_t>(wstream - 4) == 0xA5A5A5A5u &&
                           memory.read<uint32_t>(wstream + 4) == 0xA5A5A5A5u
                       ? "one stream, guards intact" : "NO");
            // A struct shape the generator worked out for itself, both ways
            // at once: a CGAffineTransform in and a CGAffineTransformComponents
            // out, six CGFloats each. Scaling by 2 and 3 and moving by 10 and
            // 20 decomposes to exactly that, with no shear and no rotation.
            const uint32_t comps = scratch + 0x700;
            memset(memory.host(comps), 0xEE, 32);
            call("_CGAffineTransformDecompose",
                 {comps, floatBits(2), floatBits(0), floatBits(0), floatBits(3),
                  floatBits(10), floatBits(20)});
            printf("  a shape the generator derived   %g %g %g %g %g %g\n",
                   asFloat(memory.read<uint32_t>(comps)),
                   asFloat(memory.read<uint32_t>(comps + 4)),
                   asFloat(memory.read<uint32_t>(comps + 8)),
                   asFloat(memory.read<uint32_t>(comps + 12)),
                   asFloat(memory.read<uint32_t>(comps + 16)),
                   asFloat(memory.read<uint32_t>(comps + 20)));
            // A `long double`, which on both of these is a double and on
            // neither is what LP64 says. hypotl of 3 and 4 is 5 exactly, so a
            // reader that took eight bytes as sixteen -- or as one word --
            // does not answer 5.
            auto putDouble = [&](double d) {
                uint64_t b;
                memcpy(&b, &d, 8);
                return std::make_pair(static_cast<uint32_t>(b),
                                      static_cast<uint32_t>(b >> 32));
            };
            auto three = putDouble(3.0), four = putDouble(4.0);
            uint32_t lo = call("_hypotl",
                               {three.first, three.second, four.first, four.second});
            printf("  a long double is eight bytes    %.4f\n", asDouble(lo, r1()));
            // ---- pointees the two sides lay out differently, which are
            // copied rather than pointed at. Everything below is written the
            // way the guest lays it out and read back the same way.
            const uint32_t guard = 0xA5A5A5A5u;
            auto words = [&](uint32_t at, std::initializer_list<uint32_t> ws) {
                for (uint32_t w : ws) memory.write<uint32_t>(at, w), at += 4;
                return at;
            };
            // A vImage_Buffer: a pointer and three counts, sixteen bytes in
            // the guest and thirty-two here. Two of them, both behind a
            // pointer to const, so both are copied in and neither back. Four
            // rows of two pixels turned upside down: a height or a rowBytes
            // read from the wrong word, or a data pointer left as a guest
            // address, cannot produce these eight bytes.
            const uint32_t pix = scratch + 0x800, turned = scratch + 0x840;
            for (uint32_t i = 0; i < 8; ++i) memory.write<uint8_t>(pix + i, 1 + i);
            memset(memory.host(turned), 0xEE, 16);
            const uint32_t from = scratch + 0x880, to = scratch + 0x8A0;
            words(from, {pix, 4, 2, 2});
            words(to, {turned, 4, 2, 2});
            uint32_t verr = call("_vImageVerticalReflect_Planar8", {from, to, 0});
            printf("  a struct copied in              %d:", static_cast<int32_t>(verr));
            for (uint32_t i = 0; i < 8; ++i) printf(" %u", memory.read<uint8_t>(turned + i));
            printf(" guard %s, guest's copy %s\n",
                   memory.read<uint8_t>(turned + 8) == 0xEE ? "intact" : "CLOBBERED",
                   memory.read<uint32_t>(to) == turned && memory.read<uint32_t>(to + 4) == 4 &&
                           memory.read<uint32_t>(to + 12) == 2
                       ? "as it was" : "REWRITTEN");
            // The same call with the second struct four bytes from the end of
            // what the guest has mapped. Sixteen bytes cannot be read there,
            // so the call is not made and the pixels stay as they were.
            memset(memory.host(turned), 0xEE, 16);
            const uint32_t edge = scratch + span - 4;
            memory.write<uint32_t>(edge, turned);
            if (memory.regionEnd(edge) == scratch + span) {
                call("_vImageVerticalReflect_Planar8", {from, edge, 0});
                printf("  a struct off the mapped end     %s\n",
                       memory.read<uint8_t>(turned) == 0xEE ? "refused" : "CALLED");
            } else {
                printf("  a struct off the mapped end     NOT AT AN EDGE\n");
            }
            // Three CFIndex out-parameters: four bytes each over there, eight
            // here. Each has a guard word straight after it, which is where
            // the other half of an eight-byte write would land. The line the
            // first character of "ab\ncd" is in starts at 0, ends at 3 and
            // has its contents end at 2.
            const uint32_t slots = scratch + 0x900;
            words(slots, {0x77777777u, guard, 0x77777777u, guard, 0x77777777u, guard});
            uint32_t lines = call("_CFStringCreateWithCString",
                                  {0, put(text, "ab\ncd"), utf8});
            call("_CFStringGetLineBounds", {lines, 0, 1, slots, slots + 8, slots + 16});
            printf("  three CFIndex out-parameters    %d %d %d guards %s\n",
                   static_cast<int32_t>(memory.read<uint32_t>(slots)),
                   static_cast<int32_t>(memory.read<uint32_t>(slots + 8)),
                   static_cast<int32_t>(memory.read<uint32_t>(slots + 16)),
                   memory.read<uint32_t>(slots + 4) == guard &&
                           memory.read<uint32_t>(slots + 12) == guard &&
                           memory.read<uint32_t>(slots + 20) == guard
                       ? "intact" : "CLOBBERED");
            // And two of them omitted, which is how a caller says it wants
            // only the third. A null has to arrive as a null.
            words(slots, {0x77777777u, guard, 0x77777777u, guard});
            call("_CFStringGetLineBounds", {lines, 0, 1, 0, slots + 8, 0});
            printf("  a null out-parameter is null    %d, the others %s\n",
                   static_cast<int32_t>(memory.read<uint32_t>(slots + 8)),
                   memory.read<uint32_t>(slots) == 0x77777777u ? "untouched" : "WRITTEN");
            // A struct written back: a CFRange, two CFIndexes, eight bytes in
            // the guest and sixteen here. "world" is at 6 in "hello world"
            // and is 5 long.
            const uint32_t found = scratch + 0x940;
            words(found, {0x77777777u, 0x77777777u, guard});
            uint32_t hay = call("_CFStringCreateWithCString",
                                {0, put(text, "hello world"), utf8});
            uint32_t needle = call("_CFStringCreateWithCString",
                                   {0, put(text, "world"), utf8});
            uint32_t hit = call("_CFStringFindWithOptionsAndLocale",
                                {hay, needle, 0, 11, 0, 0, found});
            printf("  a struct copied back            %u: %d %d guard %s\n", hit & 0xFF,
                   static_cast<int32_t>(memory.read<uint32_t>(found)),
                   static_cast<int32_t>(memory.read<uint32_t>(found + 4)),
                   memory.read<uint32_t>(found + 8) == guard ? "intact" : "CLOBBERED");
            // Both ways through one word. uncompress2 reads how much room
            // there is and how much input from two `uLong *`, and writes back
            // how much it produced and how much it consumed. Ten 'a's deflate
            // to eleven bytes; it is told there are sixteen and room for
            // thirty-two. A capacity that arrived as anything but 32 would be
            // a buffer error, and a length that came back as the host's eight
            // bytes would take the guard.
            static const uint8_t packed[16] = {0x78, 0x9c, 0x4b, 0x4c, 0x84, 0x01, 0x00,
                                               0x14, 0xe1, 0x03, 0xcb};
            const uint32_t zin = scratch + 0x980, zout = scratch + 0x9A0;
            const uint32_t zlens = scratch + 0x9E0;
            memcpy(memory.host(zin), packed, sizeof packed);
            memset(memory.host(zout), 0, 40);
            words(zlens, {32, guard, 16, guard});
            uint32_t zerr = call("_uncompress2", {zout, zlens, zin, zlens + 8});
            printf("  a length in and out             %d: %u from %u \"%s\" guards %s\n",
                   static_cast<int32_t>(zerr), memory.read<uint32_t>(zlens),
                   memory.read<uint32_t>(zlens + 8),
                   reinterpret_cast<const char*>(memory.host(zout)),
                   memory.read<uint32_t>(zlens + 4) == guard &&
                           memory.read<uint32_t>(zlens + 12) == guard
                       ? "intact" : "CLOBBERED");
            // A run, as long as the count beside it says: four histogram
            // bins of `unsigned long`, sixteen bytes in the guest and
            // thirty-two here. Four samples between 0 and 4 fall one, two,
            // none and one to a bin; a fifth bin written would be the guard.
            const uint32_t samples = scratch + 0xA00, bins = scratch + 0xA40;
            words(samples, {floatBits(0.5f), floatBits(1.5f), floatBits(1.6f),
                            floatBits(3.5f)});
            const uint32_t plane = scratch + 0xA20;
            words(plane, {samples, 1, 4, 16});
            words(bins, {9, 9, 9, 9, guard});
            uint32_t herr = call("_vImageHistogramCalculation_PlanarF",
                                 {plane, bins, 4, floatBits(0), floatBits(4), 0});
            printf("  a run as long as its count      %d: %u %u %u %u guard %s\n",
                   static_cast<int32_t>(herr), memory.read<uint32_t>(bins),
                   memory.read<uint32_t>(bins + 4), memory.read<uint32_t>(bins + 8),
                   memory.read<uint32_t>(bins + 12),
                   memory.read<uint32_t>(bins + 16) == guard ? "intact" : "CLOBBERED");
            // CGFloat fields: a vImageTransferFunction is eight of them,
            // thirty-two bytes in the guest and sixty-four here. A gamma of
            // 2.2 over a D65 white point is a colour space vImage will make;
            // the same eight singles read as four doubles are not a transfer
            // function at all. The error comes back through a `long *`.
            const uint32_t white = scratch + 0xA80, curve = scratch + 0xAA0;
            const uint32_t cserr = scratch + 0xAE0;
            words(white, {floatBits(0.3127f), floatBits(0.3290f)});
            words(curve, {floatBits(1), floatBits(0), floatBits(0), floatBits(0),
                          floatBits(2.2f), floatBits(0), floatBits(0), floatBits(0)});
            words(cserr, {0x77777777u, guard});
            uint32_t grey = call(
                "_vImageCreateMonochromeColorSpaceWithWhitePointAndTransferFunction",
                {white, curve, 0, 0, cserr});
            printf("  CGFloat fields widened          %s, error %d guard %s\n",
                   ObjCBridge::isHandle(grey) ? "colour space" : "NOTHING",
                   static_cast<int32_t>(memory.read<uint32_t>(cserr)),
                   memory.read<uint32_t>(cserr + 4) == guard ? "intact" : "CLOBBERED");
            // ---- callbacks the callee is finished with when it returns.
            // What the callee is handed is a thunk of this host's, and what
            // is under test is what the thunk does with the arguments it is
            // called with -- so the callees here are this probe's own, which
            // call back with exactly the values the expected answers are
            // worked out from, and then two of the SDK's.
            //
            // The guest's side has to be code the image was built with: a
            // routine of the image's own, or a trap, which is a guest
            // function that is exactly one bridge call. The mix's paeth
            // (--mix) is the first kind -- PNG's Paeth predictor, three
            // integers in, and whichever of them is nearest a + b - c out,
            // so with two of them equal the answer is the third and says
            // which register each arrived in.
            const uint32_t paeth = mixOf(kMixPaeth)[0];
            // callGuest declines until the session has taken one trap through
            // the ordinary door; see session_live_.
            {
                Interpreter warm(img, memory, loader);
                warm.cpu().sp() = scratch + 0x6000;
                StopReason wr = warm.call(loader.trapForSymbol("_getpid"), {}, 64);
                if (wr == StopReason::ImportTrap) bridge.dispatch(warm, warm.stopImport());
            }
            // A generated entry made here rather than looked up: the same
            // frame, the same registers, and invokeCb where the table has it.
            auto enter = [&](auto&& entry, std::initializer_list<uint32_t> words) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = scratch + 0x7000;
                uint32_t i = 0, stack = 0;
                for (uint32_t v : words) {
                    if (i < 4) probe.cpu().r[i] = v;
                    else memory.write<uint32_t>(probe.cpu().sp() + stack, v), stack += 4;
                    ++i;
                }
                probe.cpu().lr() = 0;
                ios32::gen::Frame f(probe, memory, bridge);
                f.named("_probe");
                entry(f);
                return probe.cpu().r[0];
            };
            struct Callee {
                // Calls back once and answers what it was answered.
                static long once(long a, int b, long (*fn)(long, int, void*), void* context) {
                    return fn(a, b, context);
                }
                // Six words of arguments, so two of them are on the guest's
                // stack, and an eight-byte answer.
                static double three(double x, double (*fn)(double, double, double)) {
                    return fn(x, 3.0, 0.5);
                }
                // A double first, which is two words and puts `a` in the third.
                static long wide(long a, long (*fn)(double, long)) { return fn(2.0, a); }
                // The callback on a thread that made no call.
                static long elsewhere(long (*fn)(long, int, void*), void* context) {
                    long got = 99;
                    std::thread other([&] { got = fn(7, 7, context); });
                    other.join();
                    return got;
                }
                // The callback kept, which the generator's rule says a callee
                // of this kind does not do.
                static long (*&kept())(long, int, void*) {
                    static long (*fn)(long, int, void*) = nullptr;
                    return fn;
                }
                static long keep(long (*fn)(long, int, void*), void* context) {
                    kept() = fn;
                    return 0;
                }
                // A context that is not the one the guest gave.
                static long another(long (*fn)(long, int, void*), void* context) {
                    static int mine;
                    return fn(7, 7, &mine);
                }
                static long given(long (*fn)(long, int, void*), void* context) {
                    return fn ? 1 : 2;
                }
                static long block(long x, long y, long (^fn)(long, long)) { return fn(x, y); }
                // An enumeration: called until told to stop, ten times at most.
                // What it is handed is a count from 0x3FF00000, so that a
                // double whose upper word it is is a number near one.
                static long until(void (^fn)(long, bool*)) {
                    bool stop = false;
                    long i = 0;
                    while (i < 10 && !stop) fn(0x3FF00000 + i++, &stop);
                    return i;
                }
            };
            struct Probe {
                static const char* name() { return "_probe"; }
            };
            using ios32::gen::CallbackShape;
            using ios32::gen::invokeCb;
            auto once = [&](uint32_t a, uint32_t b, uint32_t context) {
                return static_cast<int32_t>(enter(
                    [](ios32::gen::Frame& f) {
                        invokeCb<Probe, CallbackShape<3, true, 'n', 'n', 'w', 'x'>, 'n', 'n',
                                 'w', 'k', 'p'>(&Callee::once, f);
                    },
                    {a, b, paeth, context}));
            };
            // Each answer is the argument the other two agree against: a long
            // sign-extended both ways, an int, and the context -- which is the
            // guest's own word, a number here and nothing this host could
            // dereference.
            printf("  a callback's three arguments    %d %d %d\n",
                   once(static_cast<uint32_t>(-5), 3, 3),
                   once(3, static_cast<uint32_t>(-9), 3), once(10, 20, 15));
            // fma through its trap: x * 3 + 0.5, the last of them read off the
            // stack and the answer out of r0 and r1.
            uint32_t lo3 = enter(
                [](ios32::gen::Frame& f) {
                    invokeCb<Probe, CallbackShape<-1, true, 'q', 'q', 'q', 'q'>, 'q', 'q',
                             'k'>(&Callee::three, f);
                },
                {0, 0x40000000u, loader.trapForSymbol("_fma")});
            printf("  six words and a double back     %.4f\n", asDouble(lo3, r1()));
            // 2.0 is 0x40000000 in its upper word and nothing in its lower:
            // paeth(0, 0x40000000, a) is the upper word when a is zero and
            // zero when a is the upper word.
            auto wide = [&](uint32_t a) {
                return enter(
                    [](ios32::gen::Frame& f) {
                        invokeCb<Probe, CallbackShape<-1, true, 'n', 'q', 'n'>, 'n', 'n',
                                 'k'>(&Callee::wide, f);
                    },
                    {a, paeth});
            };
            printf("  a double is two words           %#x %#x\n", wide(0), wide(0x40000000u));
            // The thunk on a thread that is not the caller's, the thunk after
            // its call has returned, and the thunk handed a context the guest
            // did not give: none of them may enter the guest, and each is
            // answered zero. paeth(7, 7, 7) would have been seven.
            uint32_t off_thread = enter(
                [](ios32::gen::Frame& f) {
                    invokeCb<Probe, CallbackShape<1, true, 'n', 'n', 'w', 'x'>, 'n', 'k',
                             'p'>(&Callee::elsewhere, f);
                },
                {paeth, 7});
            enter(
                [](ios32::gen::Frame& f) {
                    invokeCb<Probe, CallbackShape<1, true, 'n', 'n', 'w', 'x'>, 'n', 'k',
                             'p'>(&Callee::keep, f);
                },
                {paeth, 7});
            const long late = Callee::kept() ? Callee::kept()(7, 7, memory.host(7)) : 99;
            uint32_t other_context = enter(
                [](ios32::gen::Frame& f) {
                    invokeCb<Probe, CallbackShape<1, true, 'n', 'n', 'w', 'x'>, 'n', 'k',
                             'p'>(&Callee::another, f);
                },
                {paeth, 7});
            printf("  not entered from elsewhere      thread %u, kept %ld, context %u\n",
                   off_thread, late, other_context);
            // No callback at all. Where the SDK lets it be null the callee is
            // told so; where it does not, the call is not made. And a word
            // that is not code the guest has mapped is not a function.
            auto given = [&](bool nonnull, uint32_t fn) {
                return nonnull
                    ? enter([](ios32::gen::Frame& f) {
                                invokeCb<Probe, CallbackShape<1, true, 'n', 'n', 'w', 'x'>,
                                         'n', 'k', 'p'>(&Callee::given, f);
                            },
                            {fn, 0})
                    : enter([](ios32::gen::Frame& f) {
                                invokeCb<Probe, CallbackShape<1, false, 'n', 'n', 'w', 'x'>,
                                         'n', 'k', 'p'>(&Callee::given, f);
                            },
                            {fn, 0});
            };
            printf("  a null callback                 nullable %u, never null %u, "
                   "unmapped %u\n",
                   given(false, 0), given(true, 0), given(false, 0x10));
            // A block: the literal goes where a method's self goes, so the
            // function behind it is called (literal, x, y). With y the
            // literal's own address the answer is x, and with x and y equal
            // it is the literal.
            uint32_t stack_isa = 0;
            for (const auto& imp : loader.imports()) {
                if (imp.symbol == "__NSConcreteStackBlock" && !imp.sites.empty()) {
                    stack_isa = memory.read<uint32_t>(imp.sites.front());
                }
            }
            const uint32_t literal = scratch + 0xB00;
            auto block = [&](uint32_t invoke) {
                words(literal, {stack_isa, 0, 0, invoke, 0});
                return literal;
            };
            auto viaBlock = [&](uint32_t x, uint32_t y, uint32_t fn) {
                return enter(
                    [](ios32::gen::Frame& f) {
                        invokeCb<Probe, CallbackShape<-1, true, 'n', 'n', 'n'>, 'n', 'n', 'n',
                                 'K'>(&Callee::block, f);
                    },
                    {x, y, fn});
            };
            block(paeth);
            const uint32_t second = viaBlock(1234, literal, literal);
            const uint32_t first = viaBlock(5, 5, literal);
            // Zeroes are not a literal and not a token, so they are not a block.
            memset(memory.host(scratch + 0xB40), 0, 32);
            printf("  a block is called with itself   %u %s, not a block %u\n", second,
                   stack_isa && first == literal ? "itself" : "SOMETHING ELSE",
                   viaBlock(5, 5, scratch + 0xB40));
            // `bool *stop`. frexp through its trap writes an exponent through
            // its third word, which is where the flag's cell is; getpid
            // writes nothing. So one stops the enumeration at once and the
            // other lets it run to its ten. The double frexp is handed is the
            // block's address under the count, a number near one whose
            // exponent is one: a denormal's is nought, as an iPhone's frexp
            // answers it (imports/libm.rs), and would stop nothing.
            auto until = [&](const char* sym) {
                block(loader.trapForSymbol(sym));
                return enter(
                    [](ios32::gen::Frame& f) {
                        invokeCb<Probe, CallbackShape<-1, true, 'v', 'n', 'o'>, 'n',
                                 'K'>(&Callee::until, f);
                    },
                    {literal});
            };
            printf("  a flag to stop with             %u then %u\n", until("_frexp"),
                   until("_getpid"));
            // The SDK's own, through the table. A queue of two buffers walked
            // with CFEqual's trap as the callback: (buffer, refcon) compared,
            // and a non-zero answer ends the walk and is what the call
            // returns. Given the second buffer's handle as the refcon it is
            // 1, which needs both the buffer and the refcon to have arrived
            // as the handles they are; given the queue's, nothing is equal
            // and the walk runs out with 0.
            CMBufferQueueRef queue = nullptr;
            CMSampleBufferRef buffers[2] = {};
            CMBufferQueueCreate(nullptr, 0,
                                CMBufferQueueGetCallbacksForUnsortedSampleBuffers(), &queue);
            for (CMSampleBufferRef& b : buffers) {
                CMSampleBufferCreate(nullptr, nullptr, false, nullptr, nullptr, nullptr, 0, 0,
                                     nullptr, 0, nullptr, &b);
                if (queue && b) CMBufferQueueEnqueue(queue, b);
            }
            const uint32_t hq = queue ? bridge.handleFor(queue) : 0;
            const uint32_t hb = buffers[1] ? bridge.handleFor(buffers[1]) : 0;
            const uint32_t equal = loader.trapForSymbol("_CFEqual");
            printf("  a queue walked by a guest call  %d then %d\n",
                   static_cast<int32_t>(
                       call("_CMBufferQueueCallForEachBuffer", {hq, equal, hb})),
                   static_cast<int32_t>(
                       call("_CMBufferQueueCallForEachBuffer", {hq, equal, hq})));
            // And a block of the guest's handed to ImageIO: three tags, and a
            // block that answers whether to go on. CFStringGetTypeID's trap
            // answers a non-zero number whatever it is called with, so every
            // tag is visited; CFStringGetLength's is handed a block literal
            // where it wants a string, refuses and answers zero, so the first
            // tag is the last. Both are generated, so each visit is counted.
            const uint32_t meta = call("_CGImageMetadataCreateMutable", {});
            for (const char* path : {"dc:title", "dc:format", "xmp:CreatorTool"}) {
                call("_CGImageMetadataSetValueWithPath",
                     {meta, 0,
                      call("_CFStringCreateWithCString", {0, put(text, path), utf8}), s});
            }
            auto visits = [&](const char* sym) {
                block(loader.trapForSymbol(sym));
                const uint64_t before = ios32::gen::calls();
                call("_CGImageMetadataEnumerateTagsUsingBlock", {meta, 0, 0, literal});
                return static_cast<unsigned>(ios32::gen::calls() - before - 1);
            };
            printf("  tags walked by a guest block    %u then %u\n",
                   visits("_CFStringGetTypeID"), visits("_CFStringGetLength"));
            // ---- vectors by value. vForce takes four singles as one
            // sixteen-byte vector, and the guest passes that in the core
            // registers: four words wherever the argument list stands, and
            // the answer in r0 to r3.
            auto fourFloats = [&](const char* what) {
                printf("  %-30s %g %g %g %g\n", what, asFloat(probe.cpu().r[0]),
                       asFloat(probe.cpu().r[1]), asFloat(probe.cpu().r[2]),
                       asFloat(probe.cpu().r[3]));
            };
            call("_vsqrtf", {floatBits(1), floatBits(4), floatBits(9), floatBits(16)});
            fourFloats("a vector in r0-r3 and back");
            // Two of them: the second is whole on the stack, and dividing
            // says which was which.
            call("_vdivf", {floatBits(8), floatBits(18), floatBits(32), floatBits(50),
                            floatBits(2), floatBits(3), floatBits(4), floatBits(5)});
            fourFloats("a second vector on the stack");
            // Integers in the second: 2^2, 3^2, 4^3, 5^1.
            call("_vipowf", {floatBits(2), floatBits(3), floatBits(4), floatBits(5),
                             2, 2, 3, 1});
            fourFloats("a vector of integers");
            // And a vector the callee writes through a pointer: the cosines
            // of nought come back in the registers, the sines land in the
            // guest's sixteen bytes and not in the word after them.
            const uint32_t vout = scratch + 0xC00;
            memset(memory.host(vout), 0xA5, 20);
            call("_vsincosf", {0, 0, 0, 0, vout});
            printf("  a vector through a pointer      cos %g sin %g %g %g %g guard %s\n",
                   asFloat(probe.cpu().r[3]), asFloat(memory.read<uint32_t>(vout)),
                   asFloat(memory.read<uint32_t>(vout + 4)),
                   asFloat(memory.read<uint32_t>(vout + 8)),
                   asFloat(memory.read<uint32_t>(vout + 12)),
                   memory.read<uint32_t>(vout + 16) == 0xA5A5A5A5u ? "intact" : "CLOBBERED");
            // A vector that does not start in r0. No SDK function has a word
            // ahead of one, so the callee is this probe's: the vector is r1,
            // r2, r3 and one word of stack, and the integer after it is the
            // next word of stack, with nothing skipped to align either.
            using Four = float __attribute__((__vector_size__(16)));
            struct Vectors {
                static Four between(int a, Four v, int b) {
                    return Four{v[0] + a, v[1] + b, v[2], v[3]};
                }
            };
            enter([](ios32::gen::Frame& f) {
                      ios32::gen::invoke<'V', 'w', 'V', 'w'>(&Vectors::between, f);
                  },
                  {100, floatBits(1), floatBits(2), floatBits(3), floatBits(4), 200});
            fourFloats("a vector split across r3");

            // ---- structs and unions by value, read as the guest's image of
            // them. GLKit's types are unions of floats, the same bytes on
            // both sides, and its matrix stack takes and answers them whole.
            const uint32_t stack4 = call("_GLKMatrixStackCreate", {0});
            const uint32_t gout = scratch + 0xC40;
            // Sixteen words after a token: three in registers, thirteen on
            // the stack, although the type asks to be aligned to sixteen.
            call("_GLKMatrixStackLoadMatrix4",
                 {stack4, floatBits(1), floatBits(2), floatBits(3), floatBits(4),
                  floatBits(5), floatBits(6), floatBits(7), floatBits(8),
                  floatBits(9), floatBits(10), floatBits(11), floatBits(12),
                  floatBits(13), floatBits(14), floatBits(15), floatBits(16)});
            auto floatAt = [&](uint32_t at, unsigned i) {
                return asFloat(memory.read<uint32_t>(at + 4 * i));
            };
            // The answer goes to the caller's buffer, whose address comes
            // ahead of the token and is what r0 holds afterwards.
            memset(memory.host(gout), 0xA5, 80);
            uint32_t back = call("_GLKMatrixStackGetMatrix4", {gout, stack4});
            printf("  a matrix by value both ways     %g %g %g %g to %s guard %s\n",
                   floatAt(gout, 0), floatAt(gout, 5), floatAt(gout, 12), floatAt(gout, 15),
                   back == gout ? "the buffer" : "SOMEWHERE ELSE",
                   memory.read<uint32_t>(gout + 64) == 0xA5A5A5A5u ? "intact" : "CLOBBERED");
            // Twelve bytes after the token fill the registers exactly.
            call("_GLKMatrixStackLoadMatrix4",
                 {stack4, floatBits(1), 0, 0, 0, 0, floatBits(1), 0, 0,
                  0, 0, floatBits(1), 0, 0, 0, 0, floatBits(1)});
            call("_GLKMatrixStackTranslateWithVector3",
                 {stack4, floatBits(2), floatBits(3), floatBits(4)});
            call("_GLKMatrixStackGetMatrix4", {gout, stack4});
            printf("  three floats in r1-r3           %g %g %g\n", floatAt(gout, 12),
                   floatAt(gout, 13), floatAt(gout, 14));
            // A float between the token and the struct: the axis is r2, r3
            // and a word of stack. Half a turn about z.
            call("_GLKMatrixStackRotateWithVector3",
                 {stack4, floatBits(3.14159265f), 0, 0, floatBits(1)});
            call("_GLKMatrixStackGetMatrix4", {gout, stack4});
            printf("  a float and then a struct       %.3f %.3f %.3f\n", floatAt(gout, 0),
                   floatAt(gout, 5), floatAt(gout, 10));
            // Thirty-six bytes answered: the buffer's address, then nothing
            // else, and the bytes after the thirty-sixth are the caller's.
            memset(memory.host(gout), 0xA5, 80);
            call("_GLKMatrixStackGetMatrix3", {gout, stack4});
            printf("  nine floats answered            %.3f %.3f %.3f guard %s\n",
                   floatAt(gout, 0), floatAt(gout, 4), floatAt(gout, 8),
                   memory.read<uint32_t>(gout + 36) == 0xA5A5A5A5u ? "intact" : "CLOBBERED");
            // A struct in and a struct out of one call: the buffer's address
            // takes r0, so the nine floats start in r1 and six are on the
            // stack. The identity is no rotation, which is (0, 0, 0, 1).
            call("_GLKQuaternionMakeWithMatrix3",
                 {gout, floatBits(1), 0, 0, 0, floatBits(1), 0, 0, 0, floatBits(1)});
            printf("  a struct in, a struct out       %g %g %g %g\n", floatAt(gout, 0),
                   floatAt(gout, 1), floatAt(gout, 2), floatAt(gout, 3));
            // A float answer from a struct argument. The angle is twice the
            // arc cosine of the fourth word and of no other.
            printf("  the fourth word of a struct     %.4f %.4f\n",
                   asFloat(call("_GLKQuaternionAngle", {0, 0, 0, floatBits(1)})),
                   asFloat(call("_GLKQuaternionAngle", {floatBits(1), 0, 0, 0})));
            // A token answer, which is the three floats as Foundation prints
            // them.
            memset(memory.host(out), 0, 64);
            call("_CFStringGetCString",
                 {call("_NSStringFromGLKVector3",
                       {floatBits(1), floatBits(2), floatBits(3)}),
                  out, 64, utf8});
            printf("  a struct read by Foundation     \"%s\"\n",
                   reinterpret_cast<const char*>(memory.host(out)));
            // A struct by value and a run of the same union behind a
            // pointer, which is the guest's own bytes: half a turn about z
            // takes (1, 2, 3) to (-1, -2, 3). The pointer and the count are
            // the fifth and sixth words.
            const uint32_t vecs = scratch + 0xCC0;
            words(vecs, {floatBits(1), floatBits(2), floatBits(3),
                         floatBits(4), floatBits(5), floatBits(6), 0xA5A5A5A5u});
            call("_GLKQuaternionRotateVector3Array", {0, 0, floatBits(1), 0, vecs, 2});
            printf("  a run of unions where they lie  %g %g %g, %g %g %g guard %s\n",
                   floatAt(vecs, 0), floatAt(vecs, 1), floatAt(vecs, 2), floatAt(vecs, 3),
                   floatAt(vecs, 4), floatAt(vecs, 5),
                   memory.read<uint32_t>(vecs + 24) == 0xA5A5A5A5u ? "intact" : "CLOBBERED");

            // A struct that is not whole words and not the same on both
            // sides. Nothing in the SDK that can be called here takes one, so
            // the struct and its description are this probe's, read by the
            // same ByImage the generated file derives from. A short, a long,
            // a CGFloat, a pointer and a token: twenty bytes in the guest,
            // which lays them at 0, 4, 8, 12 and 16.
            struct Mixed {
                short tag;
                long count;
                double scale;
                const char* name;
                CFStringRef label;
            };
            struct MixedMirror {
                enum : uint32_t { kGuestSize = 20 };
                static void each(ios32::gen::detail::ImageIn& io, uint32_t g, Mixed& v) {
                    io.same<2>(g, v.tag);
                    io.conv<4>(g + 4, v.count);
                    io.conv<4>(g + 8, v.scale);
                    io.addr(g + 12, v.name);
                    io.token(g + 16, v.label);
                }
                static void each(ios32::gen::detail::ImageOut& io, uint32_t g, Mixed& v) {
                    io.same<2>(g, v.tag);
                    io.conv<4>(g + 4, v.count);
                    io.conv<4>(g + 8, v.scale);
                    io.token(g + 16, v.label);
                }
            };
            using MixedImage = ios32::gen::detail::ByImage<Mixed, MixedMirror>;
            Mixed got{};
            int ahead = 0, behind = 0;
            bool declined = false;
            auto readMixed = [&](ios32::gen::Frame& f) {
                ahead = ios32::gen::argIn<'w', int>(f);
                got = MixedImage::read(f);
                behind = ios32::gen::argIn<'w', int>(f);
                declined = f.refused();
            };
            // One word ahead of it, so the struct is r1 to r3 and two words
            // of stack. The upper half of the first word is not part of the
            // short and is not read as part of anything.
            enter(readMixed, {7, 0xDEADFFFEu, static_cast<uint32_t>(-5), floatBits(1.5f),
                              put(text, "alpha"), s, 9});
            printf("  a struct of five kinds          %d: %d %ld %g \"%s\" %ld chars: %d\n",
                   ahead, got.tag, got.count, got.scale, got.name ? got.name : "(null)",
                   got.label ? static_cast<long>(CFStringGetLength(got.label)) : -1L,
                   behind);
            // A token field that is no token refuses the call, as a token
            // argument on its own would.
            enter(readMixed, {7, 2, 3, floatBits(1), 0, 0x12345678u, 9});
            printf("  a field that is not a token     %s\n",
                   declined ? "refused" : "ACCEPTED");
            // And back: the host's long and double narrowed to the guest's
            // four bytes each, the token as the handle it already has.
            const uint32_t mout = scratch + 0xD00;
            auto writeMixed = [&](ios32::gen::Frame& f) {
                ios32::gen::detail::Writer w(f, f.next());
                MixedImage::write(w, Mixed{-2, -5, 2.25, nullptr, got.label});
            };
            memset(memory.host(mout), 0xA5, 32);
            enter(readMixed, {7, 0xFFFEu, 1, floatBits(1), 0, s, 9});
            enter(writeMixed, {mout});
            printf("  ...and written back             %d %d %g %s guard %s\n",
                   static_cast<int16_t>(memory.read<uint16_t>(mout)),
                   static_cast<int32_t>(memory.read<uint32_t>(mout + 4)),
                   asFloat(memory.read<uint32_t>(mout + 8)),
                   memory.read<uint32_t>(mout + 16) == s ? "the same handle" : "ANOTHER",
                   memory.read<uint32_t>(mout + 20) == 0xA5A5A5A5u ? "intact" : "CLOBBERED");
            // Six bytes: two words coming in, the second only half the
            // struct's, and six bytes going out -- not eight.
            struct Odd {
                short a;
                char b, c;
                short d;
            };
            struct OddMirror {
                enum : uint32_t { kGuestSize = 6 };
                static void each(ios32::gen::detail::ImageIn& io, uint32_t g, Odd& v) {
                    io.same<6>(g, v);
                }
                static void each(ios32::gen::detail::ImageOut& io, uint32_t g, Odd& v) {
                    io.same<6>(g, v);
                }
            };
            using OddImage = ios32::gen::detail::ByImage<Odd, OddMirror>;
            Odd odd{};
            enter([&](ios32::gen::Frame& f) {
                      ahead = ios32::gen::argIn<'w', int>(f);
                      odd = OddImage::read(f);
                      behind = ios32::gen::argIn<'w', int>(f);
                  },
                  {7, 0x02010064u, 0xDEAD0003u, 9});
            memset(memory.host(mout), 0xA5, 32);
            enter([&](ios32::gen::Frame& f) {
                      ios32::gen::detail::Writer w(f, f.next());
                      OddImage::write(w, odd);
                  },
                  {mout});
            printf("  six bytes are two words in      %d: %d %d %d %d: %d\n", ahead, odd.a,
                   odd.b, odd.c, odd.d, behind);
            printf("  ...and six bytes out            %d %d guard %s\n",
                   static_cast<int16_t>(memory.read<uint16_t>(mout)),
                   static_cast<int16_t>(memory.read<uint16_t>(mout + 4)),
                   memory.read<uint16_t>(mout + 6) == 0xA5A5u ? "intact" : "CLOBBERED");
            printf("  generated calls made            %llu\n",
                   static_cast<unsigned long long>(ios32::gen::calls()));

            // The constructors that take the guest's bytes and a deallocator
            // for them, which are not generated: a generated one passes the
            // deallocator through, the guest's null is the default one, and
            // the object's end is the host's free of a guest address. Each is
            // made over guest bytes with a null deallocator, used, and let go
            // of the way a session lets go -- the guest's release and then
            // the table's -- which is where the free came.
            {
                const char* lending[] = {"_CFReadStreamCreateWithBytesNoCopy",
                                         "_CFStringCreateWithPascalStringNoCopy",
                                         "_CFStringCreateMutableWithExternalCharactersNoCopy",
                                         "_CFDataCreateWithBytesNoCopy",
                                         "_CFStringCreateWithBytesNoCopy",
                                         "_CFStringCreateWithCharactersNoCopy",
                                         "_CFStringCreateWithCStringNoCopy"};
                std::string generated;
                for (const char* name : lending)
                    if (ios32::gen::lookup(name)) generated += std::string(generated.empty() ? "" : " ") + name;
                printf("  no-copy constructors generated  %s\n", generated.empty() ? "none" : generated.c_str());

                auto hand = [&](const char* sym, std::initializer_list<uint32_t> words) -> uint32_t {
                    for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                    probe.cpu().sp() = scratch + 0x7000;
                    uint32_t i = 0, stack = 0;
                    for (uint32_t v : words) {
                        if (i < 4) probe.cpu().r[i] = v;
                        else memory.write<uint32_t>(probe.cpu().sp() + stack, v), stack += 4;
                        ++i;
                    }
                    probe.cpu().lr() = 0;
                    std::string serr;
                    return bridge.cg().call(sym, probe, memory, bridge, &serr) ? probe.cpu().r[0] : 0;
                };
                const uint32_t lent = 0xC0120000u;
                if (!memory.mapRange(lent, 0x1000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(lent), 0, 0x1000);
                auto wide = [&](uint32_t at, const char* s) {
                    for (size_t i = 0; s[i]; ++i) memory.write<uint16_t>(at + 2 * i, static_cast<uint8_t>(s[i]));
                };
                auto wideIs = [&](uint32_t at, const char* s) {
                    for (size_t i = 0; s[i]; ++i)
                        if (memory.read<uint16_t>(at + 2 * i) != static_cast<uint8_t>(s[i])) return false;
                    return true;
                };
                auto textIs = [&](uint32_t h, const char* s) {
                    CFStringRef want = CFStringCreateWithCString(nullptr, s, kCFStringEncodingUTF8);
                    const bool same = h && CFEqual((CFStringRef)bridge.objectFor(h), want);
                    CFRelease(want);
                    return same;
                };

                // A stream over twelve bytes, read to its end.
                const uint32_t bytes = put(lent + 0x000, "stream bytes");
                const uint32_t stream = hand("_CFReadStreamCreateWithBytesNoCopy", {0, bytes, 12, 0});
                CFReadStreamRef rs = stream ? (CFReadStreamRef)bridge.objectFor(stream) : nullptr;
                UInt8 got[16] = {};
                const long count = rs && CFReadStreamOpen(rs) ? static_cast<long>(CFReadStreamRead(rs, got, 16)) : -1;
                const bool stream_read = count == 12 && memcmp(got, "stream bytes", 12) == 0;
                if (rs) CFReadStreamClose(rs);

                // A Pascal string: a length byte and five characters.
                memcpy(memory.host(lent + 0x040), "\005hello", 6);
                const uint32_t counted =
                    hand("_CFStringCreateWithPascalStringNoCopy", {0, lent + 0x040, kCFStringEncodingASCII, 0});
                const bool pascal_read = textIs(counted, "hello");

                // A mutable string over eight characters' room, three used.
                // An edit within the room is made in the guest's buffer; one
                // past it moves the string off the buffer, which keeps what
                // it had; and a larger buffer of the guest's is edited in
                // place again.
                const uint32_t small = lent + 0x080, large = lent + 0x100;
                wide(small, "abc");
                const uint32_t ext =
                    hand("_CFStringCreateMutableWithExternalCharactersNoCopy", {0, small, 3, 8, 0});
                CFMutableStringRef ms = ext ? (CFMutableStringRef)bridge.objectFor(ext) : nullptr;
                if (ms) CFStringAppend(ms, CFSTR("de"));
                const bool in_place = textIs(ext, "abcde") && wideIs(small, "abcde");
                if (ms) CFStringAppend(ms, CFSTR("fghijklmnopqrstuvwxyz"));
                const bool grown = textIs(ext, "abcdefghijklmnopqrstuvwxyz") && wideIs(small, "abcde") &&
                                   memory.read<uint16_t>(small + 16) == 0;
                wide(large, "xyz");
                if (ext) call("_CFStringSetExternalCharactersNoCopy", {ext, large, 3, 64});
                if (ms) CFStringAppend(ms, CFSTR("w"));
                const bool given = textIs(ext, "xyzw") && wideIs(large, "xyzw");
                // And one with no characters yet.
                const uint32_t none =
                    hand("_CFStringCreateMutableWithExternalCharactersNoCopy", {0, 0, 0, 0, 0});
                if (none) CFStringAppend((CFMutableStringRef)bridge.objectFor(none), CFSTR("late"));
                const bool from_none = textIs(none, "late");

                for (uint32_t h : {stream, counted, ext, none})
                    if (h) CFRelease((CFTypeRef)bridge.objectFor(h));
                bridge.shutdown();
                bridge.releaseGuestCode();
                bridge.releaseHandles();
                const bool intact = memcmp(memory.host(bytes), "stream bytes", 13) == 0 &&
                                    memcmp(memory.host(lent + 0x040), "\005hello", 6) == 0 &&
                                    wideIs(small, "abcde") && wideIs(large, "xyzw");
                printf("  a stream over guest bytes       %s\n", stream_read ? "read 12" : "NOT READ");
                printf("  a Pascal string over them       %s\n", pascal_read ? "hello" : "NOT READ");
                printf("  an external string edits        %s, %s, %s, %s\n",
                       in_place ? "in place" : "NOT IN PLACE", grown ? "grows off the buffer" : "DID NOT GROW",
                       given ? "takes a new buffer" : "TOOK NO NEW BUFFER",
                       from_none ? "starts from none" : "DID NOT START FROM NONE");
                printf("  ...and all let go               %s\n",
                       intact ? "the guest's bytes its own" : "THE GUEST'S BYTES CHANGED");
            }
            return 0;
        }

        if (do_dispatch) {
            hdr("dispatch queues");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 4096);
            probe.cpu().sp() = scratch + 4096 - 64;

            auto shim = [&](const char* sym, uint32_t a0, uint32_t a1) -> uint32_t {
                uint32_t idx = UINT32_MAX;
                for (size_t i = 0; i < loader.imports().size(); ++i) {
                    if (loader.imports()[i].symbol == sym) idx = (uint32_t)i;
                }
                if (idx == UINT32_MAX) {
                    printf("  %s is not imported by this app\n", sym);
                    return 0;
                }
                probe.cpu().r[0] = a0;
                probe.cpu().r[1] = a1;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) printf("  %s: \033[33m%s\033[0m\n", sym, br.error.c_str());
                return probe.cpu().r[0];
            };
            // An invoke that returns without running anything. pthread_self is
            // answered by the bridge itself, so a block whose body is that trap
            // enters the guest, comes straight back and leaves the order it was
            // run in as the only thing it changed.
            uint32_t inert = 0;
            for (const auto& imp : loader.imports()) {
                if (imp.symbol == "_pthread_self") inert = imp.trap_addr;
            }
            // isa, flags, reserved, invoke, descriptor. The isa is deliberately
            // not __NSConcreteStackBlock: a stack block would be copied, and
            // the address the copy landed at is not one this can predict.
            uint32_t next = scratch + 0x100;
            auto block = [&]() -> uint32_t {
                uint32_t at = next;
                next += 32;
                memory.write<uint32_t>(at + 12, inert);
                return at;
            };
            memcpy(memory.host(scratch), "probe", 6);
            uint32_t qa = shim("_dispatch_queue_create", scratch, 0);
            uint32_t qb = shim("_dispatch_queue_create", scratch, 0);
            printf("  queues %#x and %#x\n", qa, qb);

            uint32_t b1 = block(), b2 = block(), b3 = block();
            printf("  async %#x on %#x, %#x on %#x, %#x on %#x\n", b1, qa, b2, qb, b3, qa);
            shim("_dispatch_async", qa, b1);
            shim("_dispatch_async", qb, b2);
            shim("_dispatch_async", qa, b3);
            printf("  draining\n");
            bridge.pumpThreads(false, true);

            // The predicate is four bytes of guest memory and the block runs
            // for the first call only.
            uint32_t pred = scratch + 0x40, b4 = block();
            printf("  once %#x on predicate %#x\n", b4, pred);
            shim("_dispatch_once", pred, b4);
            shim("_dispatch_once", pred, b4);
            printf("  predicate is %#x\n", memory.read<uint32_t>(pred));

            // A sync block goes behind what its queue is already owed.
            uint32_t b5 = block(), b6 = block();
            printf("  async %#x then sync %#x, both on %#x\n", b5, b6, qa);
            shim("_dispatch_async", qa, b5);
            shim("_dispatch_sync", qa, b6);

            // The global queues are the exception to all of the above. They
            // are concurrent, which makes them the one place a guest may put
            // work that never returns -- so a block submitted to one gets a
            // guest thread and never reaches the drain. Read from the drain's
            // own log rather than from a counter: what is being claimed is
            // that this block is not the FIFO's, and the FIFO saying nothing
            // about it is exactly that claim.
            //
            // IOS32_DISPATCH_THREADS=0 is the falsification arm -- the suite
            // runs this probe both ways, and with it set the same block has to
            // be seen going through the drain.
            uint32_t qg = shim("_dispatch_get_global_queue", 0, 0);
            uint32_t b7 = block();
            printf("  async %#x on global queue %#x\n", b7, qg);
            shim("_dispatch_async", qg, b7);
            bridge.pumpThreads(false, true);

            // A serial queue of the guest's own, which gets a thread the same
            // way -- but one block at a time, because that is the promise a
            // serial queue makes and a global one does not.
            //
            // The block is held open rather than made slow. Its invoke is
            // _pthread_mutex_lock and its literal is the mutex, so a probe that
            // takes that mutex first decides the moment the block ends: no
            // sleep, no clock, and the order every line below reports is
            // decidable in advance. That is the whole reason this can be
            // checked at all -- a block that merely took a while would make
            // "did the one behind it wait" a race.
            uint32_t lock_trap = 0, unlock_trap = 0;
            for (const auto& imp : loader.imports()) {
                if (imp.symbol == "_pthread_mutex_lock") lock_trap = imp.trap_addr;
                if (imp.symbol == "_pthread_mutex_unlock") unlock_trap = imp.trap_addr;
            }
            if (lock_trap && unlock_trap) {
                uint32_t qs = shim("_dispatch_queue_create", scratch, 0);
                uint32_t held = next;
                next += 32;
                memory.write<uint32_t>(held + 12, lock_trap);
                uint32_t behind = block();
                // These four go to stderr, where the bridge's own lines go.
                // The suite reads the order of this section, and stdout is
                // block-buffered into a pipe while stderr is not -- so a
                // marker printed here would arrive nowhere near the lines it
                // is meant to sit between.
                fprintf(stderr, "  serial queue %#x: %#x held open, %#x behind it\n",
                        qs, held, behind);
                // Taken by this context first, so the block parks on it.
                shim("_pthread_mutex_lock", held, 0);
                shim("_dispatch_async", qs, held);
                shim("_dispatch_async", qs, behind);
                bridge.pumpThreads(false, true);
                bridge.pumpThreads(false, true);
                fprintf(stderr, "  serial: pumped with the block still out\n");
                shim("_pthread_mutex_unlock", held, 0);
                fprintf(stderr, "  serial: released\n");
                // A fixed count rather than "until the queue is free": the
                // thread needs a slice to take the mutex and return, the reap
                // that frees the queue runs at the end of a pump, and the
                // hand-over of the block behind it is that reap's doing -- so
                // it takes a few, and a loop with a condition in it would be
                // the one thing this probe is built to avoid.
                for (int i = 0; i < 8; ++i) bridge.pumpThreads(false, true);
                fprintf(stderr, "  serial: pumped after the release\n");
                // And a sync block, which goes behind both.
                uint32_t last = block();
                fprintf(stderr, "  serial: sync %#x\n", last);
                shim("_dispatch_sync", qs, last);
            } else {
                printf("  no pthread mutex to hold a block open with\n");
            }

            // A block out on a thread runs on its queue as far as the guest can
            // ask. Parse marks each serial queue with set_specific(queue, queue,
            // queue) and asserts the mark from inside the blocks it sends there.
            // This block is the question itself: its invoke is
            // _dispatch_get_specific and its literal is the key, so what its
            // thread exits with is the answer it was given.
            {
                const uint32_t get = loader.trapForSymbol("_dispatch_get_specific");
                loader.trapForSymbol("_dispatch_queue_set_specific");
                const uint32_t qk = shim("_dispatch_queue_create", scratch, 0);
                const uint32_t ask = next;
                next += 32;
                memory.write<uint32_t>(ask + 12, get);
                probe.cpu().r[2] = 0x5eca1ed;  // the value, which shim leaves in r2
                probe.cpu().r[3] = 0;
                shim("_dispatch_queue_set_specific", qk, ask);
                shim("_dispatch_async", qk, ask);
                const uint32_t out = bridge.queueThread(qk);
                if (out) {
                    for (int i = 0; i < 400 && !bridge.threadFinished(out); ++i) {
                        bridge.pumpThreads(false, true);
                        usleep(1000);
                    }
                    printf("  specific inside a block out on a thread: 0x%x\n",
                           bridge.threadExitValue(out));
                } else {
                    printf("  specific: the block was not handed to a thread\n");
                }
                for (int i = 0; i < 4; ++i) bridge.pumpThreads(false, true);
            }
            // A DATA_ADD source's handler on a queue of the guest's own runs
            // where the queue's other blocks do: on a thread, so that a
            // handler that waits -- Parse's processing queue waits for a
            // network command -- waits there and not on the main thread.
            // Held open on a mutex the probe has taken, so "still out on a
            // thread" is decidable.
            {
                const uint32_t add_type = scratch + 0x380;
                bridge.noteDispatchVariable("__dispatch_source_type_data_add", add_type);
                for (const char* sym : {"_dispatch_source_create", "_dispatch_source_set_event_handler",
                                        "_dispatch_resume", "_dispatch_source_merge_data",
                                        "_dispatch_source_cancel", "_pthread_mutex_unlock"})
                    loader.trapForSymbol(sym);
                const uint32_t qd = shim("_dispatch_queue_create", scratch, 0);
                probe.cpu().r[2] = 0;
                probe.cpu().r[3] = qd;
                const uint32_t src = shim("_dispatch_source_create", add_type, 0);
                const uint32_t held = next;
                next += 32;
                memory.write<uint32_t>(held + 12, loader.trapForSymbol("_pthread_mutex_lock"));
                shim("_pthread_mutex_lock", held, 0);
                shim("_dispatch_source_set_event_handler", src, held);
                shim("_dispatch_resume", src, 0);
                shim("_dispatch_source_merge_data", src, 1);
                for (int i = 0; i < 4; ++i) bridge.pumpThreads(false, true);
                printf("  data source handler out on a thread: %s\n",
                       bridge.queueThread(qd) ? "yes" : "no");
                shim("_pthread_mutex_unlock", held, 0);
                for (int i = 0; i < 400 && bridge.queueThread(qd); ++i) {
                    usleep(1000);
                    bridge.pumpThreads(false, true);
                }
                shim("_dispatch_source_cancel", src, 0);
            }
            // A global queue with every thread out. Each thread is held open on
            // a mutex this context took first, the same way the serial queue's
            // block is, and one inert block goes after them. It is owed a
            // thread and there is none, and on a device it waits for one: it
            // must not be the main thread's drain's, before the release or
            // after it. A network scanner put 254 blocking connects on a
            // global queue and the main thread ran the 190 left over, five
            // seconds each. Markers to stderr, for the order.
            {
                const uint32_t lock = loader.trapForSymbol("_pthread_mutex_lock");
                loader.trapForSymbol("_pthread_mutex_unlock");
                loader.trapForSymbol("_malloc");
                const uint32_t qf = shim("_dispatch_get_global_queue", 0, 0);
                for (int i = 0; i < 400 && bridge.freeGuestThreads() < 64; ++i) {
                    bridge.pumpThreads(false, true);
                    usleep(1000);
                }
                const size_t room = bridge.freeGuestThreads();
                const uint32_t pool = shim("_malloc", static_cast<uint32_t>((room + 1) * 64), 0);
                if (pool) {
                    memset(memory.host(pool), 0, (room + 1) * 64);
                    std::vector<uint32_t> held;
                    for (size_t i = 0; i < room; ++i) {
                        const uint32_t h = pool + static_cast<uint32_t>(i * 64);
                        memory.write<uint32_t>(h + 12, lock);
                        shim("_pthread_mutex_lock", h, 0);
                        shim("_dispatch_async", qf, h);
                        held.push_back(h);
                    }
                    const uint32_t after = pool + static_cast<uint32_t>(room * 64);
                    memory.write<uint32_t>(after + 12, inert);
                    fprintf(stderr, "  full: %zu held open on %#x, %#x after them\n",
                            room, qf, after);
                    shim("_dispatch_async", qf, after);
                    for (int i = 0; i < 8; ++i) bridge.pumpThreads(false, true);
                    fprintf(stderr, "  full: pumped with every thread out (%zu waiting)\n",
                            bridge.blocksWaitingOn(qf));
                    for (uint32_t h : held) shim("_pthread_mutex_unlock", h, 0);
                    fprintf(stderr, "  full: released\n");
                    for (int i = 0; i < 400 && bridge.blocksWaitingOn(qf); ++i) {
                        bridge.pumpThreads(false, true);
                        usleep(1000);
                    }
                    for (int i = 0; i < 400 && bridge.freeGuestThreads() < 64; ++i) {
                        bridge.pumpThreads(false, true);
                        usleep(1000);
                    }
                    fprintf(stderr, "  full: pumped after the release (%zu waiting)\n",
                            bridge.blocksWaitingOn(qf));
                }
            }
            // A block's thread ends, and a thread the guest makes is put in its
            // slot before anything has looked. A recycled slot keeps its
            // identity, so the identity a queue kept for its block out then
            // names a thread that has nothing to do with the block: a camera's
            // serial queue was held shut by a worker that waits on a condition
            // for good, and the dispatch_sync behind it waited out its five
            // seconds at every launch. A global queue's block in a group is
            // the same question, and there what never came was the notify.
            //
            // Both blocks are inert and end by themselves; nothing pumps until
            // the slots are retaken, because a pump is a reap and the reap
            // is what must come second. The threads put in the slots are held
            // open on mutexes this context took first, as the serial queue's
            // block is above -- pthread_create takes the lowest finished slot,
            // so they are made until both identities have come back, and the
            // ones that landed elsewhere are let go again. Then a notify on
            // the group, a block behind on the queue and a sync whose block
            // unlocks a mutex this context holds, so that it ran is read from
            // the mutex. Markers to stderr, for the order.
            {
                const uint32_t lock = loader.trapForSymbol("_pthread_mutex_lock");
                const uint32_t unlock = loader.trapForSymbol("_pthread_mutex_unlock");
                for (const char* sym : {"_pthread_create", "_dispatch_group_create",
                                        "_dispatch_group_async", "_dispatch_group_notify",
                                        "_malloc"})
                    loader.trapForSymbol(sym);
                for (int i = 0; i < 400 && bridge.freeGuestThreads() < 64; ++i) {
                    bridge.pumpThreads(false, true);
                    usleep(1000);
                }
                constexpr uint32_t kCell = 64, kTries = 72;
                const uint32_t pool = shim("_malloc", (8 + kTries) * kCell, 0);
                if (pool) {
                    memset(memory.host(pool), 0, (8 + kTries) * kCell);
                    auto cell = [&](uint32_t i, uint32_t invoke) {
                        const uint32_t at = pool + i * kCell;
                        memory.write<uint32_t>(at + 12, invoke);
                        return at;
                    };
                    const uint32_t first = cell(0, inert), grouped = cell(1, inert);
                    const uint32_t behind = cell(2, inert), last = cell(3, unlock);
                    const uint32_t notify = cell(4, inert), tid = cell(5, 0);
                    const uint32_t qs = shim("_dispatch_queue_create", scratch, 0);
                    const uint32_t qn = shim("_dispatch_queue_create", scratch, 0);
                    const uint32_t qg = shim("_dispatch_get_global_queue", 0, 0);
                    const uint32_t group = shim("_dispatch_group_create", 0, 0);
                    fprintf(stderr,
                            "  reuse: %#x on serial queue %#x, %#x on a global queue in a "
                            "group; %#x behind, sync %#x, notify %#x\n",
                            first, qs, grouped, behind, last, notify);
                    shim("_dispatch_async", qs, first);
                    const uint32_t t1 = bridge.blockThread(first);
                    probe.cpu().r[2] = grouped;
                    shim("_dispatch_group_async", group, qg);
                    const uint32_t t2 = bridge.blockThread(grouped);
                    // Ended, and their host threads gone: a slot whose host
                    // thread is still on its way out is passed over.
                    for (int i = 0; i < 2000 && !(bridge.threadFinished(t1) &&
                                                  bridge.threadFinished(t2)); ++i)
                        usleep(1000);
                    usleep(20000);
                    std::vector<uint32_t> occupants, others;
                    bool took1 = false, took2 = false;
                    for (uint32_t i = 0; t1 && t2 && i < kTries && !(took1 && took2); ++i) {
                        const uint32_t m = cell(8 + i, 0);
                        shim("_pthread_mutex_lock", m, 0);
                        memory.write<uint32_t>(tid, 0);
                        probe.cpu().r[2] = lock;
                        probe.cpu().r[3] = m;
                        shim("_pthread_create", tid, 0);
                        const uint32_t id = memory.read<uint32_t>(tid);
                        if (!id) {
                            usleep(1000);
                            continue;
                        }
                        if (id == t1) took1 = true;
                        if (id == t2) took2 = true;
                        (id == t1 || id == t2 ? occupants : others).push_back(m);
                    }
                    for (uint32_t m : others) shim("_pthread_mutex_unlock", m, 0);
                    for (int i = 0; i < 2000 &&
                                    bridge.freeGuestThreads() + occupants.size() < 64; ++i)
                        usleep(1000);
                    fprintf(stderr, "  reuse: both threads ended and a thread was put in "
                                    "each slot before a reap: %s\n",
                            took1 && took2 ? "yes" : "no");
                    probe.cpu().r[2] = notify;
                    shim("_dispatch_group_notify", group, qn);
                    shim("_dispatch_async", qs, behind);
                    shim("_pthread_mutex_lock", last, 0);
                    shim("_dispatch_sync", qs, last);
                    fprintf(stderr, "  reuse: sync returned, and its block %s\n",
                            bridge.guestMutexOwnerForProbe(last) ? "DID NOT RUN" : "ran");
                    for (int i = 0; i < 8; ++i) {
                        bridge.pumpThreads(false, true);
                        usleep(1000);
                    }
                    fprintf(stderr, "  reuse: pumped\n");
                    for (uint32_t m : occupants) shim("_pthread_mutex_unlock", m, 0);
                    for (int i = 0; i < 2000 && bridge.freeGuestThreads() < 64; ++i) {
                        bridge.pumpThreads(false, true);
                        usleep(1000);
                    }
                    fprintf(stderr, "  reuse: released\n");
                }
            }
            // A pthread_join that comes after its thread ended and another
            // thread took the slot. A pthread_t was the slot's identity and
            // the slot kept it, so the join found the thread there now,
            // waited for that one and answered with its exit value. A
            // joinable thread that ends unjoined keeps its pthread_t now, the
            // slot's next thread is given another, and the Mach port stays
            // the slot's for both.
            //
            // The thread joined is the pthread_self trap, so it exits with
            // its own pthread_t and ends by itself. The thread put in its
            // slot is the usleep trap, which ends by itself later and exits
            // with 0; which slot a thread is in is asked the way a guest can
            // ask it, by pthread_mach_thread_np. Three rounds: the thread
            // that ended is joined while the one in its slot sleeps; the one
            // in the slot is joined while the thread that ended is still
            // owed its join, and a third thread is put there before it is
            // given it; and a thread made detached is followed in its slot,
            // which leaves nothing.
            {
                const uint32_t sleep_trap = loader.trapForSymbol("_usleep");
                for (const char* sym : {"_pthread_create", "_pthread_join", "_malloc",
                                        "_pthread_attr_setdetachstate", "_pthread_equal",
                                        "_pthread_mach_thread_np", "_pthread_attr_init"})
                    loader.trapForSymbol(sym);
                auto settle = [&] {
                    for (int i = 0; i < 4000 && bridge.freeGuestThreads() < 64; ++i) {
                        bridge.pumpThreads(false, true);
                        usleep(1000);
                    }
                };
                settle();
                constexpr uint32_t kCell = 64, kTries = 24, kSleepUs = 400000;
                const uint32_t pool = shim("_malloc", 4 * kCell, 0);
                if (pool && inert && sleep_trap) {
                    memset(memory.host(pool), 0, 4 * kCell);
                    const uint32_t tid = pool, value = pool + kCell, attr = pool + 2 * kCell;
                    auto make = [&](uint32_t with, uint32_t start, uint32_t arg) {
                        memory.write<uint32_t>(tid, 0);
                        probe.cpu().r[2] = start;
                        probe.cpu().r[3] = arg;
                        shim("_pthread_create", tid, with);
                        return memory.read<uint32_t>(tid);
                    };
                    auto port_of = [&](uint32_t thread) {
                        return shim("_pthread_mach_thread_np", thread, 0);
                    };
                    // A thread that ends by itself, and then a thread of
                    // `start` in its slot: made until one has the first's
                    // port. The ones that landed elsewhere end by themselves.
                    auto follow = [&](uint32_t first, uint32_t start, uint32_t arg) -> uint32_t {
                        const uint32_t port = port_of(first);
                        for (uint32_t i = 0; first && i < kTries; ++i) {
                            const uint32_t id = make(0, start, arg);
                            if (id && port_of(id) == port) return id;
                            usleep(2000);
                        }
                        return 0;
                    };
                    auto ended = [&](uint32_t with) {
                        const uint32_t thread = make(with, inert, 0);
                        for (int i = 0; i < 2000 && !bridge.threadFinished(thread); ++i)
                            usleep(1000);
                        // And its host thread gone: a slot whose host thread
                        // is still on its way out is passed over.
                        usleep(20000);
                        return thread;
                    };
                    struct Joined { uint32_t rc, value; long ms; };
                    auto join = [&](uint32_t thread) {
                        memory.write<uint32_t>(value, 0xdeadbeefu);
                        const auto t0 = std::chrono::steady_clock::now();
                        const uint32_t rc = shim("_pthread_join", thread, value);
                        const long ms = static_cast<long>(
                            std::chrono::duration_cast<std::chrono::milliseconds>(
                                std::chrono::steady_clock::now() - t0).count());
                        return Joined{rc, memory.read<uint32_t>(value), ms};
                    };
                    auto yes = [](bool b) { return b ? "yes" : "no"; };

                    // One: the thread that ended, joined while the thread in
                    // its slot is asleep.
                    const uint32_t a1 = ended(0);
                    const uint32_t b1 = follow(a1, sleep_trap, kSleepUs);
                    const uint32_t a1_port = port_of(a1);
                    fprintf(stderr,
                            "  join: one: a thread ended and a thread was put in its slot: %s; "
                            "pthread_equal %u, one port %s and it names a context %s, "
                            "kept for a join %s\n",
                            yes(a1 && b1), shim("_pthread_equal", a1, b1),
                            yes(a1_port && a1_port == port_of(b1)),
                            yes(bridge.describeMachThreadPort(a1_port).names_a_context),
                            yes(bridge.endedRunKept(a1)));
                    const Joined j1 = join(a1);
                    fprintf(stderr,
                            "  join: one: pthread_join of the thread that ended returned %u with "
                            "its own pthread_t %s, at once %s, the thread in its slot asleep %s, "
                            "kept after %s\n",
                            j1.rc, yes(a1 && j1.value == a1), yes(j1.ms < 150),
                            yes(b1 && !bridge.threadFinished(b1)), yes(bridge.endedRunKept(a1)));
                    const Joined j1b = join(b1);
                    fprintf(stderr, "  join: one: ...and of the thread in its slot: %u with %#x, "
                                    "finished %s\n",
                            j1b.rc, j1b.value, yes(bridge.threadFinished(b1)));
                    settle();

                    // Two: the thread in the slot, joined while the thread
                    // that ended there is still owed its join.
                    const uint32_t a2 = ended(0);
                    const uint32_t b2 = follow(a2, sleep_trap, kSleepUs);
                    const Joined j2b = join(b2);
                    fprintf(stderr,
                            "  join: two: pthread_join of the thread in the slot returned %u with "
                            "%#x, waited for it %s, finished %s, the thread that ended still kept "
                            "%s\n",
                            j2b.rc, j2b.value, yes(b2 && j2b.ms >= kSleepUs / 1000 / 2),
                            yes(b2 && bridge.threadFinished(b2)), yes(bridge.endedRunKept(a2)));
                    usleep(20000);
                    // A third thread there, which answers pthread_self.
                    const uint32_t c2 = follow(a2, inert, 0);
                    const uint32_t equal_ac = shim("_pthread_equal", a2, c2);
                    const Joined j2c = join(c2);
                    fprintf(stderr,
                            "  join: two: a third thread in the slot: %s; pthread_equal with the "
                            "thread that ended %u, exits with its own pthread_self %s\n",
                            yes(c2 != 0), equal_ac, yes(c2 && j2c.value == c2));
                    const Joined j2 = join(a2);
                    fprintf(stderr,
                            "  join: two: pthread_join of the thread that ended returned %u with "
                            "its own pthread_t %s, kept after %s\n",
                            j2.rc, yes(a2 && j2.value == a2), yes(bridge.endedRunKept(a2)));
                    settle();

                    // Three: a thread made detached leaves nothing, and its
                    // pthread_t is the slot's next thread's.
                    const size_t kept_before = bridge.endedRunsKept();
                    shim("_pthread_attr_init", attr, 0);
                    shim("_pthread_attr_setdetachstate", attr, 2 /* PTHREAD_CREATE_DETACHED */);
                    const uint32_t a3 = ended(attr);
                    const uint32_t b3 = follow(a3, sleep_trap, 1000);
                    fprintf(stderr,
                            "  join: three: a detached thread ended and a thread was put in its "
                            "slot: %s; kept for a join %s (%zu more than before), the pthread_t "
                            "handed on %s\n",
                            yes(a3 && b3), yes(bridge.endedRunKept(a3)),
                            bridge.endedRunsKept() - kept_before, yes(a3 && a3 == b3));
                    join(b3);
                    settle();
                    fprintf(stderr, "  join: released\n");
                }
            }
            // A callback on a framework's thread that waits on a dispatch
            // semaphore with a guest mutex held, for something only the main
            // thread will do. Titanium's Kroll thread in
            // TiThreadPerformOnMainThread is the case: it queues a block for
            // the main queue and waits, and the main thread needs the turn to
            // run that block. The wait is timed at two seconds so that this
            // ends either way; what is asked is whether the main thread got
            // the turn within one, and what the wait then answered.
            {
                const uint32_t lock = loader.trapForSymbol("_pthread_mutex_lock");
                const uint32_t unlock = loader.trapForSymbol("_pthread_mutex_unlock");
                const uint32_t wait = loader.trapForSymbol("_dispatch_semaphore_wait");
                for (const char* sym : {"_dispatch_semaphore_create", "_dispatch_semaphore_signal",
                                        "_dispatch_time"})
                    loader.trapForSymbol(sym);
                const uint32_t sem = shim("_dispatch_semaphore_create", 0, 0);
                probe.cpu().r[2] = 2000000000u;  // the delta, r2:r3
                probe.cpu().r[3] = 0;
                const uint32_t lo = shim("_dispatch_time", 0, 0);
                const uint32_t hi = probe.cpu().r[1];
                const uint32_t mtx = next;
                next += 64;
                std::atomic<int> stage{0};
                uint64_t answered = UINT64_MAX;
                double waited = 0.0;
                std::thread a([&] {
                    armFaultStack();
                    bridge.adoptCallbackContext();
                    {
                        GuestTurn turn(bridge, -1.0);
                        uint64_t res = 0;
                        std::string why;
                        bridge.callGuest(lock, {mtx}, {}, &res, &why);
                        stage = 1;
                        const auto began = std::chrono::steady_clock::now();
                        bridge.callGuest(wait, {sem, lo, hi}, {}, &answered, &why);
                        waited = std::chrono::duration<double>(
                                     std::chrono::steady_clock::now() - began).count();
                        bridge.callGuest(unlock, {mtx}, {}, &res, &why);
                    }
                    bridge.releaseGuestContext();
                });
                while (stage.load() < 1) usleep(1000);
                usleep(20000);
                const auto asked = std::chrono::steady_clock::now();
                bool got = false;
                double took = 0.0;
                {
                    GuestTurn turn(bridge, 1.0);
                    got = turn.held();
                    took = std::chrono::duration<double>(
                               std::chrono::steady_clock::now() - asked).count();
                    if (got) shim("_dispatch_semaphore_signal", sem, 0);
                }
                a.join();
                printf("  a callback waiting on a semaphore with a mutex held let the "
                       "main thread in: %s; the wait answered %u after %s\n",
                       got && took < 0.5 ? "yes" : "no", (unsigned)(uint32_t)answered,
                       waited < 1.0 ? "less than a second" : "a second or more");
                printf("  (turn after %.0f ms, wait %.0f ms, %llu parks)\n", took * 1000,
                       waited * 1000, (unsigned long long)bridge.callbackParks());
            }
            // A wait of a few milliseconds that runs out says nothing about the
            // holder. A guest's game loop can be the body of a thread of its
            // own and hold the turn for good, offering it every few
            // milliseconds; the idle pump asks for four when an audio buffer
            // is due, and one of those running out was recorded as the tenure
            // waited out -- so every touch after it was declined at once. Here
            // a holder lets go 100 ms after a 4 ms wait has run out, and what
            // is asked is whether a callback's wait after it still waits.
            {
                std::atomic<int> stage{0};
                std::atomic<bool> go{false};
                std::thread holder([&] {
                    armFaultStack();
                    bridge.adoptCallbackContext();
                    {
                        GuestTurn turn(bridge, -1.0);
                        stage = 1;
                        while (!go.load()) usleep(1000);
                    }
                    bridge.releaseGuestContext();
                });
                while (stage.load() < 1) usleep(1000);
                bool brief = false;
                {
                    GuestTurn t(bridge, 0.004);
                    brief = t.held();
                }
                std::thread release([&] {
                    usleep(100000);
                    go = true;
                });
                const auto asked = std::chrono::steady_clock::now();
                bool got = false;
                {
                    GuestTurn t(bridge, kCallbackTurnWait);
                    got = t.held();
                }
                const double took = std::chrono::duration<double>(
                                        std::chrono::steady_clock::now() - asked).count();
                release.join();
                holder.join();
                printf("  after a 4 ms wait ran out (%s), a callback's wait still waited "
                       "for the holder: %s (%.0f ms)\n",
                       brief ? "it did not" : "it did", got ? "yes" : "no", took * 1000);
            }
            // And a tenure that really was waited out ends at the holder's next
            // offer. A caller declined without a wait is not counted as
            // waiting, and a holder lends only to somebody counted -- so once
            // one callback had waited the whole two seconds, a holder whose
            // call never returns heard from nobody again and kept the same
            // tenure, and the shortcut with it, for the rest of the session.
            // The holder here does not offer until the first wait has run out,
            // and then offers as a game loop's slices would.
            {
                std::atomic<int> stage{0};
                std::atomic<bool> offering{false}, done{false};
                std::thread holder([&] {
                    armFaultStack();
                    bridge.adoptCallbackContext();
                    {
                        GuestTurn turn(bridge, -1.0);
                        stage = 1;
                        while (!done.load()) {
                            if (offering.load()) bridge.offerGuestTurn(false);
                            usleep(500);
                        }
                    }
                    bridge.releaseGuestContext();
                });
                while (stage.load() < 1) usleep(1000);
                bool first = false, at_once = false, got = false;
                {
                    GuestTurn t(bridge, kCallbackTurnWait);
                    first = t.held();
                }
                offering = true;
                const auto declined = std::chrono::steady_clock::now();
                {
                    GuestTurn t(bridge, kCallbackTurnWait);
                    at_once = !t.held() &&
                              std::chrono::duration<double>(
                                  std::chrono::steady_clock::now() - declined).count() < 0.1;
                }
                usleep(50000);
                const auto asked = std::chrono::steady_clock::now();
                {
                    GuestTurn t(bridge, kCallbackTurnWait);
                    got = t.held();
                }
                const double took = std::chrono::duration<double>(
                                        std::chrono::steady_clock::now() - asked).count();
                done = true;
                holder.join();
                printf("  a tenure waited out (%s) and then declined at once (%s) was lent "
                       "at the holder's next offer: %s (%.0f ms)\n",
                       first ? "no" : "yes", at_once ? "yes" : "no", got ? "yes" : "no",
                       took * 1000);
            }
            // A holder with a context of its own lends the turn from inside a
            // guest mutex. A game loop that is the body of a thread of its own
            // may take a mutex before it posts a method to the main thread and
            // leave the main thread to release it from inside that method: a
            // signal, not a section, and held for exactly as long as the main
            // thread needs the turn. Every offer was refused as inside a guest
            // mutex, so the method was declined and the mutex never released.
            // The holder here offers as a game loop's slices would; what is
            // asked is whether the main thread gets in, whether the mutex is
            // still the holder's to it while it is in, and whether its unlock
            // is the one that lets the holder's count go.
            {
                const uint32_t lock = loader.trapForSymbol("_pthread_mutex_lock");
                loader.trapForSymbol("_pthread_mutex_trylock");
                loader.trapForSymbol("_pthread_mutex_unlock");
                const uint32_t mtx = next;
                next += 64;
                std::atomic<int> stage{0};
                std::atomic<bool> done{false};
                std::thread holder([&] {
                    armFaultStack();
                    bridge.adoptCallbackContext();
                    {
                        GuestTurn turn(bridge, -1.0);
                        uint64_t res = 0;
                        std::string why;
                        bridge.callGuest(lock, {mtx}, {}, &res, &why);
                        stage = 1;
                        while (!done.load()) {
                            bridge.offerGuestTurn(false);
                            usleep(500);
                        }
                    }
                    bridge.releaseGuestContext();
                });
                while (stage.load() < 1) usleep(1000);
                const auto asked = std::chrono::steady_clock::now();
                bool got = false;
                double took = 0.0;
                uint32_t busy = 0, released = 1, mine = 1;
                {
                    GuestTurn t(bridge, 1.0);
                    got = t.held();
                    took = std::chrono::duration<double>(
                               std::chrono::steady_clock::now() - asked).count();
                    if (got) {
                        busy = shim("_pthread_mutex_trylock", mtx, 0);
                        released = shim("_pthread_mutex_unlock", mtx, 0);
                        mine = shim("_pthread_mutex_trylock", mtx, 0);
                        if (mine == 0) shim("_pthread_mutex_unlock", mtx, 0);
                    }
                }
                done = true;
                holder.join();
                printf("  a holder with a context of its own, inside a guest mutex, let "
                       "the main thread in: %s; its mutex was %s to the main thread, "
                       "which then released it: %s\n",
                       got && took < 0.5 ? "yes" : "no",
                       busy == 16 ? "busy" : got ? "open" : "not asked",
                       got && released == 0 && mine == 0 ? "yes" : "no");
                printf("  (turn after %.0f ms)\n", took * 1000);
            }
            // libobjc names no selector "<null selector>", never NULL: a
            // swizzler names what it found that way whether it found anything.
            {
                loader.trapForSymbol("_sel_getName");
                const uint32_t name = shim("_sel_getName", 0, 0);
                printf("  sel_getName(NULL): %s\n",
                       name ? reinterpret_cast<const char*>(memory.host(name)) : "(NULL)");
            }
            // An instance in the guest window whose isa libobjc wrote itself:
            // a non-pointer isa, whose first four bytes are a class's low half
            // with flags in the low bits. Aspects' instances, moved by
            // object_setClass to a class made at run time, read 0xd1c1265.
            {
                loader.trapForSymbol("_object_getClass");
                const uint32_t raw = bridge.guestCString(std::string(95, 'x').c_str());
                const uint32_t at = (raw + 15) & ~15u;
                id made = objc_constructInstance(objc_getClass("NSObject"), memory.host(at));
                const uint32_t first = memory.read<uint32_t>(at);
                const uint32_t cls = made ? shim("_object_getClass", at, 0) : 0;
                const void* got = cls ? bridge.objectFor(cls) : nullptr;
                printf("  object_getClass of an instance with libobjc's own isa (first word %s): %s\n",
                       (first & 1) ? "odd" : "even",
                       got == (const void*)objc_getClass("NSObject") ? "NSObject"
                       : got ? "another class" : "not a class");
                if (made) objc_destructInstance(made);
            }
            // And one of the guest's own classes, made the way
            // guestAllocWithZone makes every instance of one: its name has to
            // come back through object_getClass and class_getName.
            // Apptimize builds "__ABT_%s" out of exactly that pair, and the
            // odd word named nothing.
            // The first class of the image's own __objc_classlist that the
            // bridge made, whose instances fit the 240 bytes made here, and
            // which no class of the guest's own in its line, itself or a
            // superclass, gives a C++ constructor or destructor -- so nothing
            // of the guest's runs when an instance is made and unmade here.
            // Any image with classes of its own has one.
            std::string guest_name;
            Class guest = nil;
            auto c_string = [&](uint32_t at) -> std::string {
                if (!at || !memory.isMapped(at)) return {};
                const uint32_t end = memory.regionEnd(at);
                const char* p = reinterpret_cast<const char*>(memory.host(at));
                const size_t n = strnlen(p, end > at ? end - at : 0);
                return n < end - at ? std::string(p, n) : std::string();
            };
            // Whether a class of the guest's own in `cls`'s line has a C++
            // constructor or destructor among its own methods. A class of the
            // system's has its own, which run as they run for any instance.
            auto runs_guest_cxx = [&](Class cls) {
                for (Class c = cls; c; c = class_getSuperclass(c)) {
                    if (bridge.classForGuestName(class_getName(c)) != (void*)c) continue;
                    unsigned n = 0;
                    Method* own = class_copyMethodList(c, &n);
                    bool found = false;
                    for (unsigned m = 0; m < n && !found; ++m) {
                        const char* sel = sel_getName(method_getName(own[m]));
                        found = !strcmp(sel, ".cxx_construct") || !strcmp(sel, ".cxx_destruct");
                    }
                    free(own);
                    if (found) return true;
                }
                return false;
            };
            if (const ImageSection* list = img.findSection("__DATA", "__objc_classlist")) {
                for (uint32_t i = 0; i < list->size / 4 && !guest; ++i) {
                    const uint32_t cls = memory.read<uint32_t>(list->addr + i * 4);
                    if (!cls || !memory.isMapped(cls)) continue;
                    const uint32_t ro = memory.read<uint32_t>(cls + 16) & ~3u;
                    if (!ro || !memory.isMapped(ro)) continue;
                    const std::string n = c_string(memory.read<uint32_t>(ro + 16));
                    Class made = n.empty() ? nil : (Class)bridge.classForGuestName(n);
                    if (made && class_getInstanceSize(made) <= 240 && !runs_guest_cxx(made)) {
                        guest = made;
                        guest_name = n;
                    }
                }
            }
            if (guest) {
                loader.trapForSymbol("_class_getName");
                const uint32_t raw = bridge.guestCString(std::string(255, 'x').c_str());
                const uint32_t at = (raw + 15) & ~15u;
                id made = objc_constructInstance(guest, memory.host(at));
                const uint32_t cls = made ? shim("_object_getClass", at, 0) : 0;
                const uint32_t name = cls ? shim("_class_getName", cls, 0) : 0;
                printf("  class_getName(object_getClass(a guest class's instance)): %s (made as %s)\n",
                       name ? reinterpret_cast<const char*>(memory.host(name)) : "(NULL)",
                       guest_name.c_str());
                if (made) objc_destructInstance(made);
            }
            printf("  %llu blocks run\n", (unsigned long long)bridge.queueBlocksRun());
            return 0;
        }

        if (do_sources) {
            // Dispatch sources, which here are timers and nothing else.
            //
            // Everything a source does is invisible from inside the guest --
            // it is a block arriving later, on a queue, at a time nothing in
            // the guest measures -- so the probe submits from outside and
            // counts what actually ran.
            //
            // The counting is the part that had to be arranged rather than
            // observed. A block's invoke is called with the literal in r0, so
            // a literal that is *also* a semaphore handle turns "this block
            // ran" into a post this side can take back: the two handlers get a
            // semaphore each at their own address, and the number of takes
            // afterwards is the number of times each one ran. Exact, unbounded
            // by any log budget, and it tells the event handler from the
            // cancel handler -- which counting drain lines cannot.
            hdr("dispatch sources");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50060000u;
            std::string perr;
            if (!memory.mapRange(scratch, 8192, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 8192);
            const uint32_t stack_top = scratch + 8192 - 128;

            // A trap for a symbol this app may not import. That is not a
            // fixture: it is the same door alcGetProcAddress and dlsym go
            // through, and a trap made this way is indistinguishable from a
            // linked import once it exists. See Loader::trapForSymbol.
            auto trap_for = [&](const char* sym) -> uint32_t {
                for (const auto& imp : loader.imports()) {
                    if (imp.symbol == sym) return imp.trap_addr;
                }
                return loader.trapForSymbol(sym);
            };
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs,
                            std::initializer_list<uint32_t> stack,
                            std::string* refused) -> uint32_t {
                const uint32_t trap = trap_for(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (!trap || idx == UINT32_MAX) {
                    printf("  no trap for %s\n", sym);
                    return 0;
                }
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                uint32_t at = 0;
                for (uint32_t v : stack) memory.write<uint32_t>(stack_top + (at++) * 4, v);
                at = 0;
                for (uint32_t v : regs) probe.cpu().r[at++] = v;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    if (refused) *refused = br.error;
                    else printf("  %s: \033[33m%s\033[0m\n", sym, br.error.c_str());
                    return 0;
                }
                if (refused) refused->clear();
                return probe.cpu().r[0];
            };

            // A block whose invoke posts a semaphore standing at the literal's
            // own address. The isa is left zero on purpose: a literal carrying
            // __NSConcreteStackBlock would be copied onto the guest heap by
            // the handler setter, and the address the copy landed at is not one
            // this can predict -- which would take the semaphore with it.
            const uint32_t post = trap_for("_dispatch_semaphore_signal");
            uint32_t next = scratch + 0x200;
            auto counter = [&]() -> uint32_t {
                const uint32_t at = next;
                next += 32;
                memory.write<uint32_t>(at + 12, post);
                bridge.libc().semaphoreCreateAt(at, 0);
                return at;
            };
            auto taken = [&](uint32_t token) {
                uint32_t n = 0;
                while (bridge.libc().semaphoreTake(token)) ++n;
                return n;
            };
            // Wall time, because a timer's whole content is wall time: pumping
            // N rounds back to back would ask the clock nothing.
            auto pump_for = [&](double seconds) {
                using clock = std::chrono::steady_clock;
                const auto until =
                    clock::now() + std::chrono::duration_cast<clock::duration>(
                                       std::chrono::duration<double>(seconds));
                for (;;) {
                    bridge.pumpThreads(false, true);
                    if (clock::now() >= until) break;
                    usleep(2000);
                }
            };

            const uint32_t timer_type = bridge.boundDataSymbol("__dispatch_source_type_timer");
            const uint32_t vnode_type = bridge.boundDataSymbol("__dispatch_source_type_vnode");
            printf("  timer type %#x, vnode type %#x\n", timer_type, vnode_type);

            // The refusal first, because it is the claim with the sharpest
            // edge: a type this side cannot answer must stop the guest with a
            // name on it rather than hand back a source that never fires.
            std::string why;
            call("_dispatch_source_create", {vnode_type ? vnode_type : 0xdeadbeef, 0, 0, 0},
                 {}, &why);
            printf("  a source that is not a timer: %s\n",
                   why.empty() ? "ANSWERED" : why.c_str());

            memcpy(memory.host(scratch), "probe", 6);
            const uint32_t q = call("_dispatch_queue_create", {scratch, 0}, {}, nullptr);
            const uint32_t src =
                call("_dispatch_source_create", {timer_type, 0, 0, q}, {}, nullptr);
            const uint32_t fired = counter(), cancelled = counter();
            printf("  timer source %#x on queue %#x\n", src, q);
            printf("  event handler %#x, cancel handler %#x\n", fired, cancelled);
            call("_dispatch_source_set_event_handler", {src, fired}, {}, nullptr);
            call("_dispatch_source_set_cancel_handler", {src, cancelled}, {}, nullptr);

            // (source, start, interval, leeway): a pointer and three 64-bit
            // values, so the interval is split across r3 and the first stack
            // word and the leeway sits entirely on the stack.
            //
            // Laid out here the way a guest's own code lays it out -- see the
            // disassembly quoted at the shim -- rather than the way this side
            // would like it to be. That matters: a frame built to match a
            // wrong belief would agree with a shim holding the same wrong
            // belief, and the pair would pass. The values are chosen so that a
            // reader using generic AAPCS instead could not land on this answer
            // by luck: the start, the interval and the leeway are three
            // different numbers, and each would move by one slot.
            constexpr uint64_t kStartNow = 0;      // DISPATCH_TIME_NOW
            constexpr uint64_t kInterval = 30000000ull;   // 30 ms
            constexpr uint64_t kLeeway = 1000000ull;      // 1 ms
            printf("  set_timer start %llu interval %llu leeway %llu\n",
                   (unsigned long long)kStartNow, (unsigned long long)kInterval,
                   (unsigned long long)kLeeway);
            call("_dispatch_source_set_timer",
                 {src, static_cast<uint32_t>(kStartNow),
                  static_cast<uint32_t>(kStartNow >> 32),
                  static_cast<uint32_t>(kInterval)},
                 {static_cast<uint32_t>(kInterval >> 32),
                  static_cast<uint32_t>(kLeeway),
                  static_cast<uint32_t>(kLeeway >> 32)},
                 nullptr);

            // A source is born suspended, so nothing may fire until the guest
            // resumes it -- however long the pump is given.
            pump_for(0.15);
            printf("  before resume: %u firings\n", taken(fired));

            call("_dispatch_resume", {src}, {}, nullptr);
            pump_for(0.30);
            const uint32_t after_resume = taken(fired);
            printf("  after resume: %u firings in 0.30 s\n", after_resume);

            call("_dispatch_source_cancel", {src}, {}, nullptr);
            pump_for(0.15);
            const uint32_t after_cancel = taken(fired);
            printf("  after cancel: %u firings, cancel handler ran %u times\n",
                   after_cancel, taken(cancelled));

            // A descriptor's read source, which is how GCDAsyncSocket waits on
            // its socket: it fires once there is something to read, delivers
            // how much, and goes quiet once the bytes are taken.
            {
                // Bound the way binding binds it, at a word of the scratch
                // page, where the image this runs against imports none.
                uint32_t read_type = bridge.boundDataSymbol("__dispatch_source_type_read");
                if (!read_type) {
                    read_type = scratch + 0x1F0;
                    bridge.noteDispatchVariable("__dispatch_source_type_read", read_type);
                }
                int fds[2] = {-1, -1};
                if (read_type && pipe(fds) == 0) {
                    const uint32_t rs = call("_dispatch_source_create",
                                             {read_type, static_cast<uint32_t>(fds[0]), 0, q},
                                             {}, nullptr);
                    const uint32_t readable = counter();
                    call("_dispatch_source_set_event_handler", {rs, readable}, {}, nullptr);
                    call("_dispatch_resume", {rs}, {}, nullptr);
                    pump_for(0.05);
                    const uint32_t idle = taken(readable);
                    (void)!write(fds[1], "socket", 6);
                    pump_for(0.05);
                    const uint32_t ready = taken(readable);
                    const uint32_t got = call("_dispatch_source_get_data", {rs}, {}, nullptr);
                    char drain[16];
                    (void)!read(fds[0], drain, sizeof drain);
                    pump_for(0.05);
                    printf("  read source: %u firings idle, %s once written with %u "
                           "bytes waiting, %u once read\n",
                           idle, ready ? "fires" : "silent", got, taken(readable));
                    call("_dispatch_source_cancel", {rs}, {}, nullptr);
                    close(fds[1]);
                } else {
                    printf("  read source: no type bound\n");
                }
            }

            // dispatch_apply, which must have done all of the work before it
            // returns rather than queued any of it.
            const uint32_t applied = counter();
            const uint64_t queued_before = bridge.queueBlocksRun();
            call("_dispatch_apply", {5, q, applied}, {}, nullptr);
            printf("  apply ran the block %u times, %llu of them through the FIFO\n",
                   taken(applied),
                   (unsigned long long)(bridge.queueBlocksRun() - queued_before));

            // The labels, which is what five apps read a queue for: the idiom
            // of this era compares one against a name to decide which queue it
            // is on.
            auto label = [&](const char* what, uint32_t token) {
                const uint32_t at = call("_dispatch_queue_get_label", {token}, {}, nullptr);
                std::string s;
                for (uint32_t i = 0; at && i < 128; ++i) {
                    const char c = static_cast<char>(memory.read<uint8_t>(at + i));
                    if (!c) break;
                    s.push_back(c);
                }
                printf("  label of %s: \"%s\"\n", what, s.c_str());
            };
            label("the main queue", bridge.boundDataSymbol("__dispatch_main_q"));
            label("a created queue", q);
            label("the current queue", 0);

            // set_specific and get_specific, which is how an app of this era
            // asks whether it is on its own queue. The dangerous answer is the
            // positive one given off the queue: a guest told yes wherever it
            // stands will take a lock it already holds, or skip one it does
            // not.
            constexpr uint32_t kKey = 0x51ec1f1c, kValue = 0x0dd0dd0d;
            printf("  specific before it is set: 0x%x\n",
                   call("_dispatch_get_specific", {kKey}, {}, nullptr));
            call("_dispatch_queue_set_specific", {q, kKey, kValue, 0}, {}, nullptr);
            printf("  specific off the queue: 0x%x\n",
                   call("_dispatch_get_specific", {kKey}, {}, nullptr));
            return 0;
        }

// Part of core/host/m32run.cpp: main's probe --kvcscalars.
        if (do_kvcscalars) {
            hdr("a guest's scalar ivar, set and read by key");
            // A framework -- or the guest, through one -- sends
            // -setValue:forKey: for a key the class has no accessor for and
            // an ivar of: a float a behaviour's attribute is kept in, a BOOL.
            // A device's key-value coding finds the ivar (_key, _isKey, key,
            // isKey, where +accessInstanceVariablesDirectly says yes) and
            // writes -floatValue or -boolValue of what it was given, at the
            // ivar's own width. Here the ivar is registered as an opaque blob
            // of the guest's size, so Foundation finds no type it can set and
            // calls the key undefined; the answer is the bridge's own.
            //
            // A class as an image holds one, with an ivar of each scalar
            // type, laid out one after another with a sentinel between and
            // after them. Each is set by key from this side with a number of
            // its type, the guest's bytes are read where the guest's own
            // code reads them -- its instance plus the offset its global
            // holds -- and the key is read back. Then the structs, which are
            // set from an NSValue and read as one; and the answers that must
            // stay as they were: nil, a key with no ivar, a union, an object,
            // and a class that says its ivars are not to be reached.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0E40000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t stack_top = scratch + span - 256;
            const uint32_t back = scratch + 0x7000;
            uint32_t text_at = scratch + 0x400;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (idx == UINT32_MAX) return 0;
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                uint32_t at = 0;
                for (uint32_t v : regs) {
                    if (at < 4) probe.cpu().r[at] = v;
                    else memory.write<uint32_t>(stack_top + 4 * (at - 4), v);
                    ++at;
                }
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : 0;
            };
            auto num = [&](const char* what, bool v) {
                printf("  %-58s %d\n", what, v ? 1 : 0);
            };

            struct ProbeIvar {
                const char* name;
                const char* type;
                uint32_t size;
                uint32_t cell = 0;   // the guest's offset global
            };
            uint32_t rec_at = scratch + 0x1000;
            auto record = [&](uint32_t bytes) {
                const uint32_t at = rec_at;
                rec_at += (bytes + 7) & ~7u;
                return at;
            };
            const uint32_t root = bridge.handleFor((void*)objc_getClass("NSObject"));
            const uint32_t root_meta =
                bridge.handleFor((void*)object_getClass((id)objc_getClass("NSObject")));
            auto image_class = [&](const char* name, std::vector<ProbeIvar>& list) {
                const uint32_t name_at = text(name);
                const uint32_t cls = record(128), meta = record(128);
                const uint32_t ro = record(40), mro = record(40);
                const uint32_t count = static_cast<uint32_t>(list.size());
                const uint32_t ivars = record(8 + 20 * count);
                memory.write<uint32_t>(ivars, 20);
                memory.write<uint32_t>(ivars + 4, count);
                uint32_t at = 4;
                for (uint32_t i = 0; i < count; ++i) {
                    ProbeIvar& v = list[i];
                    const uint32_t align = v.size < 4 ? v.size : 4;
                    at = (at + align - 1) & ~(align - 1);
                    v.cell = record(4);
                    memory.write<uint32_t>(v.cell, at);
                    memory.write<uint32_t>(ivars + 8 + 20 * i, v.cell);
                    memory.write<uint32_t>(ivars + 12 + 20 * i, text(v.name));
                    memory.write<uint32_t>(ivars + 16 + 20 * i, text(v.type));
                    memory.write<uint32_t>(ivars + 20 + 20 * i, align == 4 ? 2 : align == 2 ? 1 : 0);
                    memory.write<uint32_t>(ivars + 24 + 20 * i, v.size);
                    at += v.size;
                }
                at = (at + 3) & ~3u;
                memory.write<uint32_t>(cls, meta);
                memory.write<uint32_t>(cls + 4, root);
                memory.write<uint32_t>(cls + 16, ro);
                memory.write<uint32_t>(meta, root_meta);
                memory.write<uint32_t>(meta + 4, root_meta);
                memory.write<uint32_t>(meta + 16, mro);
                memory.write<uint32_t>(ro + 4, 4);    // instanceStart
                memory.write<uint32_t>(ro + 8, at);   // instanceSize
                memory.write<uint32_t>(ro + 16, name_at);
                memory.write<uint32_t>(ro + 28, ivars);
                memory.write<uint32_t>(mro, 1);       // RO_META
                memory.write<uint32_t>(mro + 4, 20);
                memory.write<uint32_t>(mro + 8, 20);
                memory.write<uint32_t>(mro + 16, name_at);
                call("_objc_readClassPair", {cls});
                return cls;
            };
            auto instance = [&](uint32_t cls) -> uint32_t {
                uint32_t made = call("_objc_msgSend", {cls, bridge.guestSelector("alloc")});
                if (made) made = call("_objc_msgSend", {made, bridge.guestSelector("init")});
                return made && memory.isMapped(made) ? made : 0;
            };

            std::vector<ProbeIvar> ivars = {
                {"_growth", "f", 4},      {"guard0", "I", 4},
                {"_isLooping", "c", 1},   {"guard1", "C", 1},
                {"loopingMode", "B", 1},  {"isHidden", "c", 1},
                {"_small", "s", 2},       {"_usmall", "S", 2},
                {"_byte", "C", 1},        {"guard2", "C", 1},
                {"_count", "i", 4},       {"_ucount", "I", 4},
                {"_long", "l", 4},        {"_ulong", "L", 4},
                {"guard3", "I", 4},
                {"_wide", "q", 8},        {"_uwide", "Q", 8},
                {"_real", "d", 8},        {"guard4", "I", 4},
                {"_point", "{CGPoint=\"x\"f\"y\"f}", 8},
                {"_range", "{_NSRange=\"location\"I\"length\"I}", 8},
                {"mixed", "{Mixed=\"wide\"q\"long\"l\"flag\"c}", 16},
                {"_either", "(Either=\"f\"f\"i\"i)", 4},
                {"_outlet", "@", 4},      {"guard5", "I", 4},
            };
            const uint32_t cls = image_class("Ios32KvcScalars", ivars);
            Class host = cls ? (Class)bridge.objectFor(cls) : nullptr;
            const uint32_t obj = host ? instance(cls) : 0;
            if (!obj) {
                printf("  the class or its instance could not be made\n");
                return 1;
            }
            void* const object = memory.host(obj);
            auto at = [&](const char* name) -> uint32_t {
                for (const ProbeIvar& v : ivars)
                    if (!strcmp(v.name, name)) return obj + memory.read<uint32_t>(v.cell);
                return 0;
            };
            // The sentinels, written as the guest's code would write them.
            const char* const guards[] = {"guard0", "guard3", "guard4", "guard5"};
            for (const char* g : guards) memory.write<uint32_t>(at(g), 0x5A5A5A5Au);
            memory.write<uint8_t>(at("guard1"), 0x5A);
            memory.write<uint8_t>(at("guard2"), 0x5A);
            auto guards_hold = [&] {
                for (const char* g : guards)
                    if (memory.read<uint32_t>(at(g)) != 0x5A5A5A5Au) return false;
                return memory.read<uint8_t>(at("guard1")) == 0x5A &&
                       memory.read<uint8_t>(at("guard2")) == 0x5A;
            };

            // One key: set with a number of the ivar's type, the guest's
            // bytes, and the value read back by key.
            struct Ask {
                const char* key;
                const char* ivar;
                char type;
                double value;
                uint32_t size;
                uint64_t bits;
            };
            const float growth = 2.5f;
            uint32_t growth_bits;
            memcpy(&growth_bits, &growth, 4);
            const double real = 0.1;
            uint64_t real_bits;
            memcpy(&real_bits, &real, 8);
            const Ask asks[] = {
                {"growth", "_growth", 'f', 2.5, 4, growth_bits},
                {"looping", "_isLooping", 'c', 1, 1, 1},
                {"loopingMode", "loopingMode", 'B', 1, 1, 1},
                {"hidden", "isHidden", 'c', 1, 1, 1},
                {"small", "_small", 's', -12345, 2, 0xCFC7u},
                {"usmall", "_usmall", 'S', 54321, 2, 54321u},
                {"byte", "_byte", 'C', 200, 1, 200u},
                {"count", "_count", 'i', -100000, 4, 0xFFFE7960u},
                {"ucount", "_ucount", 'I', 4000000000.0, 4, 4000000000u},
                {"long", "_long", 'l', -7, 4, 0xFFFFFFF9u},
                {"ulong", "_ulong", 'L', 4000000001.0, 4, 4000000001u},
                {"wide", "_wide", 'q', -5000000000000.0, 8,
                 static_cast<uint64_t>(-5000000000000ll)},
                {"uwide", "_uwide", 'Q', 9223372036854775808.0, 8, 0x8000000000000000ull},
                {"real", "_real", 'd', 0.1, 8, real_bits},
            };
            uint32_t set = 0, stored = 0, read = 0;
            const uint32_t count = sizeof asks / sizeof asks[0];
            for (const Ask& a : asks) {
                const bool ok = ios32KvcProbeSet(object, a.key, a.type, a.value, nullptr);
                if (ok) ++set;
                uint64_t bits = 0;
                memcpy(&bits, memory.host(at(a.ivar)), a.size);
                if (bits == a.bits) ++stored;
                double back_value = 0;
                char back_type = 0;
                const bool got = ios32KvcProbeGet(object, a.key, &back_value, &back_type);
                if (got && back_value == (a.type == 'f' ? 2.5 : a.value)) ++read;
                if (!ok || bits != a.bits || !got)
                    printf("  %s (%c): set %d %s, bytes %#llx (want %#llx), read %d %g\n", a.key,
                           a.type, ok, ios32KvcProbeRaised(), (unsigned long long)bits,
                           (unsigned long long)a.bits, got, back_value);
            }
            printf("  %u keys\n", count);
            num("every key is set without a raise (1)", set == count);
            num("...into the guest's bytes at the guest's width (1)", stored == count);
            num("...and read back by key (1)", read == count);
            num("nothing beside an ivar was written (1)", guards_hold());
            {
                double v = 0;
                char t = 0;
                const bool got = ios32KvcProbeGet(object, "growth", &v, &t);
                num("a float ivar reads as a float (1)", got && t == 'f');
                num("a BOOL ivar under _isKey reads as its byte (1)",
                    ios32KvcProbeGet(object, "looping", &v, &t) && v == 1 && t == 'c');
            }
            // A string, which a device asks -floatValue of.
            {
                const bool ok = ios32KvcProbeSet(object, "growth", 0, 0, "3.25");
                float f = 0;
                memcpy(&f, memory.host(at("_growth")), 4);
                num("a string is asked its -floatValue (1)", ok && f == 3.25f);
            }
            // nil for a scalar is -setNilValueForKey:, which raises.
            {
                const bool ok = ios32KvcProbeSet(object, "growth", 0, 0, nullptr);
                float f = 0;
                memcpy(&f, memory.host(at("_growth")), 4);
                num("nil raises NSInvalidArgumentException (1)",
                    !ok && !strcmp(ios32KvcProbeRaised(), "NSInvalidArgumentException"));
                num("...and leaves the ivar as it was (1)", f == 3.25f);
            }
            num("a key with no ivar is still undefined (1)",
                !ios32KvcProbeSet(object, "nothing", 'i', 1, nullptr) &&
                    !strcmp(ios32KvcProbeRaised(), "NSUnknownKeyException"));
            // The structs. The frameworks' own are twice as wide on this
            // side; one of the guest's own is what its letters say.
            {
                char type[64] = {};
                const double point[2] = {1.5, -2};
                const float narrow[2] = {1.5f, -2};
                double point_back[2] = {};
                const bool ok = ios32KvcProbeSetValue(object, "point", point, "{CGPoint=dd}");
                num("a CGPoint is set by key, as the guest's two floats (1)",
                    ok && !memcmp(memory.host(at("_point")), narrow, 8));
                num("...and read back as this side's (1)",
                    ios32KvcProbeGetValue(object, "point", point_back, 16, type) &&
                        !memcmp(point, point_back, 16) && !strcmp(type, "{CGPoint=dd}"));
                const uint64_t range[2] = {3, 0x7FFFFFFFFFFFFFFFull};
                uint64_t range_back[2] = {};
                num("a range is two words, NSNotFound the guest's (1)",
                    ios32KvcProbeSetValue(object, "range", range, "{_NSRange=QQ}") &&
                        memory.read<uint32_t>(at("_range")) == 3 &&
                        memory.read<uint32_t>(at("_range") + 4) == 0x7FFFFFFFu &&
                        ios32KvcProbeGetValue(object, "range", range_back, 16, type) &&
                        range_back[0] == 3 && !strcmp(type, "{_NSRange=QQ}"));
                struct { int64_t wide; int32_t l; char flag; } mixed = {-5000000000ll, -7, 1}, mixed_back = {};
                num("a struct of the guest's own, a long long and a long in it (1)",
                    ios32KvcProbeSetValue(object, "mixed", &mixed, "{Mixed=qlc}") &&
                        !memcmp(memory.host(at("mixed")), &mixed, 13) &&
                        ios32KvcProbeGetValue(object, "mixed", &mixed_back, 16, type) &&
                        mixed_back.wide == mixed.wide && mixed_back.l == -7 && mixed_back.flag == 1);
                num("nil for a struct raises too, and leaves it (1)",
                    !ios32KvcProbeSet(object, "point", 0, 0, nullptr) &&
                        !strcmp(ios32KvcProbeRaised(), "NSInvalidArgumentException") &&
                        !memcmp(memory.host(at("_point")), narrow, 8));
                num("a union is still undefined (1)",
                    !ios32KvcProbeSet(object, "either", 'i', 1, nullptr) &&
                        !strcmp(ios32KvcProbeRaised(), "NSUnknownKeyException"));
            }
            // The values a guest makes itself, under its own @encode.
            {
                const uint32_t value_class = bridge.handleFor((void*)objc_getClass("NSValue"));
                const uint32_t in = record(16), out = record(24);
                auto made = [&](const char* type) {
                    return call("_objc_msgSend", {value_class, bridge.guestSelector("value:withObjCType:"),
                                                  in, text(type)});
                };
                auto back_is_same = [&](uint32_t value, uint32_t size) {
                    memset(memory.host(out), 0x5A, 24);
                    call("_objc_msgSend", {value, bridge.guestSelector("getValue:"), out});
                    return !memcmp(memory.host(out), memory.host(in), size) &&
                           memory.read<uint8_t>(out + size) == 0x5A;
                };
                const float narrow[2] = {3.5f, 4};
                memcpy(memory.host(in), narrow, 8);
                uint32_t value = made("{CGPoint=ff}");
                double point[2] = {};
                if (value) ios32KvcProbePoint(bridge.objectFor(value), point);
                num("a guest's value of a CGPoint is a point to a framework (1)",
                    point[0] == 3.5 && point[1] == 4);
                num("...and gives the guest its eight bytes back (1)", value && back_is_same(value, 8));
                const int32_t longs[2] = {-7, 9};
                memcpy(memory.host(in), longs, 8);
                value = made("{Pair=ll}");
                num("a value of two longs keeps both (1)", value && back_is_same(value, 8));
                const int64_t wide[2] = {-5000000000ll, 5000000000ll};
                memcpy(memory.host(in), wide, 16);
                value = made("{Pair=qq}");
                num("a value of two long longs keeps both (1)", value && back_is_same(value, 16));
            }
            {
                const bool ok = ios32KvcProbeSet(object, "outlet", 0, 0, "an object");
                const uint32_t word = memory.read<uint32_t>(at("_outlet"));
                void* held = word ? bridge.objectFor(word) : nullptr;
                num("an object ivar still takes a handle (1)",
                    ok && held && CFGetTypeID((CFTypeRef)held) == CFStringGetTypeID());
            }
            num("...and the sentinels are still whole (1)", guards_hold());

            // A class that answers NO to +accessInstanceVariablesDirectly:
            // `mov r0, #0; bx lr`, put on its metaclass as a guest's own
            // class method is.
            {
                std::vector<ProbeIvar> closed_ivars = {{"_growth", "f", 4}, {"_outlet", "@", 4}};
                const uint32_t closed = image_class("Ios32KvcClosed", closed_ivars);
                Class closed_host = closed ? (Class)bridge.objectFor(closed) : nullptr;
                const uint32_t no_fn = scratch + 0x100;
                memory.write<uint32_t>(no_fn, 0xe3a00000u);
                memory.write<uint32_t>(no_fn + 4, 0xe12fff1eu);
                noteCodeCopiedOutOfAnImage(no_fn, 8);
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                const bool ran = probe.callPointer(no_fn, {0}, 1000) == StopReason::Returned;
                bool refused = false, untouched = false;
                if (closed_host && ran) {
                    call("_class_addMethod",
                         {bridge.handleFor((void*)object_getClass((id)closed_host)),
                          bridge.guestSelector("accessInstanceVariablesDirectly"), no_fn,
                          text("c8@0:4")});
                    const uint32_t made = instance(closed);
                    if (made) {
                        refused = !ios32KvcProbeSet(memory.host(made), "growth", 'f', 2.5, nullptr) &&
                                  !strcmp(ios32KvcProbeRaised(), "NSUnknownKeyException");
                        untouched = memory.read<uint32_t>(
                                        made + memory.read<uint32_t>(closed_ivars[0].cell)) == 0;
                    }
                }
                num("a class that says no to direct access is not reached (1)",
                    refused && untouched);
            }
            return 0;
        }

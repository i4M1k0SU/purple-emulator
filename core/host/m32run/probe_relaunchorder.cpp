// Part of core/host/m32run.cpp: main's probe --relaunchorder.
        if (do_relaunchorder) {
            hdr("a class listed before the one it descends from, launched twice");
            // An app's classes are made in the order its class list has them,
            // which is not the order of descent: a class can be listed before
            // the class it descends from. On a first launch that does not
            // show, because making a class makes the one above it first. A
            // second launch in the same process is handed the class the first
            // one made, and a kept class skipped that walk -- so the class
            // above was not yet this session's when the one below was looked
            // at, and every question of the form "does a guest class above
            // answer for itself" was answered no.
            //
            // Two class_ts are written here: one below, listed first, whose
            // superclass field is the other's address, and one above with a
            // single method under a framework class. They are at the top of
            // the libraries' range, under everything made at run time, where
            // an address names the same class on every launch; see
            // pastEveryImage.
            // This bridge makes them in list order, as the first launch; a
            // second bridge over the same memory, which shares the first's
            // classes as a relaunch of one app does, makes them again.
            //
            // IOS32_REUSED_SUPER_FIRST=0 is the order as it was.
            constexpr uint32_t kPage = 0x1F000000u, kSpan = 0x4000u;
            {
                std::string perr;
                if (!memory.mapRange(kPage, kSpan, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(kPage), 0, kSpan);
            }
            auto text = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            auto say = [](const char* what, bool yes) {
                printf("  %-27s  %s\n", what, yes ? "yes" : "no");
            };
            // class_t: isa, superclass, cache, vtable, data. class_ro_t:
            // flags, instanceStart, instanceSize, ivarLayout, name, methods,
            // protocols, ivars, weakIvarLayout, properties.
            auto class_at = [&](uint32_t at, const char* name, uint32_t super,
                                uint32_t methods) {
                const uint32_t ro = at + 0x40;
                memory.write<uint32_t>(at + 4, super);
                memory.write<uint32_t>(at + 16, ro);
                memory.write<uint32_t>(ro + 4, 4);
                memory.write<uint32_t>(ro + 8, 4);
                memory.write<uint32_t>(ro + 16, text(at + 0x80, name));
                memory.write<uint32_t>(ro + 20, methods);
                return at;
            };
            const uint32_t above_at = kPage + 0x1000, below_at = kPage + 0x2000;
            // One method on the class above: a `bx lr` under a name nothing
            // else has.
            const uint32_t body = kPage + 0x3000, list = kPage + 0x3100;
            memory.write<uint32_t>(body, 0xE12FFF1Eu);
            memory.write<uint32_t>(list, 12);
            memory.write<uint32_t>(list + 4, 1);
            memory.write<uint32_t>(list + 8, text(kPage + 0x3200, "ios32RelaunchOrderProbe"));
            memory.write<uint32_t>(list + 12, text(kPage + 0x3240, "v8@0:4"));
            memory.write<uint32_t>(list + 16, body);
            class_at(above_at, "Ios32RelaunchOrderAbove",
                     bridge.handleFor((void*)objc_getClass("NSObject")), list);
            class_at(below_at, "Ios32RelaunchOrderBelow", above_at, 0);

            // Whether `b` has the class above as one of this session's, asked
            // through the class below, which is all a walk up has to go on.
            auto above_is_the_sessions = [](ObjCBridge& b, void* below) {
                Class up = below ? class_getSuperclass((Class)below) : nullptr;
                return up && b.isSynthesisedClass((const void*)up);
            };

            void* first_below = bridge.materialiseForProbe(below_at, img);
            say("first: the class is made", first_below != nullptr);
            say("first: the one above too", above_is_the_sessions(bridge, first_below));
            void* first_above = bridge.materialiseForProbe(above_at, img);
            say("first: above is its super",
                first_below && first_above == (void*)class_getSuperclass((Class)first_below));
            {
                ObjCBridge second(memory, loader);
                void* below = second.materialiseForProbe(below_at, img);
                say("second: the class is kept", below && below == first_below);
                say("second: the one above too", above_is_the_sessions(second, below));
                void* above = second.materialiseForProbe(above_at, img);
                say("second: above is kept", above && above == first_above);
                say("second: above, in its turn", above_is_the_sessions(second, below));
                say("second: still its super",
                    below && above == (void*)class_getSuperclass((Class)below));
                Method m = above ? class_getInstanceMethod(
                                       (Class)above, sel_registerName("ios32RelaunchOrderProbe"))
                                 : nullptr;
                say("second: its method is there", m != nullptr);
            }
            return 0;
        }

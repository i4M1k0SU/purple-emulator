// Part of core/host/m32run.cpp: main's probe --sendwalks.
        if (do_sendwalks) {
            hdr("what a send from guest code to a guest's own method reads on the way");
            // A send the guest makes to one of its own methods is answered by
            // branching to the method: nothing is converted. Which method is
            // asked twice over -- of the guest's method lists, read out of
            // guest memory name by name, and of what the bridge recorded as
            // each class was registered -- and the lists' answer is taken
            // only where the bridge has no record of the selector anywhere up
            // the receiver's classes. So the lists need reading only there.
            //
            // Classes laid out as an image holds them, with methods on the
            // class and on its metaclass, and one more under the first with
            // none of its own. Each is sent what guest code sends -- the
            // _objc_msgSend trap, with the guest's registers -- a thousand
            // times, and the walks of the method lists and the names read out
            // of them are counted across the thousand. Then the two receivers
            // whose answer does come from the lists: a class whose list holds
            // a method the bridge was never told of, and an object of a class
            // the bridge never made at all.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0FC0000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            const uint32_t stack_top = scratch + span - 256;
            const uint32_t back = scratch + 0x7000;  // where the guest would go on

            // The methods, in ARM, each `bx lr`: where the send arrives is
            // the whole of what is asked.
            const uint32_t code = scratch;
            for (uint32_t f = 0; f < 8; ++f) memory.write<uint32_t>(code + f * 16, 0xe12fff1eu);
            noteCodeCopiedOutOfAnImage(code, 0x100);

            uint32_t text_at = scratch + 0x400;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            auto trap_index = [&](const char* sym) {
                uint32_t trap = 0;
                for (const auto& imp : loader.imports()) {
                    if (imp.symbol == sym) trap = imp.trap_addr;
                }
                if (!trap) trap = loader.trapForSymbol(sym);
                return trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
            };
            const uint32_t send_idx = trap_index("_objc_msgSend");
            const uint32_t read_idx = trap_index("_objc_readClassPair");
            if (send_idx == UINT32_MAX || read_idx == UINT32_MAX) {
                printf("  no trap for objc_msgSend or objc_readClassPair\n");
                return 1;
            }
            // One call of a trap with the guest's registers. Where the guest
            // goes on from: the method's address for a send that was branched
            // to one, `back` for a send answered here.
            auto trap_call = [&](uint32_t idx, uint32_t r0, uint32_t r1, uint32_t* answer) {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                probe.cpu().r[0] = r0;
                probe.cpu().r[1] = r1;
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                const BridgeResult br = bridge.dispatch(probe, idx);
                if (answer) *answer = br.handled ? probe.cpu().r[0] : 0;
                return br.handled ? probe.cpu().pc() : UINT32_MAX;
            };

            struct Method3 { const char* name; uint32_t imp; };
            uint32_t rec_at = scratch + 0x1000;
            auto record = [&](uint32_t bytes) {
                const uint32_t at = rec_at;
                rec_at += (bytes + 7) & ~7u;
                return at;
            };
            auto method_list = [&](std::initializer_list<Method3> methods) -> uint32_t {
                if (!methods.size()) return 0;
                const uint32_t list = record(8 + 12 * static_cast<uint32_t>(methods.size()));
                memory.write<uint32_t>(list, 12);
                memory.write<uint32_t>(list + 4, static_cast<uint32_t>(methods.size()));
                uint32_t i = 0;
                for (const Method3& m : methods) {
                    memory.write<uint32_t>(list + 8 + i * 12, text(m.name));
                    memory.write<uint32_t>(list + 12 + i * 12, text("@8@0:4"));
                    memory.write<uint32_t>(list + 16 + i * 12, m.imp);
                    ++i;
                }
                return list;
            };
            const uint32_t root = bridge.handleFor((void*)objc_getClass("NSObject"));
            const uint32_t root_meta =
                bridge.handleFor((void*)object_getClass((id)objc_getClass("NSObject")));
            // A class as an image holds one; see --guestbytes. `name` null
            // for a record the bridge is not handed and could not name.
            auto lay_out = [&](const char* name, uint32_t super, uint32_t super_meta,
                               uint32_t list, uint32_t meta_list) {
                const uint32_t name_at = name ? text(name) : 0;
                const uint32_t cls = record(128), meta = record(128);
                const uint32_t ro = record(40), mro = record(40);
                memory.write<uint32_t>(cls, meta);
                memory.write<uint32_t>(cls + 4, super);
                memory.write<uint32_t>(cls + 16, ro);
                memory.write<uint32_t>(meta, root_meta);
                memory.write<uint32_t>(meta + 4, super_meta);
                memory.write<uint32_t>(meta + 16, mro);
                memory.write<uint32_t>(ro + 4, 4);   // instanceStart
                memory.write<uint32_t>(ro + 8, 4);   // instanceSize
                memory.write<uint32_t>(ro + 16, name_at);
                memory.write<uint32_t>(ro + 20, list);
                memory.write<uint32_t>(mro, 1);      // RO_META
                memory.write<uint32_t>(mro + 4, 20);
                memory.write<uint32_t>(mro + 8, 20);
                memory.write<uint32_t>(mro + 16, name_at);
                memory.write<uint32_t>(mro + 20, meta_list);
                if (name) trap_call(read_idx, cls, 0, nullptr);
                return cls;
            };
            // Six methods ahead of the one sent on each list, as a class has
            // others: the walk compares every name before the one it wants.
            const uint32_t own_fn = code + 0x00, class_fn = code + 0x10, late_fn = code + 0x20,
                           stray_fn = code + 0x30, other_fn = code + 0x40;
            const uint32_t base = lay_out(
                "Ios32SendWalksBase", root, root_meta,
                method_list({{"probeFirst", other_fn}, {"probeSecond", other_fn},
                             {"probeThird", other_fn}, {"probeFourth", other_fn},
                             {"probeFifth", other_fn}, {"probeSixth", other_fn},
                             {"probeOwn", own_fn}}),
                method_list({{"probeFirst", other_fn}, {"probeSecond", other_fn},
                             {"probeThird", other_fn}, {"probeFourth", other_fn},
                             {"probeFifth", other_fn}, {"probeSixth", other_fn},
                             {"probeOfTheClass", class_fn}}));
            const uint32_t sub =
                lay_out("Ios32SendWalksSub", base, memory.read<uint32_t>(base), 0, 0);
            Class base_host = (Class)bridge.objectFor(base);
            Class sub_host = (Class)bridge.objectFor(sub);
            auto num = [](const char* what, uint64_t v) {
                printf("  %-64s %llu\n", what, static_cast<unsigned long long>(v));
            };
            if (!base_host || !sub_host) {
                printf("  the classes could not be made\n");
                return 1;
            }
            auto instance = [&](uint32_t cls) -> uint32_t {
                uint32_t made = 0;
                trap_call(send_idx, cls, bridge.guestSelector("alloc"), &made);
                if (made) trap_call(send_idx, made, bridge.guestSelector("init"), &made);
                return made && memory.isMapped(made) ? made : 0;
            };
            const uint32_t of_base = instance(base), of_sub = instance(sub);
            if (!of_base || !of_sub) {
                printf("  the instances could not be made\n");
                return 1;
            }

            const uint32_t kSends = 1000;
            // `count` sends, and how many arrived at `fn`; the walks and the
            // names read while they were made.
            struct Tally { uint64_t arrived, walks, names; };
            auto sends = [&](uint32_t receiver, const char* sel, uint32_t fn, uint32_t count) {
                const uint32_t sel_word = bridge.guestSelector(sel);
                Tally t{0, ObjCBridge::methodListWalks(), ObjCBridge::methodListNamesRead()};
                for (uint32_t i = 0; i < count; ++i) {
                    if (trap_call(send_idx, receiver, sel_word, nullptr) == fn) ++t.arrived;
                }
                t.walks = ObjCBridge::methodListWalks() - t.walks;
                t.names = ObjCBridge::methodListNamesRead() - t.names;
                return t;
            };
            auto tell = [&](const char* what, const Tally& t) {
                printf(" %s\n", what);
                num("arrived at the method (1000)", t.arrived);
                num("...the method lists walked", t.walks);
                num("...the names read out of them", t.names);
            };
            tell("an instance, a method of its class (1000 sends)",
                 sends(of_base, "probeOwn", own_fn, kSends));
            tell("an instance of the subclass, the method it inherits (1000 sends)",
                 sends(of_sub, "probeOwn", own_fn, kSends));
            tell("the class, a method of its metaclass (1000 sends)",
                 sends(base, "probeOfTheClass", class_fn, kSends));
            tell("the subclass, the class method it inherits (1000 sends)",
                 sends(sub, "probeOfTheClass", class_fn, kSends));

            // A method the metaclass's list holds and the bridge was never
            // told of: the list is another now, as a class whose methods the
            // registration could not read has them still where a 32-bit
            // runtime looks. The lists are what answers.
            {
                const uint32_t meta = memory.read<uint32_t>(base);
                const uint32_t mro = memory.read<uint32_t>(meta + 16);
                memory.write<uint32_t>(mro + 20,
                                    method_list({{"probeFirst", other_fn},
                                                 {"probeOfTheClass", class_fn},
                                                 {"probeToldToNobody", late_fn}}));
            }
            tell("the class, a method only its list holds (1000 sends)",
                 sends(base, "probeToldToNobody", late_fn, kSends));
            tell("...and the method the bridge does know, after it (1000 sends)",
                 sends(base, "probeOfTheClass", class_fn, kSends));

            // An object of a class the bridge never made: the record has no
            // name to make one by. The first word is the guest's class_t, as
            // a Swift runtime's own allocation leaves it.
            {
                const uint32_t stray = lay_out(
                    nullptr, 0, 0, method_list({{"probeFirst", other_fn},
                                                {"probeOfAStranger", stray_fn}}), 0);
                const uint32_t object = record(32);
                memory.write<uint32_t>(object, stray);
                memory.write<uint32_t>(object + 4, 0x00000002u);
                tell("an object whose class was never made, its method (1000 sends)",
                     sends(object, "probeOfAStranger", stray_fn, kSends));
            }

            // What the kernel is asked on the way. The class of a receiver
            // outside the guest's window is read through vm_read_overwrite,
            // the read that cannot fault, and a class is outside it: the
            // receiver of every class method and every +alloc. A class the
            // runtime has registered is its own record and is read where it
            // stands, so the kernel is asked nothing; an instance on the
            // host's heap is still asked for (see --plainstruct). A few sends
            // first, which fill what a first send fills.
            {
                auto reads = [&](const char* what, uint32_t receiver, const char* sel,
                                 uint32_t lands, uint32_t answers) {
                    const uint32_t sel_word = bridge.guestSelector(sel);
                    for (uint32_t i = 0; i < 16; ++i)
                        trap_call(send_idx, receiver, sel_word, nullptr);
                    uint64_t arrived = 0;
                    const uint64_t before = ObjCBridge::isaKernelReads();
                    for (uint32_t i = 0; i < kSends; ++i) {
                        uint32_t answer = 0;
                        if (trap_call(send_idx, receiver, sel_word, &answer) == lands &&
                            (!answers || answer == answers)) {
                            ++arrived;
                        }
                    }
                    const uint64_t asked = ObjCBridge::isaKernelReads() - before;
                    printf(" %s\n", what);
                    num("arrived or answered (1000)", arrived);
                    num("...isa reads through the kernel", asked);
                };
                reads("the class, a method of its metaclass: what the kernel read (1000 sends)",
                      base, "probeOfTheClass", class_fn, 0);
                reads("the subclass, the class method it inherits: what the kernel read "
                      "(1000 sends)",
                      sub, "probeOfTheClass", class_fn, 0);
                reads("a framework's class, +class: what the kernel read (1000 sends)", root,
                      "class", back, root);
            }

            // How often a send asks whether a word is a registered class.
            // Whether the receiver is an object at all is that question of
            // its first word, a lock and a lookup, and so is what class it
            // has; a send asked the first at each of six places that turn a
            // receiver that is no object into one, and the second wherever
            // the class was wanted.
            {
                auto asks = [&](const char* what, uint32_t receiver, const char* sel,
                                uint32_t lands) {
                    const uint32_t sel_word = bridge.guestSelector(sel);
                    for (uint32_t i = 0; i < 16; ++i)
                        trap_call(send_idx, receiver, sel_word, nullptr);
                    uint64_t arrived = 0;
                    const uint64_t before = ObjCBridge::classAsks();
                    for (uint32_t i = 0; i < kSends; ++i) {
                        if (trap_call(send_idx, receiver, sel_word, nullptr) == lands) ++arrived;
                    }
                    const uint64_t asked = ObjCBridge::classAsks() - before;
                    printf(" %s\n", what);
                    num("arrived (1000)", arrived);
                    num("...times a word was asked whether it is a class", asked);
                };
                asks("an instance, a method of its class: what was asked (1000 sends)", of_base,
                     "probeOwn", own_fn);
                asks("an instance of the subclass, the method it inherits: what was asked "
                     "(1000 sends)",
                     of_sub, "probeOwn", own_fn);
                asks("the class, a method of its metaclass: what was asked (1000 sends)", base,
                     "probeOfTheClass", class_fn);
            }

            // How many classes a send asks the bridge's two maps of guest
            // methods about. Whether the guest has a method for the selector
            // is asked of each class up the receiver's chain, and a send to
            // a framework's object is nearly always of a selector no guest
            // method has on any class: asked once of the selectors that ever
            // had one, it is a no for the whole chain. A class of the host's
            // here, two below NSObject, with a method under a name nothing
            // of the guest's has and one under a name a guest class has too.
            {
                using Self = void* (*)(void*, SEL);
                Class host = objc_allocateClassPair(objc_getClass("NSObject"),
                                                    "Ios32SendWalksHost", 0);
                const Self self_imp = +[](void* self, SEL) -> void* { return self; };
                class_addMethod(host, sel_registerName("probeNobodyOfTheGuests"),
                                reinterpret_cast<IMP>(self_imp), "@16@0:8");
                class_addMethod(host, sel_registerName("probeOwn"),
                                reinterpret_cast<IMP>(self_imp), "@16@0:8");
                objc_registerClassPair(host);
                Class host_sub = objc_allocateClassPair(host, "Ios32SendWalksHostSub", 0);
                objc_registerClassPair(host_sub);
                const uint32_t of_host = bridge.handleFor(reinterpret_cast<Self>(objc_msgSend)(
                    reinterpret_cast<Self>(objc_msgSend)((void*)host_sub,
                                                         sel_registerName("alloc")),
                    sel_registerName("init")));
                auto classes = [&](const char* what, uint32_t receiver, const char* sel,
                                   uint32_t lands, uint32_t answers) {
                    const uint32_t sel_word = bridge.guestSelector(sel);
                    for (uint32_t i = 0; i < 16; ++i)
                        trap_call(send_idx, receiver, sel_word, nullptr);
                    uint64_t arrived = 0;
                    const uint64_t before = ObjCBridge::guestImpClassesAsked();
                    for (uint32_t i = 0; i < kSends; ++i) {
                        uint32_t answer = 0;
                        if (trap_call(send_idx, receiver, sel_word, &answer) == lands &&
                            (!answers || answer == answers)) {
                            ++arrived;
                        }
                    }
                    const uint64_t asked = ObjCBridge::guestImpClassesAsked() - before;
                    printf(" %s\n", what);
                    num("arrived or answered (1000)", arrived);
                    num("...classes asked for a guest method", asked);
                };
                classes("a framework's object, a selector no guest method has: the classes "
                        "asked (1000 sends)",
                        of_host, "probeNobodyOfTheGuests", back, of_host);
                classes("a framework's object, a selector a guest class has too: the classes "
                        "asked (1000 sends)",
                        of_host, "probeOwn", back, of_host);
                classes("an instance of the subclass, the method it inherits: the classes "
                        "asked (1000 sends)",
                        of_sub, "probeOwn", own_fn, 0);
                classes("the class, a method of its metaclass: the classes asked (1000 sends)",
                        base, "probeOfTheClass", class_fn, 0);
            }

            // How long a hundred thousand of each take, which nothing reads:
            // it is the machine's and the moment's.
            auto timed = [&](const char* what, uint32_t receiver, const char* sel, uint32_t fn) {
                const uint32_t count = 100000;
                const auto t0 = std::chrono::steady_clock::now();
                const Tally t = sends(receiver, sel, fn, count);
                const double ns = std::chrono::duration<double, std::nano>(
                                      std::chrono::steady_clock::now() - t0).count();
                printf("  timing: %s, %u sends: %.1f ms, %.0f ns a send%s\n", what, count,
                       ns / 1e6, ns / count, t.arrived == count ? "" : " (not all arrived)");
            };
            timed("an instance's method", of_base, "probeOwn", own_fn);
            timed("an inherited instance method", of_sub, "probeOwn", own_fn);
            timed("a class method", base, "probeOfTheClass", class_fn);
            timed("an inherited class method", sub, "probeOfTheClass", class_fn);
            return 0;
        }

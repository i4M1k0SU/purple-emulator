// Part of core/host/m32run.cpp: main's probe --fixedlayout.
        if (do_fixedlayout) {
            hdr("the count of an instance laid out the guest's way");
            // A guest built by Xcode 11 or later -- its Info.plist says so --
            // has today's clang address the ivars of a class whose chain up to
            // NSObject is its own at constant offsets from a four-byte isa, so
            // such an instance is made the guest's way, its own class_t in its
            // first word, and the host is given a stand-in for it (see
            // guestAllocWithZone). The stand-in was kept as a Swift object's
            // is, and the guest's objc_retain and objc_release did nothing to
            // it, so no such instance was ever freed and its -dealloc never
            // ran. Here a bundle that says Xcode 15 is the guest's, and two
            // classes are laid out as an image lays them out: one with an ivar
            // and a -dealloc of its own, which counts itself, notes the self
            // it was sent and the ivar it reads at +4, and sends [super
            // dealloc] through objc_msgSendSuper2, as compiled code does; and
            // a subclass with no -dealloc, whose end goes through its
            // superclass's. An instance of each is let go of by every road a
            // guest has -- -retain and -release, objc_retain and
            // objc_release, objc_storeStrong, objc_autorelease and a pool's
            // pop, a __weak variable's objc_loadWeakRetained -- once held by a
            // framework's collection, which lets go of it last, and once made
            // by class_createInstance rather than +alloc; and each
            // line says what -retainCount answered on the way, whether a
            // __weak slot naming it reads nil after its last release, and how
            // many times its -dealloc ran. IOS32_FIXED_LAYOUT_COUNTED=0 is
            // the stand-in as it was.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0F20000u, span = 0x8000u;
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
            auto say = [](const char* what, const std::string& value) {
                printf("  %-64s %s\n", what, value.c_str());
            };
            auto call = [&](const char* sym, const std::vector<uint32_t>& regs) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (idx == UINT32_MAX) {
                    printf("  no trap for %s\n", sym);
                    return 0;
                }
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                for (size_t i = 0; i < regs.size() && i < 4; ++i) probe.cpu().r[i] = regs[i];
                probe.cpu().lr() = 0;
                probe.cpu().pc() = trap;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %s: %s\n", sym, br.error.c_str());
                    return 0;
                }
                return probe.cpu().r[0];
            };

            // The guest's bundle, built by Xcode 15.
            const char* tmp_env = getenv("TMPDIR");
            std::string dir = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (dir.back() != '/') dir += '/';
            dir += "ios32-fixedlayout-XXXXXX";
            if (!mkdtemp(dir.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", dir.c_str());
                return 1;
            }
            const std::string app = dir + "/Fixed.app";
            mkdir(app.c_str(), 0755);
            if (FILE* fp = fopen((app + "/Info.plist").c_str(), "w")) {
                fputs("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                      "<plist version=\"1.0\"><dict>"
                      "<key>CFBundleExecutable</key><string>Fixed</string>"
                      "<key>CFBundleIdentifier</key><string>probe.fixed</string>"
                      "<key>DTXcode</key><string>1500</string>"
                      "<key>DTSDKName</key><string>iphoneos9.0</string>"
                      "</dict></plist>\n",
                      fp);
                fclose(fp);
            }
            bridge.setGuestBundlePath(app);
            say("built by Xcode 11 or later, by its Info.plist",
                bridge.guestIvarsAtFixedOffsets() ? "yes" : "no");

            // The -dealloc, in Thumb, as an image's methods mostly are -- and
            // because a method is entered by its address, whose bit 0 is all
            // that says which instruction set code outside an image is in:
            //
            //   push {r4, lr}; sub sp, #8
            //   r2 = notes; ++notes[0]; notes[1] = self; notes[2] = self->ivar (+4)
            //   struct objc_super { self, the class } at sp
            //   objc_msgSendSuper2(sp, @selector(dealloc))
            //   add sp, #8; pop {r4, pc}
            const uint32_t code = scratch;
            const uint32_t notes = scratch + 0x200;
            uint32_t text_at = scratch + 0x400;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            uint32_t rec_at = scratch + 0x1000;
            auto record = [&](uint32_t bytes) {
                const uint32_t at = rec_at;
                rec_at += (bytes + 7) & ~7u;
                return at;
            };
            // MOVW and MOVT (T3, T1): imm16 is imm4:i:imm3:imm8.
            std::vector<uint16_t> thumb;
            auto mov16 = [&](uint16_t op, uint32_t rd, uint32_t v) {
                thumb.push_back(static_cast<uint16_t>(op | (((v >> 11) & 1u) << 10) | ((v >> 12) & 0xFu)));
                thumb.push_back(static_cast<uint16_t>((((v >> 8) & 7u) << 12) | (rd << 8) | (v & 0xFFu)));
            };
            auto load = [&](uint32_t rd, uint32_t v) {
                mov16(0xF240, rd, v & 0xFFFFu);
                mov16(0xF2C0, rd, v >> 16);
            };
            const uint32_t base_cls = record(128), base_meta = record(128);
            const uint32_t super2 = loader.trapForSymbol("_objc_msgSendSuper2");
            const uint32_t dealloc_sel = bridge.guestSelector("dealloc");
            thumb.insert(thumb.end(), {0xB510, 0xB082});        // push {r4, lr}; sub sp, #8
            load(2, notes);
            thumb.insert(thumb.end(), {0x6813, 0x3301, 0x6013,  // ldr r3, [r2]; adds r3, #1; str r3, [r2]
                                       0x6050,                  // str r0, [r2, #4]
                                       0x6843, 0x6093,          // ldr r3, [r0, #4]; str r3, [r2, #8]
                                       0x9000});                // str r0, [sp]
            load(3, base_cls);
            thumb.insert(thumb.end(), {0x9301, 0x4668});        // str r3, [sp, #4]; mov r0, sp
            load(1, dealloc_sel);
            load(12, super2);
            thumb.insert(thumb.end(), {0x47E0,                  // blx ip
                                       0xB002, 0xBD10});        // add sp, #8; pop {r4, pc}
            memcpy(memory.host(code), thumb.data(), thumb.size() * 2);
            noteCodeCopiedOutOfAnImage(code, static_cast<uint32_t>(thumb.size() * 2));
            // Lowered here, before any trampoline enters it: code outside an
            // image is lowered where it is first arrived at, in the set the
            // arrival names, and a method's trampoline enters by the bare
            // address, which names none -- an image's own methods have their
            // records already. Entered once as a pointer is, for one step, on
            // a self that is scratch; the run it lowers is the whole method.
            probe.cpu().sp() = stack_top;
            probe.callPointer(code | 1, {notes + 0x40, 0}, 1);
            memset(memory.host(notes), 0, 0x80);

            // The two classes, as an image holds them: class_t, metaclass and
            // a class_ro_t each, NSObject above as the binding of an imported
            // class leaves it.
            const uint32_t root = bridge.handleFor((void*)objc_getClass("NSObject"));
            const uint32_t root_meta =
                bridge.handleFor((void*)object_getClass((id)objc_getClass("NSObject")));
            auto lay_out = [&](uint32_t cls, uint32_t meta, const char* name, uint32_t up,
                               uint32_t up_meta, uint32_t start, uint32_t methods,
                               uint32_t ivars) {
                const uint32_t ro = record(40), mro = record(40);
                const uint32_t name_at = text(name);
                memory.write<uint32_t>(cls, meta);
                memory.write<uint32_t>(cls + 4, up);
                memory.write<uint32_t>(cls + 16, ro);
                memory.write<uint32_t>(meta, root_meta);
                memory.write<uint32_t>(meta + 4, up_meta);
                memory.write<uint32_t>(meta + 16, mro);
                memory.write<uint32_t>(ro + 4, start);  // instanceStart
                memory.write<uint32_t>(ro + 8, 8);      // instanceSize: the isa and one int
                memory.write<uint32_t>(ro + 16, name_at);
                memory.write<uint32_t>(ro + 20, methods);
                memory.write<uint32_t>(ro + 28, ivars);
                memory.write<uint32_t>(mro, 1);  // RO_META
                memory.write<uint32_t>(mro + 4, 20);
                memory.write<uint32_t>(mro + 8, 20);
                memory.write<uint32_t>(mro + 16, name_at);
                call("_objc_readClassPair", {cls});
            };
            const uint32_t methods = record(8 + 12);
            memory.write<uint32_t>(methods, 12);
            memory.write<uint32_t>(methods + 4, 1);
            memory.write<uint32_t>(methods + 8, text("dealloc"));
            memory.write<uint32_t>(methods + 12, text("v8@0:4"));
            memory.write<uint32_t>(methods + 16, code | 1);
            const uint32_t offset_cell = record(4);
            memory.write<uint32_t>(offset_cell, 4);
            const uint32_t ivars = record(8 + 20);
            memory.write<uint32_t>(ivars, 20);
            memory.write<uint32_t>(ivars + 4, 1);
            memory.write<uint32_t>(ivars + 8, offset_cell);
            memory.write<uint32_t>(ivars + 12, text("_mark"));
            memory.write<uint32_t>(ivars + 16, text("i"));
            memory.write<uint32_t>(ivars + 20, 2);
            memory.write<uint32_t>(ivars + 24, 4);
            lay_out(base_cls, base_meta, "Ios32FixedLayoutProbe", root, root_meta, 4, methods,
                    ivars);
            const uint32_t leaf_cls = record(128), leaf_meta = record(128);
            lay_out(leaf_cls, leaf_meta, "Ios32FixedLayoutProbeLeaf", base_cls, base_meta, 8, 0,
                    0);
            void* base_host = bridge.objectFor(base_cls);
            void* leaf_host = bridge.objectFor(leaf_cls);
            if (!base_host || !leaf_host) {
                say("the classes", "could not be made");
                return 1;
            }
            say("each is laid out the guest's way",
                std::string(bridge.fixedLayoutGuestClass(base_host) == base_cls ? "yes" : "no") +
                    ", " + (bridge.fixedLayoutGuestClass(leaf_host) == leaf_cls ? "yes" : "no"));

            auto send = [&](uint32_t to, const char* sel, std::vector<uint32_t> rest = {}) {
                rest.insert(rest.begin(), {to, bridge.guestSelector(sel)});
                return call("_objc_msgSend", rest);
            };
            uint32_t slot_at = scratch + 0x3000;
            struct Made {
                uint32_t obj = 0, weak = 0, deallocs = 0;
                void* stand_in = nullptr;
            };
            // An instance, its ivar marked, a guest __weak slot naming it, and
            // the -dealloc count it started at.
            auto make = [&](uint32_t cls, bool by_the_runtime = false) {
                Made m;
                m.obj = by_the_runtime ? send(call("_class_createInstance", {cls, 0}), "init")
                                       : send(send(cls, "alloc"), "init");
                m.weak = slot_at;
                slot_at += 4;
                m.deallocs = memory.read<uint32_t>(notes);
                if (m.obj) {
                    memory.write<uint32_t>(m.obj + 4, 0x1234u);
                    call("_objc_initWeak", {m.weak, m.obj});
                    m.stand_in = bridge.objectFor(m.obj);
                }
                return m;
            };
            auto rc = [&](const Made& m) { return std::to_string(send(m.obj, "retainCount")); };
            // Whether it is gone, by its __weak slot, and how many times its
            // -dealloc has run since it was made; where it ran, whether self
            // was the guest's own word for it and its ivar was where the
            // guest's code reads it.
            auto end = [&](const Made& m) {
                const uint32_t ran = memory.read<uint32_t>(notes) - m.deallocs;
                std::string s = memory.read<uint32_t>(m.weak) == 0 ? "freed" : "alive";
                s += ", -dealloc " + std::to_string(ran);
                if (ran) {
                    s += memory.read<uint32_t>(notes + 4) == m.obj ? ", self its word"
                                                                   : ", self another";
                    s += memory.read<uint32_t>(notes + 8) == 0x1234u ? ", its ivar at +4"
                                                                     : ", its ivar elsewhere";
                }
                return s;
            };
            {
                Made m = make(base_cls);
                if (!m.obj) {
                    say("an instance", "could not be made");
                    return 1;
                }
                say("its stand-in is counted",
                    bridge.countsStandIn(m.stand_in) ? "yes" : "no");
                std::string counts = rc(m);
                send(m.obj, "retain");
                counts += " " + rc(m) + " " + std::to_string(call("_CFGetRetainCount", {m.obj}));
                send(m.obj, "release");
                counts += " " + rc(m);
                const std::string before = end(m);
                send(m.obj, "release");
                say("-retain and -release: the counts, and after the last",
                    counts + ", " + before + " | " + end(m));
                say("...and its word is no longer the stand-in's",
                    bridge.swiftObjectOf(m.stand_in) == 0 && bridge.objectFor(m.obj) != m.stand_in
                        ? "yes"
                        : "no");
            }
            {
                Made m = make(base_cls);
                std::string counts = rc(m);
                call("_objc_retain", {m.obj});
                counts += " " + rc(m);
                call("_objc_release", {m.obj});
                counts += " " + rc(m);
                const std::string before = end(m);
                call("_objc_release", {m.obj});
                say("objc_retain and objc_release", counts + ", " + before + " | " + end(m));
            }
            {
                Made m = make(base_cls);
                const uint32_t strong = slot_at;
                slot_at += 4;
                call("_objc_storeStrong", {strong, m.obj});
                std::string counts = rc(m);
                call("_objc_release", {m.obj});
                counts += " " + rc(m);
                const std::string before = end(m);
                call("_objc_storeStrong", {strong, 0});
                say("objc_storeStrong, then the +alloc's release, then nil",
                    counts + ", " + before + " | " + end(m));
            }
            {
                const uint32_t pool = call("_objc_autoreleasePoolPush", {});
                Made m = make(base_cls);
                call("_objc_autorelease", {m.obj});
                const std::string counts = rc(m);
                const std::string before = end(m);
                call("_objc_autoreleasePoolPop", {pool});
                say("objc_autorelease, then the pool's pop", counts + ", " + before + " | " + end(m));
            }
            {
                Made m = make(base_cls);
                const uint32_t loaded = call("_objc_loadWeakRetained", {m.weak});
                std::string counts = std::string(loaded == m.obj ? "the instance" : "another") +
                                     " " + rc(m);
                call("_objc_release", {loaded});
                counts += " " + rc(m);
                const std::string before = end(m);
                call("_objc_release", {m.obj});
                const uint32_t after = call("_objc_loadWeakRetained", {m.weak});
                say("objc_loadWeakRetained, its release, then the last",
                    counts + ", " + before + " | " + end(m) + ", loads " +
                        (after ? "something" : "nil"));
            }
            {
                // A framework's collection holds it after the guest has let go.
                void* array = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                    reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                        (void*)objc_getClass("NSMutableArray"), sel_registerName("alloc")),
                    sel_registerName("init"));
                const uint32_t list = bridge.handleFor(array);
                Made m = make(base_cls);
                send(list, "addObject:", {m.obj});
                std::string counts = rc(m);
                send(m.obj, "release");
                counts += " " + rc(m);
                const std::string before = end(m);
                send(list, "removeAllObjects");
                say("held by an NSMutableArray past the guest's release",
                    counts + ", " + before + " | " + end(m));
                reinterpret_cast<void (*)(void*, SEL)>(objc_msgSend)(array,
                                                                     sel_registerName("release"));
            }
            {
                // Made by the runtime rather than by +alloc, as a nib loader or
                // a parser of the era makes its objects: nothing but the
                // instance's own count says the guest holds it.
                Made m = make(base_cls, true);
                const std::string counts = rc(m);
                send(m.obj, "release");
                say("made by class_createInstance, then -release", counts + " | " + end(m));
            }
            {
                Made m = make(leaf_cls);
                const std::string counts = rc(m);
                send(m.obj, "release");
                say("a subclass with no -dealloc, through its superclass's",
                    counts + " | " + end(m));
            }

            unlink((app + "/Info.plist").c_str());
            rmdir(app.c_str());
            rmdir(dir.c_str());
        }

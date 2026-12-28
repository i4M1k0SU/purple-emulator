// Part of core/host/m32run.cpp: main's probe --initialises.
        if (do_initialises) {
            hdr("a class's +initialize");
            // The runtime sends every class +initialize before its first
            // message, its superclass's first: a class with none of its own is
            // sent its superclass's, as itself, and a message that finds the
            // method running on another thread waits until it is out.
            //
            // The classes here are made as an image holds them, and their
            // methods are a guest's own code, which clang makes for armv7 of:
            //
            //   struct S { u count, seen[24]; u (*send)(u, u); u (*usleep)(u);
            //              u sel, started, ready; };
            //   #define s ((volatile struct S*)0x0E000100)
            //   void Initialize(u self) { u n = s->count; s->seen[n] = self; s->count = n + 1; }
            //   void Slow(u self) { s->started = 1; s->usleep(300000); s->ready = 1; }
            //   u Ready(u self) { return s->ready; }
            //   u First(u cls) { return s->send(cls, s->sel); }
            static const uint32_t kCode[] = {
                // Initialize
                0xe3001100u, 0xe3401e00u, 0xe5912000u, 0xe0813102u, 0xe5830004u, 0xe2820001u,
                0xe5810000u, 0xe12fff1eu,
                // Slow
                0xe92d4830u, 0xe3004168u, 0xe3a05001u, 0xe3404e00u, 0xe30903e0u, 0xe5845008u,
                0xe3400004u, 0xe5941000u, 0xe12fff31u, 0xe584500cu, 0xe8bd8830u,
                // Ready
                0xe3000174u, 0xe3400e00u, 0xe5900000u, 0xe12fff1eu,
                // First
                0xe3001164u, 0xe3401e00u, 0xe5912000u, 0xe5911008u, 0xe12fff12u,
            };
            constexpr uint32_t kInitialize = 0x0, kSlow = 0x20, kReady = 0x4c, kFirst = 0x5c;
            // Below the libraries, where an app's own classes are.
            const uint32_t scratch = 0x0E000000u, span = 0x8000u;
            const uint32_t s = scratch + 0x100;
            const uint32_t s_count = s, s_seen = s + 4, s_send = s + 0x64, s_usleep = s + 0x68,
                           s_sel = s + 0x6c, s_started = s + 0x70, s_ready = s + 0x74;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t code = scratch + 0x1000;
            memcpy(memory.host(code), kCode, sizeof kCode);
            noteCodeCopiedOutOfAnImage(code, sizeof kCode);
            Interpreter probe(img, memory, loader);
            // Each run once from here, which is when what is written here is
            // lowered, with a function of its own for the two it calls.
            memory.write<uint32_t>(s_send, code + kReady);
            memory.write<uint32_t>(s_usleep, code + kReady);
            for (const uint32_t at : {kInitialize, kSlow, kReady, kFirst}) {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = scratch + 0x6f00;
                if (probe.callPointer(code + at, {0}, 1000) != StopReason::Returned) {
                    printf("  the function at 0x%x did not run\n", at);
                    return 1;
                }
            }
            memset(memory.host(s), 0, 0x100);
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0;
                return probe.cpu().r[0];
            };
            uint32_t next = scratch + 0x2000;
            auto room = [&](uint32_t bytes) {
                const uint32_t at = next;
                next += (bytes + 7) & ~7u;
                return at;
            };
            auto text = [&](const char* t) {
                const uint32_t at = room(static_cast<uint32_t>(strlen(t)) + 1);
                memcpy(memory.host(at), t, strlen(t) + 1);
                return at;
            };
            const uint32_t root = bridge.handleFor((void*)objc_getClass("NSObject"));
            const uint32_t root_meta =
                bridge.handleFor((void*)object_getClass((id)objc_getClass("NSObject")));
            std::map<uint32_t, std::string> called;
            // A class with the class methods given, below `super` or NSObject.
            auto image_class = [&](const char* name, uint32_t super,
                                   const std::vector<std::pair<const char*, uint32_t>>& methods) {
                const uint32_t name_at = text(name);
                const uint32_t cls = room(128), meta = room(128), ro = room(40), mro = room(40);
                memory.write<uint32_t>(cls, meta);
                memory.write<uint32_t>(cls + 4, super ? super : root);
                memory.write<uint32_t>(cls + 16, ro);
                memory.write<uint32_t>(meta, root_meta);
                memory.write<uint32_t>(meta + 4, super ? memory.read<uint32_t>(super) : root_meta);
                memory.write<uint32_t>(meta + 16, mro);
                memory.write<uint32_t>(ro + 4, 4);
                memory.write<uint32_t>(ro + 8, 4);
                memory.write<uint32_t>(ro + 16, name_at);
                memory.write<uint32_t>(mro, 1);  // RO_META
                memory.write<uint32_t>(mro + 4, 20);
                memory.write<uint32_t>(mro + 8, 20);
                memory.write<uint32_t>(mro + 16, name_at);
                if (!methods.empty()) {
                    const uint32_t list = room(8 + 12 * static_cast<uint32_t>(methods.size()));
                    memory.write<uint32_t>(list, 12);
                    memory.write<uint32_t>(list + 4, static_cast<uint32_t>(methods.size()));
                    uint32_t at = list + 8;
                    for (const auto& [selector, imp] : methods) {
                        memory.write<uint32_t>(at, text(selector));
                        memory.write<uint32_t>(at + 4, text("I8@0:4"));
                        memory.write<uint32_t>(at + 8, code + imp);
                        at += 12;
                    }
                    memory.write<uint32_t>(mro + 20, list);
                }
                call("_objc_readClassPair", {cls});
                called[cls] = name;
                return cls;
            };
            const std::pair<const char*, uint32_t> notes{"initialize", kInitialize},
                slow{"initialize", kSlow}, ready{"ready", kReady};
            const uint32_t base = image_class("Base", 0, {notes, ready});
            const uint32_t middle = image_class("Middle", base, {});
            const uint32_t leaf = image_class("Leaf", middle, {});
            const uint32_t other = image_class("Other", middle, {notes});
            const uint32_t asked = image_class("Asked", base, {});
            const uint32_t late = image_class("Slow", 0, {slow, ready});
            const uint32_t below = image_class("BelowSlow", late, {ready});
            for (const uint32_t c : {base, middle, leaf, other, asked, late, below}) {
                if (!bridge.objectFor(c)) {
                    printf("  a class could not be made\n");
                    return 1;
                }
            }
            auto say = [](const char* what, const std::string& value) {
                printf("  %-34s  %s\n", what, value.empty() ? "nobody" : value.c_str());
            };
            // Whom the method was sent to since this was last asked.
            uint32_t read = 0;
            auto seen = [&] {
                std::string who;
                for (const uint32_t n = memory.read<uint32_t>(s_count); read < n && read < 24; ++read) {
                    const uint32_t word = memory.read<uint32_t>(s_seen + 4 * read);
                    auto it = called.find(word);
                    who += (who.empty() ? "" : " ") + (it == called.end() ? "?" : it->second);
                }
                return who;
            };
            const uint32_t sel = bridge.guestSelector("ready");
            auto guest_sends = [&](uint32_t cls) { call("_objc_msgSend", {cls, sel}); };
            auto host_sends = [&](void* cls) {
                reinterpret_cast<unsigned (*)(void*, SEL)>(objc_msgSend)(cls, sel_registerName("ready"));
            };
            guest_sends(leaf);
            say("the guest's first to a leaf", seen());
            guest_sends(leaf);
            guest_sends(middle);
            host_sends(bridge.objectFor(leaf));
            say("...and any after it", seen());
            guest_sends(other);
            say("one with a method of its own", seen());
            host_sends(bridge.objectFor(asked));
            say("a framework's first", seen());
            guest_sends(asked);
            say("...and the guest's after it", seen());
            {
                // As key-value observing makes one, below a guest's.
                Class made = objc_allocateClassPair((Class)bridge.objectFor(leaf), "BelowLeaf", 0);
                objc_registerClassPair(made);
                called[bridge.handleFor((void*)made)] = "BelowLeaf";
                host_sends((void*)made);
                say("a class a framework made below it", seen());
            }
            // One thread sends the first message, and another the second while
            // the first is inside the method. Both answer what the method
            // leaves as it ends.
            memory.write<uint32_t>(s_send, loader.trapForSymbol("_objc_msgSend"));
            memory.write<uint32_t>(s_usleep, loader.trapForSymbol("_usleep"));
            memory.write<uint32_t>(s_sel, sel);
            const auto t0 = std::chrono::steady_clock::now();
            auto until = [&](const std::function<bool()>& done) {
                while (!done() && std::chrono::steady_clock::now() - t0 < std::chrono::seconds(10))
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                return done();
            };
            const uint32_t first = bridge.createThread(code + kFirst, late);
            const bool started = until([&] { return memory.read<uint32_t>(s_started) != 0; });
            const uint32_t second = bridge.createThread(code + kFirst, late);
            const uint32_t third = bridge.createThread(code + kFirst, below);
            guest_sends(late);
            const uint32_t main_found = probe.cpu().pc() == code + kReady
                                            ? memory.read<uint32_t>(s_ready)
                                            : ~0u;
            const bool ended = until([&] {
                return bridge.threadFinished(first) && bridge.threadFinished(second) &&
                       bridge.threadFinished(third);
            });
            auto found = [&](uint32_t thread) {
                return std::string(!ended || !started              ? "it did not end"
                                   : bridge.threadExitValue(thread) == 1 ? "all of it"
                                                                         : "half of it");
            };
            say("the thread that sent the first finds", found(first));
            say("a second one, meanwhile", found(second));
            say("...by a class below it", found(third));
            say("...and the main thread", main_found == 1 ? "all of it" : "half of it");
            return 0;
        }

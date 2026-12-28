// Part of core/host/m32run.cpp: main's probe --handleturn.
        if (do_handleturn) {
            hdr("how long the handle table holds what the guest was handed");
            // An array with an object in it that says when it is deallocated and
            // where: what a guest puts in one is its own, and goes with the
            // array. What the guest's calls end in is asked as they ask it:
            // handleFor for an answer, guestOwnsCreated for one the guest owns,
            // guestMayRelease and guestLetGoOfItsLast before a release reaches
            // the object, sweepTransientHandles for the end of a main turn.
            static std::atomic<int> s_gone, s_gone_off_main;
            struct Mark {
                static void dealloc(id self, SEL sel) {
                    ++s_gone;
                    if (!pthread_main_np()) ++s_gone_off_main;
                    IMP above = class_getMethodImplementation(objc_getClass("NSObject"), sel);
                    reinterpret_cast<void (*)(id, SEL)>(above)(self, sel);
                }
            };
            Class mark = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32TurnMark", 0);
            class_addMethod(mark, sel_registerName("dealloc"), (IMP)Mark::dealloc, "v@:");
            objc_registerClassPair(mark);
            auto say = [](const std::string& label, const std::string& v) {
                printf("  %-74s  %s\n", label.c_str(), v.c_str());
            };
            // An array nobody has but its maker, whose object nobody has but it.
            auto make = [&] {
                s_gone = s_gone_off_main = 0;
                const void* held = (const void*)class_createInstance(mark, 0);
                CFArrayRef array = CFArrayCreate(nullptr, &held, 1, &kCFTypeArrayCallBacks);
                CFRelease(held);
                return (void*)array;
            };
            auto release = [&](uint32_t handle) {
                void* obj = bridge.objectFor(handle);
                if (!obj) return;
                const bool owed = bridge.ledgered(handle) && bridge.guestMayRelease(obj);
                if (!owed) return;
                bridge.guestLetGoOfItsLast(obj);
                CFRelease((CFTypeRef)obj);
            };
            auto end_of_turn = [&] { bridge.sweepTransientHandles(); };
            auto now = [&](uint32_t handle) {
                const bool named = bridge.objectFor(handle) != nullptr;
                if (s_gone && named) return std::string("gone, and still named");
                if (s_gone) return std::string(s_gone_off_main ? "gone, off the main thread" : "gone");
                return std::string(named ? "there" : "there, and not named");
            };
            auto elsewhere = [](const std::function<void()>& what) { std::thread(what).join(); };
            {
                void* array = make();
                const uint32_t handle = bridge.handleFor(array);
                CFRelease((CFTypeRef)array);
                say("handed over and let go of by its maker", now(handle));
                end_of_turn();
                say("...at the end of the turn", now(handle));
            }
            {
                void* array = make();
                const uint32_t handle = bridge.handleFor(array);
                bridge.guestOwnsCreated(handle);
                end_of_turn();
                end_of_turn();
                say("the guest's own, two turns later", now(handle));
                release(handle);
                say("...released by the guest", now(handle));
                end_of_turn();
                say("...at the end of that turn", now(handle));
            }
            {
                void* array = make();
                const uint32_t handle = bridge.handleFor(array);
                end_of_turn();
                const bool same = bridge.handleFor(array) == handle;
                CFRelease((CFTypeRef)array);
                say("handed over again a turn later, then let go of by its maker",
                    now(handle) + (same ? "" : ", under another handle"));
                end_of_turn();
                say("...at the end of that turn", now(handle));
            }
            {
                void* array = make();
                uint32_t handle = 0;
                std::string first, then;
                elsewhere([&] {
                    handle = bridge.handleFor(array);
                    first = now(handle);
                    CFRelease((CFTypeRef)array);
                    then = now(handle);
                });
                say("handed over off the main thread", first);
                say("...and let go of by its maker there", then);
            }
            {
                void* array = make();
                const uint32_t handle = bridge.handleFor(array);
                bridge.guestOwnsCreated(handle);
                std::string then;
                elsewhere([&] {
                    release(handle);
                    then = now(handle);
                });
                say("handed over on the main thread, released by the guest off it", then);
                end_of_turn();
            }
            {
                void* array = make();
                uint32_t handle = 0;
                elsewhere([&] { handle = bridge.handleFor(array); });
                const bool same = bridge.handleFor(array) == handle;
                CFRelease((CFTypeRef)array);
                say("handed over off the main thread, then on it, let go of by its maker",
                    now(handle) + (same ? "" : ", under another handle"));
                end_of_turn();
                say("...at the end of the turn", now(handle));
            }
            const uint32_t scratch = 0xC0E00000u;
            std::string why;
            if (!memory.mapRange(scratch, 0x4000, kProtRead | kProtWrite, &why) ||
                !memory.commit(&why)) {
                fprintf(stderr, "error: %s\n", why.c_str());
                return 1;
            }
            Interpreter probe(img, memory, loader);
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) {
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(scratch + 0x3000 + (uint32_t)(i - 4) * 4, args[i]);
                }
                probe.cpu().sp() = scratch + 0x3000;
                probe.cpu().lr() = 0;
                return idx != UINT32_MAX && bridge.dispatch(probe, idx).handled ? probe.cpu().r[0]
                                                                                : 0u;
            };
            {
                // A timer the guest makes and lets go of, never on a run loop:
                // the session's end has it to invalidate until it has gone.
                // (allocator, fire date, interval, flags, order, callout, context)
                const uint32_t timer =
                    call("_CFRunLoopTimerCreate", {0, 0, 0x41E00000u, 0, 0, 0, 0, scratch, 0});
                const size_t had = bridge.calloutObjectsToEnd();
                call("_CFRelease", {timer});
                end_of_turn();
                say("a timer the guest made and let go of, among what the session's end ends",
                    timer && had == 1 ? bridge.calloutObjectsToEnd() ? "there" : "gone"
                                      : "not made");
            }
            {
                s_gone = s_gone_off_main = 0;
                auto send = [](id to, const char* sel, auto... args) {
                    return reinterpret_cast<id (*)(id, SEL, decltype(args)...)>(objc_msgSend)(
                        to, sel_registerName(sel), args...);
                };
                id about = class_createInstance(mark, 0);
                id note = send(send((id)objc_getClass("NSNotification"), "alloc"),
                               "initWithName:object:userInfo:", (id)CFSTR("mark"), about, (id) nullptr);
                CFRelease((CFTypeRef)about);
                const uint32_t handle = bridge.handleFor(note);
                CFRelease((CFTypeRef)note);
                say("a notification, delivered and let go of by its poster", now(handle));
                end_of_turn();
            }
            {
                // An object of CoreFoundation's own class is held as it was.
                CFUUIDRef uuid = CFUUIDCreate(nullptr);
                const uint32_t handle = bridge.handleFor((void*)uuid);
                CFRelease(uuid);
                end_of_turn();
                say("an object of CoreFoundation's own class, a turn after its maker let go",
                    bridge.objectFor(handle) == (void*)uuid ? "there" : "gone");
            }
            // What the bridge keeps by an object's address, where another has
            // been made since: the bytes the guest reads of a data.
            auto ask = [&](uint32_t data) {
                return call("_objc_msgSend", {data, bridge.guestSelector("bytes")});
            };
            auto the_bytes = [&]() -> std::string {
                uint8_t text[160];
                auto data_of = [&](uint8_t each) {
                    memset(text, each, sizeof text);
                    // Foundation's own that never changes, whose bytes are copied once.
                    void* made = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                        (void*)objc_getClass("NSData"), sel_registerName("alloc"));
                    return reinterpret_cast<void* (*)(void*, SEL, const void*, unsigned long)>(
                        objc_msgSend)(made, sel_registerName("initWithBytes:length:"), text,
                                      sizeof text);
                };
                // Some first: the allocator serves a size from another place until it has
                // been asked for it often, and never comes back to the first ones.
                std::vector<void*> others;
                for (int i = 0; i < 512; ++i) others.push_back(data_of(3));
                void* const first = data_of(1);
                const uint32_t handle = bridge.handleFor(first);
                const uint32_t at = ask(handle);
                if (!at || memory.read<uint8_t>(at) != 1) return "not read";
                CFRelease((CFTypeRef)first);
                end_of_turn();
                if (bridge.objectFor(handle)) return "the first one is there";
                std::string said = "none made there";
                for (int i = 0; i < 20000; ++i) {
                    others.push_back(data_of(2));
                    if (others.back() != first) continue;
                    const uint32_t now_at = ask(bridge.handleFor(first));
                    said = !now_at ? "not read"
                           : memory.read<uint8_t>(now_at) == 2 ? "its own" : "the other's";
                    break;
                }
                for (void* o : others) CFRelease((CFTypeRef)o);
                end_of_turn();
                return said;
            };
            say("the -bytes of a data made where another had been", the_bytes());
            {
                const size_t had = bridge.bytesOnRecord();
                size_t most = 0;
                for (int i = 0; i < 100; ++i) {
                    const uint8_t text[160] = {};
                    CFDataRef data = CFDataCreate(nullptr, text, sizeof text);
                    const uint32_t handle = bridge.handleFor((void*)data);
                    ask(handle);
                    call("_CFDataGetBytePtr", {handle});
                    CFRelease(data);
                    most = std::max(most, bridge.bytesOnRecord() - had);
                    end_of_turn();
                }
                say("the copies kept of a hundred that were read and went",
                    std::to_string(most) + " at most, " +
                        std::to_string(bridge.bytesOnRecord() - had) + " at the end");
            }
            {
                // A __weak variable of the guest's, which nothing empties when a
                // host object goes.
                const uint32_t weak = scratch + 0x100;
                void* array = make();
                const uint32_t handle = bridge.handleFor(array);
                call("_objc_storeWeak", {weak, handle});
                const uint32_t loaded = call("_objc_loadWeakRetained", {weak});
                say("a weak variable of an object that is there",
                    loaded == handle ? "the object" : "nil");
                if (loaded) call("_objc_release", {loaded});
                CFRelease((CFTypeRef)array);
                end_of_turn();
                say("...and of one that has gone",
                    now(handle) + (call("_objc_loadWeakRetained", {weak}) ? ", a word" : ", nil"));
            }
            {
                // On a device UIApplicationMain never returns to the pools of main().
                void* array = make();
                bridge.setBeforeApplicationMain(true);
                const uint32_t handle = bridge.handleFor(array);
                bridge.setBeforeApplicationMain(false);
                CFRelease((CFTypeRef)array);
                end_of_turn();
                say("handed over before UIApplicationMain, a turn after its maker let go",
                    now(handle));
            }
            return 0;
        }

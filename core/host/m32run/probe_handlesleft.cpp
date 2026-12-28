// Part of core/host/m32run.cpp: main's probe --handlesleft.
        if (do_handlesleft) {
            hdr("what a stop's give-back leaves when its time runs out");
            // The handle table takes two references to everything the guest
            // is handed and gives them back when the session is over, with
            // two seconds to do it in. A session that ends with a few hundred
            // thousand entries ran out of them, and what was left was let go
            // of unreturned: every one of those objects stayed in the
            // launcher for as long as it ran.
            //
            // What is left is now given back on later turns of the main
            // thread. Here the table is handed three hundred thousand objects
            // of a class that counts its own ends, some of them in arrays the
            // table holds too, and the session is stopped with a fifth of a
            // second where the stop has two. Then one of three things, by
            // the word after --handlesleft:
            //
            //   turns   the run loop is turned until nothing is left;
            //   launch  what a launch calls first is called;
            //   since   another bridge is made, as a session started since
            //           would have made one, and the run loop is turned.
            //
            // IOS32_GIVE_BACK_LATER=0 is the stop as it was, which leaves
            // nothing for later and lets go of what it did not reach.
            static std::atomic<long> ended{0};
            Class held = objc_allocateClassPair(objc_getClass("NSObject"),
                                                "Ios32ProbeLeftHandle", 0);
            class_addMethod(held, sel_registerName("dealloc"),
                            reinterpret_cast<IMP>(+[](void* self, SEL cmd) {
                                ++ended;
                                // And NSObject's, which is what frees it.
                                static const IMP up = class_getMethodImplementation(
                                    objc_getClass("NSObject"), sel_registerName("dealloc"));
                                reinterpret_cast<void (*)(void*, SEL)>(up)(self, cmd);
                            }),
                            "v16@0:8");
            objc_registerClassPair(held);
            using Make = void* (*)(void*, SEL);
            auto make = [&] {
                return reinterpret_cast<Make>(objc_msgSend)(
                    reinterpret_cast<Make>(objc_msgSend)((void*)held, sel_registerName("alloc")),
                    sel_registerName("init"));
            };
            auto in_use = [] {
                malloc_statistics_t heap{};
                malloc_zone_statistics(nullptr, &heap);
                return heap.size_in_use;
            };
            auto say = [](const std::string& label, const std::string& v) {
                printf("  %-58s  %s\n", label.c_str(), v.c_str());
            };
            auto yes = [](bool v) { return std::string(v ? "yes" : "no"); };

            constexpr long kObjects = 300000, kInArrays = 6000, kLate = 100;
            bridge.setGiveBackBudgetForProbe(0.2);
            // What is read once for the process is read now, so that it is not
            // counted against the session: what the protocols say of every
            // method, and the list of every class, which is asked for at the
            // first class no image brought -- this probe's.
            (void)ObjCBridge::encodingTheProtocolsGive("copyWithZone:");
            (void)ObjCBridge::isRegisteredClassAddress((const void*)held);
            const size_t heap_before = in_use();
            // The objects, each handed over and then held by the table alone;
            // the first six thousand in arrays of ten that the table holds as
            // well, which is the order the give-back is careful about.
            {
                CFMutableArrayRef group = nullptr;
                for (long i = 0; i < kObjects; ++i) {
                    void* obj = make();
                    bridge.handleFor(obj);
                    if (i < kInArrays) {
                        if (!group)
                            group = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
                        CFArrayAppendValue(group, obj);
                        if (CFArrayGetCount(group) == 10) {
                            bridge.handleFor((void*)group);
                            CFRelease(group);
                            group = nullptr;
                        }
                    }
                    CFRelease((CFTypeRef)obj);
                }
            }
            // And a hundred the guest released twice more than it held, each
            // kept alive by an array the table was never shown. When that
            // array goes they go, with their entries still waiting: an entry
            // whose object has died is one the give-back must not touch.
            CFMutableArrayRef outside = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
            for (long i = 0; i < kLate; ++i) {
                void* obj = make();
                bridge.handleFor(obj);
                CFArrayAppendValue(outside, obj);
                CFRelease((CFTypeRef)obj);
                CFRelease((CFTypeRef)obj);
                CFRelease((CFTypeRef)obj);
            }
            const long all = kObjects + kLate;

            bridge.shutdown();
            const bool stood_down = bridge.releaseGuestCode();
            const auto t0 = std::chrono::steady_clock::now();
            bridge.releaseHandles();
            const double stop_s =
                std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
            const size_t left = bridge.handlesLeftForLater();
            const long at_stop = ended.load();
            say("the session was stood down", yes(stood_down));
            say("the stop gave back some and not all", yes(at_stop > 0 && at_stop < all));
            say("...and left the rest for later turns", yes(left > 0));
            say("......all of it", yes(static_cast<long>(left) + at_stop >= all));

            // The hundred die now, and what malloc puts where they were is
            // made at once: a hundred more of the same size, held here.
            CFRelease(outside);
            const long died = ended.load() - at_stop;
            std::vector<void*> after;
            for (long i = 0; i < kLate; ++i) after.push_back(make());
            say("a hundred of what was left died while they waited", yes(died == kLate));

            std::unique_ptr<ObjCBridge> since;
            if (handlesleft_mode == "launch") {
                ObjCBridge::finishGivingBack(60.0);
            } else {
                if (handlesleft_mode == "since") since.reset(new ObjCBridge(memory, loader));
                // The run loop, a fiftieth of a second at a time, for as long
                // as something is left; two minutes at the most.
                int passes = 0, moved = 0;
                size_t last = left;
                double longest = 0;
                const auto began = std::chrono::steady_clock::now();
                while (bridge.handlesLeftForLater() > 0 &&
                       std::chrono::steady_clock::now() - began < std::chrono::seconds(120)) {
                    const auto p0 = std::chrono::steady_clock::now();
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
                    longest = std::max(longest, std::chrono::duration<double>(
                                                    std::chrono::steady_clock::now() - p0)
                                                    .count());
                    ++passes;
                    const size_t now = bridge.handlesLeftForLater();
                    if (now != last) ++moved;
                    last = now;
                }
                say("the run loop turned more than once while it was given back",
                    yes(moved > 1));
                printf("note: %d passes of the run loop, %d of which gave some back; the "
                       "longest %.1f ms\n",
                       passes, moved, longest * 1e3);
            }
            const long ends = ended.load();
            say("nothing is left", yes(bridge.handlesLeftForLater() == 0));
            say("objects that ended", std::to_string(ends) + " of " + std::to_string(all));
            // The ones made where the dead were are whole: one reference each.
            bool whole = true;
            for (void* obj : after) whole = whole && CFGetRetainCount((CFTypeRef)obj) == 1;
            say("what was made where the dead were is untouched", yes(whole));
            for (void* obj : after) CFRelease((CFTypeRef)obj);
            const size_t heap_after = in_use();
            const size_t grew = heap_after > heap_before ? heap_after - heap_before : 0;
            say("the host heap grew by less than 16 MB", yes(grew < (16u << 20)));
            // Not compared: the figures themselves, for a person reading the run.
            printf("note: the stop took %.2f s and gave back %ld; %zu were left; the host "
                   "heap grew by %zu KB\n",
                   stop_s, at_stop, left, grew >> 10);
            return 0;
        }

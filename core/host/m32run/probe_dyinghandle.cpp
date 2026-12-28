// Part of core/host/m32run.cpp: main's probes --dyinghandle and --staleentry.
        if (do_dyinghandle && stale_entry) {
            hdr("what has the address of an object that went without emptying its entry");
            // An entry of the handle table is emptied by its reaper, which
            // the object holds by association. A data provider keeps its own
            // count and is freed by CoreGraphics, which takes no association
            // off: the entry of one the guest made and released, given back
            // at the end of the turn, goes on naming the address and saying
            // it was given back. Whatever malloc puts there next and the
            // guest is handed was taken for the provider, and the table took
            // its two references again without looking: -retain, twice, to a
            // C++ object out of an array of a framework's own, read through a
            // guest's replacement of -objectAtIndex:.
            //
            // Which block malloc hands out next is malloc's business, so the
            // same entry is made here over a block of this probe's own: an
            // animation built in it, handed over and given back at the end of
            // a turn, and then -- never deallocated, so no reaper runs -- its
            // first word written over. With a vtable's address, as a C++
            // object's is ("plain"), and with bit 0 set as well, which the
            // runtime reads as an isa that carries its count in its upper
            // bits and retains by adding to them ("signed"). Then with
            // another class, for the object that comes to such an address
            // ("object"), and with a class below the animation's own, as
            // key-value observing puts one under a live object ("subclass").
            // One at a time, since the first two ended the process.
            dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY);
            Class animation_class = objc_getClass("CAAnimation");
            if (!animation_class) {
                printf("  no CAAnimation to ask\n");
                return 1;
            }
            auto say = [](const std::string& label, const std::string& v) {
                printf("  %-74s  %s\n", label.c_str(), v.c_str());
            };
            auto yes = [](bool v) { return std::string(v ? "yes" : "no"); };
            auto count = [](void* obj) { return (long)CFGetRetainCount((CFTypeRef)obj); };
            const std::string shape = stale_entry;
            // What leaves such an entry, said and not compared: it is
            // CoreGraphics' way of freeing a provider that is being read.
            {
                static char bytes[64];
                static bool freed;
                freed = false;
                CGDataProviderRef provider = CGDataProviderCreateWithData(
                    nullptr, bytes, sizeof bytes,
                    +[](void*, const void*, size_t) { freed = true; });
                const uint32_t handle = bridge.handleFor((void*)provider);
                bridge.guestOwnsCreated(handle);
                if (bridge.ledgered(handle) && bridge.guestMayRelease(provider))
                    bridge.guestLetGoOfItsLast(provider);
                CGDataProviderRelease(provider);
                const bool before = freed;
                bridge.sweepTransientHandles();
                printf("note: a data provider the guest made and released %s at the end of "
                       "the turn, and its handle %s\n",
                       !before && freed ? "went" : before ? "went before" : "did not go",
                       bridge.objectFor(handle) ? "still names its address" : "names nothing");
            }
            Class made = objc_allocateClassPair(animation_class, "Ios32ProbeStaleAnimation", 0);
            objc_registerClassPair(made);
            size_t room = class_getInstanceSize(made);
            if (room < 256) room = 256;
            void* block = calloc(1, room);
            objc_constructInstance(made, block);
            const long alone = count(block);
            const uint32_t old = bridge.handleFor(block);
            const long taken = count(block) - alone;
            bridge.sweepTransientHandles();
            if (!old || bridge.objectFor(old) != block || taken != 2 || count(block) != alone) {
                printf("  the animation was not held for a turn: handle %#x, %ld taken, "
                       "%ld left\n", old, taken, count(block) - alone);
                return 1;
            }
            if (shape == "plain" || shape == "signed") {
                // Eight slots, each a function, as a vtable's are.
                static void* slots[8];
                for (void*& slot : slots) slot = reinterpret_cast<void*>(+[] {});
                const uintptr_t word =
                    reinterpret_cast<uintptr_t>(slots) | (shape == "signed" ? 1u : 0u);
                memcpy(block, &word, sizeof word);
                const uint32_t first = bridge.handleFor(block);
                const uint32_t second = bridge.handleFor(block);
                bridge.sweepTransientHandles();
                uintptr_t after = 0;
                memcpy(&after, block, sizeof after);
                say("a block that is no object, where an animation given back was, crosses twice",
                    "yes");
                say("...its first word as it was after the end of that turn", yes(after == word));
                say("...under a handle of its own, the same both times, which names it",
                    yes(first && first == second && first != old &&
                        bridge.objectFor(first) == block));
                say("...whose word names no class", yes(first && memory.read<uint32_t>(first) == 0));
                say("...and the animation's handle names nothing",
                    yes(bridge.objectFor(old) == nullptr));
                return 0;
            }
            if (shape == "object" || shape == "subclass") {
                const bool below = shape == "subclass";
                Class other = objc_allocateClassPair(below ? made : objc_getClass("NSObject"),
                                                     "Ios32ProbeStaleOther", 0);
                objc_registerClassPair(other);
                object_setClass((id)block, other);
                const uint32_t first = bridge.handleFor(block);
                const uint32_t second = bridge.handleFor(block);
                const long again = count(block) - alone;
                bridge.sweepTransientHandles();
                const long kept = count(block) - alone;
                if (below) {
                    say("references taken again to an animation now of a class below its own",
                        std::to_string(again));
                    say("...and left after the end of the turn, which gives them back",
                        std::to_string(kept));
                    say("...under the handle it had, which still names it",
                        yes(first == old && second == old && bridge.objectFor(old) == block));
                    return 0;
                }
                say("references taken to an object of another class where the animation was",
                    std::to_string(again));
                say("...and left after the end of the turn, which gives any object's back",
                    std::to_string(kept));
                say("...under a handle of its own, the same both times, which names it",
                    yes(first && first == second && first != old &&
                        bridge.objectFor(first) == block));
                say("...whose word names its class",
                    yes(first && memory.read<uint32_t>(first) == bridge.handleFor((void*)other)));
                say("...and the animation's handle names nothing",
                    yes(bridge.objectFor(old) == nullptr));
                return 0;
            }
            printf("  --staleentry takes plain, signed, object or subclass\n");
            return 1;
        }
        if (do_dyinghandle) {
            hdr("an object handed over while it is deallocating, at the end of the turn");
            // The handle table takes two references to what the guest is
            // handed, and for an animation it gives them back at the end of
            // the main thread's turn (see heldForATurn). -retain sent to an
            // object that is deallocating takes nothing, and the table wrote
            // its two down all the same: the end of the turn then released
            // twice what had never been retained, after the lock that kept
            // the object's reaper waiting was dropped -- on a block malloc
            // could have back by then.
            //
            // A guest's -dealloc is guest code, and self crosses with the
            // first send it makes. So here an animation of a class that
            // counts the releases reaching NSObject's is handed over from
            // inside its own -dealloc, and a turn is ended there: how many
            // releases the table sent it. Then the same for an animation the
            // table had given back at an earlier turn's end and is handed
            // again as it goes, for a class with a -retain of its own, and
            // for one that is alive, which is given back its two as before.
            dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY);
            Class animation_class = objc_getClass("CAAnimation");
            if (!animation_class) {
                printf("  no CAAnimation to ask\n");
                return 1;
            }
            using Make = void* (*)(void*, SEL);
            using Plain = void (*)(void*, SEL);
            static std::atomic<long> releases{0}, retains{0};
            static std::function<void(void*)> on_the_way_out;
            on_the_way_out = nullptr;
            auto subclass = [&](const char* name, bool own_retain) {
                Class made = objc_allocateClassPair(animation_class, name, 0);
                class_addMethod(made, sel_registerName("release"),
                                reinterpret_cast<IMP>(+[](void* self, SEL cmd) {
                                    ++releases;
                                    static const IMP up = class_getMethodImplementation(
                                        objc_getClass("CAAnimation"), sel_registerName("release"));
                                    reinterpret_cast<Plain>(up)(self, cmd);
                                }),
                                "Vv16@0:8");
                if (own_retain) {
                    class_addMethod(made, sel_registerName("retain"),
                                    reinterpret_cast<IMP>(+[](void* self, SEL cmd) -> void* {
                                        ++retains;
                                        static const IMP up = class_getMethodImplementation(
                                            objc_getClass("CAAnimation"),
                                            sel_registerName("retain"));
                                        return reinterpret_cast<Make>(up)(self, cmd);
                                    }),
                                    "@16@0:8");
                }
                class_addMethod(made, sel_registerName("dealloc"),
                                reinterpret_cast<IMP>(+[](void* self, SEL cmd) {
                                    if (on_the_way_out) on_the_way_out(self);
                                    static const IMP up = class_getMethodImplementation(
                                        objc_getClass("CAAnimation"), sel_registerName("dealloc"));
                                    reinterpret_cast<Plain>(up)(self, cmd);
                                }),
                                "v16@0:8");
                objc_registerClassPair(made);
                return made;
            };
            Class counted = subclass("Ios32ProbeDyingAnimation", false);
            Class counting = subclass("Ios32ProbeCountingAnimation", true);
            auto make = [&](Class cls) {
                return reinterpret_cast<Make>(objc_msgSend)(
                    reinterpret_cast<Make>(objc_msgSend)((void*)cls, sel_registerName("alloc")),
                    sel_registerName("init"));
            };
            auto let_go = [&](void* obj) {
                reinterpret_cast<Plain>(objc_msgSend)(obj, sel_registerName("release"));
            };
            auto say = [](const std::string& label, const std::string& v) {
                printf("  %-74s  %s\n", label.c_str(), v.c_str());
            };
            auto yes = [](bool v) { return std::string(v ? "yes" : "no"); };
            // The end of a turn, and the releases it sent.
            auto end_of_turn = [&] {
                const long before = releases;
                bridge.sweepTransientHandles();
                return releases - before;
            };

            // Alive: handed over, and the turn ends.
            {
                void* live = make(counted);
                const uint32_t handle = bridge.handleFor(live);
                say("releases given back to a live animation at the end of its turn",
                    std::to_string(end_of_turn()));
                say("...and none at the end of the next", std::to_string(end_of_turn()));
                // Handed over again, it is taken again and given back again.
                const bool same = bridge.handleFor(live) == handle;
                say("...handed over again, given back at the end of that turn",
                    std::to_string(end_of_turn()));
                say("...under the handle it had, which still names it",
                    yes(same && bridge.objectFor(handle) == live));
                let_go(live);
                say("...and names nothing once it has gone",
                    yes(bridge.objectFor(handle) == nullptr));
            }
            // First handed over inside its own -dealloc, the turn ending there.
            auto dying = [&](Class cls, bool handed_before) {
                void* obj = make(cls);
                uint32_t before_handle = 0;
                if (handed_before) {
                    before_handle = bridge.handleFor(obj);
                    end_of_turn();
                }
                long given = -1;
                uint32_t handle = 0;
                bool named = false;
                on_the_way_out = [&](void* self) {
                    handle = bridge.handleFor(self);
                    named = handle && bridge.objectFor(handle) == self;
                    given = end_of_turn();
                    // And a turn after that one, while it is still going.
                    given += end_of_turn();
                };
                let_go(obj);
                on_the_way_out = nullptr;
                struct {
                    long given;
                    bool named, same, emptied;
                } r{given, named, !handed_before || handle == before_handle,
                    handle && bridge.objectFor(handle) == nullptr};
                return r;
            };
            {
                const auto r = dying(counted, false);
                say("releases given back to an animation first handed over in its -dealloc",
                    std::to_string(r.given));
                say("...which had a handle that named it there", yes(r.named));
                say("...and names nothing once it has gone", yes(r.emptied));
            }
            {
                const auto r = dying(counted, true);
                say("releases given back to one given back before and handed again in -dealloc",
                    std::to_string(r.given));
                say("...which had the handle it had before", yes(r.named && r.same));
                say("...and names nothing once it has gone", yes(r.emptied));
            }
            {
                const long retained = retains;
                const auto r = dying(counting, false);
                say("releases given back to one with a -retain of its own, handed in -dealloc",
                    std::to_string(r.given));
                say("...whose -retain was not sent as it went", yes(retains == retained));
                say("...and names nothing once it has gone", yes(r.emptied));
                // Alive, that class is retained through its own -retain, twice.
                void* live = make(counting);
                const long was = retains;
                bridge.handleFor(live);
                say("a live one of that class is retained through its own -retain",
                    std::to_string(retains - was) + " times");
                say("...and given back at the end of its turn", std::to_string(end_of_turn()));
                let_go(live);
            }
            // A thousand of them, each going at the end of a turn of its own:
            // the process is still here to say so.
            {
                long given = 0;
                on_the_way_out = [&](void* self) {
                    bridge.handleFor(self);
                    given += end_of_turn();
                };
                for (int i = 0; i < 1000; ++i) let_go(make(counted));
                on_the_way_out = nullptr;
                say("releases given back to a thousand handed over as they went",
                    std::to_string(given));
            }
            // What CoreFoundation counts is tried through CoreFoundation, and
            // a type that keeps its own count -- a data provider's is
            // CoreGraphics' -- cannot be tried at all: alive, it says it
            // could not be retained and that it is deallocating. Both are
            // held twice, as they were.
            {
                static char bytes[64];
                CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
                CGDataProviderRef provider =
                    CGDataProviderCreateWithData(nullptr, bytes, sizeof bytes, nullptr);
                CGImageRef image =
                    CGImageCreate(4, 4, 8, 32, 16, space, kCGImageAlphaNoneSkipLast, provider,
                                  nullptr, false, kCGRenderingIntentDefault);
                CFMutableStringRef text = CFStringCreateMutable(nullptr, 0);
                auto taken = [&](CFTypeRef obj) {
                    const CFIndex before = CFGetRetainCount(obj);
                    const uint32_t handle = bridge.handleFor((void*)obj);
                    const CFIndex after = CFGetRetainCount(obj);
                    end_of_turn();
                    return std::to_string(handle && bridge.objectFor(handle) == obj
                                              ? after - before : -1);
                };
                say("references the table takes to a live image", taken(image));
                say("...to a live string", taken(text));
                say("...and to a live data provider, which counts for itself", taken(provider));
            }
            // And the latest an object can be handed over: from the -dealloc of
            // something it held by association, which the runtime lets go of
            // after the object's own -dealloc has run to NSObject's. Nothing
            // is taken then either. The reaper is an association too, and one
            // made this late is never taken off, so nothing empties this
            // entry: said, not compared.
            {
                static std::function<void()> held_goes;
                Class holder = objc_allocateClassPair(objc_getClass("NSObject"),
                                                      "Ios32ProbeHeldByTheDying", 0);
                class_addMethod(holder, sel_registerName("dealloc"),
                                reinterpret_cast<IMP>(+[](void* self, SEL cmd) {
                                    if (held_goes) held_goes();
                                    static const IMP up = class_getMethodImplementation(
                                        objc_getClass("NSObject"), sel_registerName("dealloc"));
                                    reinterpret_cast<Plain>(up)(self, cmd);
                                }),
                                "v16@0:8");
                objc_registerClassPair(holder);
                void* owner = make(counted);
                void* held = make(holder);
                static const char key = 0;
                objc_setAssociatedObject((id)owner, &key, (id)held, OBJC_ASSOCIATION_RETAIN);
                let_go(held);
                uint32_t handle = 0;
                long given = -1;
                held_goes = [&] {
                    handle = bridge.handleFor(owner);
                    given = end_of_turn();
                };
                let_go(owner);
                held_goes = nullptr;
                say("releases given back to one handed over as what it held by association went",
                    std::to_string(given));
                printf("note: that one's handle %s once it has gone\n",
                       bridge.objectFor(handle) ? "still names its address" : "names nothing");
            }
            return 0;
        }

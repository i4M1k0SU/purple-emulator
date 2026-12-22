// Part of core/host/m32run.cpp: main's probes --callslices, --nocopy, --libm and --dataconst.
        // Which callback slice each call takes. A thread's nested call has to
        // stand below the one it was made from, as a deeper frame does on a
        // device, or a collector scanning from its sp up misses its caller's
        // frames: a KrollContext thread nested seven deep, the third
        // level went two slices *above* the second, and TiCore freed the
        // bytecode of the script the outer level was running.
        if (do_callslices) {
            hdr("callback slices");
            auto chain = [](uint64_t& held, bool main, int levels, std::vector<int>& got) {
                int deepest = -1;
                for (int n = 0; n < levels; ++n) {
                    const int s = ObjCBridge::pickCallSlot(held, main, main ? -1 : deepest);
                    got.push_back(s);
                    if (s < 0) break;
                    held |= uint64_t(1) << s;
                    deepest = std::max(deepest, s);
                }
            };
            auto say = [](const char* what, const std::vector<int>& got) {
                bool below = true;
                printf("  %s:", what);
                for (size_t k = 0; k < got.size(); ++k) {
                    printf(" %d", got[k]);
                    if (k && got[k] <= got[k - 1]) below = false;
                }
                printf(" (%s)\n", below ? "each below the last" : "NOT each below the last");
            };
            {
                uint64_t held = 0;
                std::vector<int> w;
                chain(held, false, 8, w);
                say("a worker nesting eight deep", w);
            }
            {
                // Two workers, each nesting, and the main thread under its own
                // three: none of them may stand above its caller.
                uint64_t held = 0;
                std::vector<int> a, b, m;
                chain(held, false, 4, a);
                chain(held, false, 4, b);
                chain(held, true, 3, m);
                say("worker one, four deep", a);
                say("worker two, four deep after it", b);
                say("the main thread, three deep", m);
            }
            {
                // Every outer call the other threads can make at once, and
                // then the main thread: the lowest slices are its own, so it
                // still has them, eight deep. They used to be anybody's, and
                // sixty-three parked operations left the main thread's
                // display link refused for the rest of the run.
                uint64_t held = 0;
                int workers = 0;
                for (;;) {
                    const int s = ObjCBridge::pickCallSlot(held, false, -1);
                    if (s < 0) break;
                    held |= uint64_t(1) << s;
                    ++workers;
                }
                printf("  outer calls from other threads until none is left: %d\n", workers);
                std::vector<int> m;
                chain(held, true, 8, m);
                say("the main thread after them, eight deep", m);
            }
            {
                // And what the call after the last one does. More threads than
                // there are slices for them each make one call into the guest
                // that waits with the turn given up -- on a semaphore nobody
                // has signalled -- so every slice a thread may take is held
                // by a waiting call when the rest arrive. Those wait for a
                // slice; the main thread then signals once for each, the
                // calls return, and the ones without a slice take their turn.
                // A call with no slice used to be dropped: "guest re-entry
                // too deep", and the block it was never ran.
                //
                // What the semaphore answers each call is not the question. A
                // thread with a guest context of its own parks until its
                // signal, and there are only kMaxAdoptedContexts of those; the
                // rest wait as the main context does, a quarter of a second
                // with the turn handed round, and are answered a timeout.
                // Either way the call holds its slice while the others
                // arrive.
                const uint32_t wait = loader.trapForSymbol("_dispatch_semaphore_wait");
                constexpr uint32_t kScratch = 0xC0780000u, kSpan = 0x8000u;
                std::string perr;
                if (!wait || !memory.mapRange(kScratch, kSpan, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    printf("  no room for the threaded step: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(kScratch), 0, kSpan);
                Interpreter probe(img, memory, loader);
                auto shim = [&](const char* sym, uint32_t a0, uint32_t a1, uint32_t a2 = 0,
                                uint32_t a3 = 0) -> uint32_t {
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().r[0] = a0;
                    probe.cpu().r[1] = a1;
                    probe.cpu().r[2] = a2;
                    probe.cpu().r[3] = a3;
                    probe.cpu().sp() = kScratch + 0x7000;
                    probe.cpu().lr() = 0;
                    const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                    if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0;
                    return probe.cpu().r[0];
                };
                const uint32_t sem = shim("_dispatch_semaphore_create", 0, 0);
                // Twenty seconds from now, so that this ends either way.
                const uint32_t lo = shim("_dispatch_time", 0, 0, 0xA817C800u, 4);
                const uint32_t hi = probe.cpu().r[1];
                constexpr int kThreads = 60;
                std::atomic<int> completed{0}, refused{0}, started{0};
                std::mutex said;
                std::string first_refusal;
                const uint64_t waits0 = bridge.callSlotWaitsForProbe();
                std::vector<std::thread> threads;
                for (int n = 0; n < kThreads; ++n) {
                    threads.emplace_back([&] {
                        armFaultStack();
                        const bool own = bridge.adoptCallbackContext();
                        {
                            GuestTurn turn(bridge, 60.0);
                            ++started;
                            uint64_t answered = UINT64_MAX;
                            std::string why;
                            if (!turn.held() ||
                                !bridge.callGuest(wait, {sem, lo, hi}, {}, &answered, &why)) {
                                ++refused;
                                std::lock_guard<std::mutex> g(said);
                                if (first_refusal.empty())
                                    first_refusal = turn.held() ? why : "no turn";
                            } else {
                                ++completed;
                            }
                        }
                        if (own) bridge.releaseGuestContext();
                    });
                }
                // Until every thread has been in, and then long enough for
                // the last of them to be parked or waiting.
                for (int i = 0; i < 5000 && started.load() < kThreads; ++i) usleep(1000);
                usleep(300000);
                const uint64_t waited = bridge.callSlotWaitsForProbe() - waits0;
                for (int n = 0; n < kThreads; ++n) {
                    GuestTurn turn(bridge, 30.0);
                    if (!turn.held()) break;
                    shim("_dispatch_semaphore_signal", sem, 0);
                }
                for (std::thread& t : threads) t.join();
                printf("  %d threads, one waiting call each: %d completed, %d refused\n",
                       kThreads, completed.load(), refused.load());
                printf("  ...calls that waited for a slice: %s\n", waited ? "some" : "none");
                if (!first_refusal.empty())
                    printf("  ...the first refusal: %s\n", first_refusal.c_str());
            }
        }

        if (do_coredata) {
            hdr("a seed store an old Core Data wrote");
            if (!coredata_args.empty()) return ios32CoreDataSeedReplay(bridge, coredata_args);
            return ios32CoreDataSeedProbe(bridge);
        }

        if (do_nocopy) {
            hdr("data over guest memory");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50021000u;
            std::string perr;
            if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 4096);
            probe.cpu().sp() = scratch + 4096 - 64;

            uint32_t send = UINT32_MAX;
            for (size_t i = 0; i < loader.imports().size(); ++i) {
                if (loader.imports()[i].symbol == "_objc_msgSend")
                    send = (uint32_t)i;
            }
            if (send == UINT32_MAX) {
                printf("  this app does not import objc_msgSend\n");
                return 1;
            }

            // The bytes the guest is lending. A pattern rather than zeros, so
            // that "the object has the guest's bytes" is a real answer and not
            // one an untouched page would give too.
            const uint32_t buf = scratch + 0x100;
            const uint32_t len = 16;
            for (uint32_t i = 0; i < len; ++i)
                memory.write<uint8_t>(buf + i, (uint8_t)(0xC0 + i));

            // One case: a receiver, a selector, and the arguments a caller
            // would have left in r2, r3 and on the stack.
            auto call = [&](const char* recv_class, bool alloc_first,
                            const char* sel, uint32_t a2, uint32_t a3,
                            const std::vector<uint32_t>& stack) -> uint32_t {
                Class cls = objc_getClass(recv_class);
                uint32_t recv = bridge.handleFor((void*)cls);
                if (alloc_first) {
                    probe.cpu().r[0] = recv;
                    probe.cpu().r[1] = bridge.guestSelector("alloc");
                    probe.cpu().lr() = 0;
                    if (!bridge.dispatch(probe, send).handled) return 0;
                    recv = probe.cpu().r[0];
                }
                probe.cpu().r[0] = recv;
                probe.cpu().r[1] = bridge.guestSelector(sel);
                probe.cpu().r[2] = a2;
                probe.cpu().r[3] = a3;
                for (size_t i = 0; i < stack.size(); ++i)
                    memory.write<uint32_t>(probe.cpu().sp() + (uint32_t)i * 4, stack[i]);
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, send);
                if (!br.handled) {
                    printf("  %s: \033[33m%s\033[0m\n", sel, br.error.c_str());
                    return 0;
                }
                return probe.cpu().r[0];
            };

            // ---- an IMP asked of a class is that class's method
            //
            // A guest that asks [NSObject instanceMethodForSelector:] and
            // branches to the answer means NSObject's own implementation,
            // whatever the receiver's class overrides -- a guest can call up
            // past its own override that way. NSObject's -description is
            // "<Class: 0x...>" where a string's is the string, so the two
            // say which one ran.
            {
                using Make = void* (*)(void*, SEL, const char*);
                void* str = reinterpret_cast<Make>(objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                    "not NSObject's description");
                const uint32_t sh = bridge.handleFor(str);
                const uint32_t desc_sel = bridge.guestSelector("description");
                const uint32_t imp = call("NSObject", false, "instanceMethodForSelector:",
                                          desc_sel, 0, {});
                const uint32_t idx = imp ? loader.importIndexForTrap(imp) : UINT32_MAX;
                std::string said = "(no IMP)";
                if (idx < loader.imports().size()) {
                    probe.cpu().r[0] = sh;
                    probe.cpu().r[1] = desc_sel;
                    probe.cpu().lr() = 0;
                    BridgeResult br = bridge.dispatch(probe, idx);
                    if (!br.handled) {
                        said = "refused: " + br.error;
                    } else if (void* d = bridge.objectFor(probe.cpu().r[0])) {
                        using Utf8 = const char* (*)(void*, SEL);
                        said = reinterpret_cast<Utf8>(objc_msgSend)(d, sel_registerName("UTF8String"));
                    }
                }
                printf("  NSObject's IMP for description says: %s\n",
                       said.rfind("<", 0) == 0 ? "NSObject's" : said.c_str());
            }

            // ---- a drained pool's -release is nothing
            //
            // A guest can send `[pool drain]; [pool release];` every frame.
            // The drain is the pool's end and its handle goes with it; the
            // release was refused as a send to a dead handle, which ended the
            // render loop after one frame.
            {
                const uint32_t pool = call("NSAutoreleasePool", true, "init", 0, 0, {});
                probe.cpu().r[0] = pool;
                probe.cpu().r[1] = bridge.guestSelector("drain");
                probe.cpu().lr() = 0;
                const bool drained = bridge.dispatch(probe, send).handled;
                probe.cpu().r[0] = pool;
                probe.cpu().r[1] = bridge.guestSelector("release");
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, send);
                printf("  a drained pool's -release: %s\n",
                       !pool || !drained ? "(no pool)"
                       : br.handled      ? "answered"
                                         : br.error.c_str());
            }

            // ---- a pool drained every frame and never released
            //
            // A render thread makes one pool before its loop and sends it
            // -drain at the end of each frame. The first is the pool's end;
            // each one after is a send to the handle that went with it, and
            // on a device the pool object was still there to take it. So are
            // -retain and -autorelease, until the -release -- after which
            // the handle is a dead one like any other.
            {
                const uint32_t pool = call("NSAutoreleasePool", true, "init", 0, 0, {});
                auto send_pool = [&](const char* name) {
                    probe.cpu().r[0] = pool;
                    probe.cpu().r[1] = bridge.guestSelector(name);
                    probe.cpu().lr() = 0;
                    BridgeResult br = bridge.dispatch(probe, send);
                    if (!br.handled) return std::string("refused");
                    // -retain answers the pool; the rest answer nothing a
                    // caller reads.
                    if (strcmp(name, "retain") != 0) return std::string("answered");
                    return std::string(probe.cpu().r[0] == pool ? "self" : "not self");
                };
                std::string said;
                for (const char* name : {"drain", "drain", "drain", "retain", "autorelease",
                                         "drain", "release", "drain"})
                    said += std::string(said.empty() ? "" : ", ") + name + " " +
                            (pool ? send_pool(name) : std::string("(no pool)"));
                printf("  one pool drained frame after frame: %s\n", said.c_str());
            }

            // ---- a negative capacity is no capacity
            //
            // A guest sizes a dictionary as a count less one with nothing
            // counted yet: -1, which widens to four billion and which CF
            // aborts on rather than reserve.
            {
                const uint32_t dict =
                    call("NSMutableDictionary", true, "initWithCapacity:", 0xffffffffu, 0, {});
                printf("  -initWithCapacity: with the guest's -1: %s\n",
                       dict ? "a dictionary" : "nothing");
            }
            // A corpse's -dealloc frees nothing: a guest instance taken apart
            // at teardown is window memory malloc never handed out, and UIKit
            // can still deliver a deferred -dealloc to it on the main queue.
            // Here the bytes are a static's; NSObject's -dealloc would free
            // them and abort the run.
            {
                alignas(16) static unsigned char not_malloced[64];
                *reinterpret_cast<Class*>(not_malloced) = objc_getClass("Ios32Corpse");
                using Dealloc = void (*)(void*, SEL);
                reinterpret_cast<Dealloc>(objc_msgSend)(not_malloced, sel_registerName("dealloc"));
                printf("  a corpse's -dealloc: %s\n",
                       *reinterpret_cast<Class*>(not_malloced) == objc_getClass("Ios32Corpse")
                           ? "frees nothing" : "changed it");
            }

            // ---- a send to an instance the guest freed reads no argument
            //
            // A freed instance's isa is the corpse class, and the corpse says
            // of any selector that it takes four objects. A guest sent one a
            // getter of no arguments, so the four were whatever its registers
            // and stack held -- one of them an audio queue's token, which is
            // an opaque token for something that is not an address -- and the
            // launcher ended in object_getClass. Here the token stands for a
            // pointer nothing is mapped at.
            const uint32_t stray =
                bridge.opaqueHandle(reinterpret_cast<const void*>(uintptr_t{0x40a0373c}));
            {
                const uint32_t dead = scratch + 0x400;
                memory.write<uint64_t>(dead,
                                    reinterpret_cast<uint64_t>(objc_getClass("Ios32Corpse")));
                memory.write<uint64_t>(dead + 8, 0);
                probe.cpu().r[0] = dead;
                probe.cpu().r[1] = bridge.guestSelector("ios32ProbeNobodyHasThis");
                probe.cpu().r[2] = stray;
                probe.cpu().r[3] = 0x3dc;
                memory.write<uint32_t>(probe.cpu().sp(), stray);
                memory.write<uint32_t>(probe.cpu().sp() + 4, scratch + 0x104);
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, send);
                printf("  an unknown selector sent to a freed instance, over stray words: %s\n",
                       !br.handled                              ? br.error.c_str()
                       : probe.cpu().r[0] || probe.cpu().r[1]   ? "answered, but not zero"
                                                                : "zero");
                // What the corpse does implement is answered as it was.
                probe.cpu().r[0] = dead;
                probe.cpu().r[1] = bridge.guestSelector("retain");
                probe.cpu().lr() = 0;
                br = bridge.dispatch(probe, send);
                printf("  -retain of it: %s\n",
                       !br.handled                  ? br.error.c_str()
                       : probe.cpu().r[0] == dead   ? "itself"
                                                    : "something else");
                // And through the entry point for a struct return, where the
                // caller's buffer is r0 and comes back as r0.
                const uint32_t stret_trap = loader.trapForSymbol("_objc_msgSend_stret");
                const uint32_t stret_send =
                    stret_trap ? loader.importIndexForTrap(stret_trap) : UINT32_MAX;
                if (stret_send == UINT32_MAX) {
                    printf("  ...and as a struct return: (this image imports no "
                           "objc_msgSend_stret)\n");
                } else {
                    const uint32_t out = scratch + 0x440;
                    probe.cpu().r[0] = out;
                    probe.cpu().r[1] = dead;
                    probe.cpu().r[2] = bridge.guestSelector("ios32ProbeNobodyHasThis");
                    probe.cpu().r[3] = stray;
                    probe.cpu().lr() = 0;
                    br = bridge.dispatch(probe, stret_send);
                    printf("  ...and as a struct return: %s\n",
                           !br.handled                ? br.error.c_str()
                           : probe.cpu().r[0] == out  ? "the caller's buffer"
                                                      : "something else");
                }
            }

            // ---- an opaque token where an object goes is not an object
            //
            // objectFor answers a token with the pointer it stands for, and
            // a host pointer was messageable whatever it was. To a receiver
            // that keeps nothing it is nil; a collection that retains what
            // it is given must not be handed it either.
            {
                const uint32_t obj = call("NSObject", true, "init", 0, 0, {});
                probe.cpu().r[0] = obj;
                probe.cpu().r[1] = bridge.guestSelector("isEqual:");
                probe.cpu().r[2] = stray;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, send);
                printf("  -isEqual: given an opaque token: %s\n",
                       !br.handled        ? br.error.c_str()
                       : probe.cpu().r[0] ? "yes"
                                          : "no");
                const uint32_t array = call("NSMutableArray", true, "init", 0, 0, {});
                probe.cpu().r[0] = array;
                probe.cpu().r[1] = bridge.guestSelector("containsObject:");
                probe.cpu().r[2] = stray;
                probe.cpu().lr() = 0;
                br = bridge.dispatch(probe, send);
                printf("  -containsObject: given one: %s\n",
                       !br.handled        ? br.error.c_str()
                       : probe.cpu().r[0] ? "yes"
                                          : "no");
                // A token for an object is still that object: a Protocol is
                // minted the same way, and a guest keeps one in an array.
                const uint32_t proto = bridge.opaqueHandle(objc_getProtocol("NSCopying"));
                probe.cpu().r[0] = array;
                probe.cpu().r[1] = bridge.guestSelector("addObject:");
                probe.cpu().r[2] = proto;
                probe.cpu().lr() = 0;
                const bool added = bridge.dispatch(probe, send).handled;
                probe.cpu().r[0] = array;
                probe.cpu().r[1] = bridge.guestSelector("containsObject:");
                probe.cpu().r[2] = proto;
                probe.cpu().lr() = 0;
                br = bridge.dispatch(probe, send);
                printf("  -containsObject: given a protocol's token it was given before: %s\n",
                       !added || !br.handled ? "(not sent)"
                       : probe.cpu().r[0]    ? "yes"
                                             : "no");
            }

            // ---- a small index path is a tagged pointer, and it is messaged
            //
            // FBAudienceNetwork builds index paths with
            // +indexPathWithIndexes:length: and compares them; the compare was
            // refused as a receiver with no class.
            {
                const uint32_t idx = scratch + 0x300;
                memory.write<uint32_t>(idx, 1);
                memory.write<uint32_t>(idx + 4, 2);
                memory.write<uint32_t>(idx + 8, 3);
                const uint32_t a = call("NSIndexPath", false, "indexPathWithIndexes:length:",
                                        idx, 2, {});
                const uint32_t b = call("NSIndexPath", false, "indexPathWithIndexes:length:",
                                        idx, 3, {});
                probe.cpu().r[0] = a;
                probe.cpu().r[1] = bridge.guestSelector("compare:");
                probe.cpu().r[2] = b;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, send);
                printf("  a tagged index path's -compare: %s %d\n",
                       br.handled ? "answered" : br.error.c_str(),
                       static_cast<int>(probe.cpu().r[0]));
                using DescFn = void* (*)(void*, SEL);
                using Utf8Fn = const char* (*)(void*, SEL);
                void* bo = bridge.objectFor(b);
                void* d = bo ? ((DescFn)(void*)objc_msgSend)(bo, sel_registerName("description"))
                             : nullptr;
                const char* text = d ? ((Utf8Fn)(void*)objc_msgSend)(d, sel_registerName("UTF8String"))
                                     : nullptr;
                const char* brace = text ? strchr(text, '{') : nullptr;
                printf("  an index path made from guest indexes: %s\n", brace ? brace : "(none)");
                // And read back into a guest buffer four bytes an index, with a
                // word after it that must not be written.
                const uint32_t out = scratch + 0x340;
                for (uint32_t i = 0; i < 4; ++i) memory.write<uint32_t>(out + i * 4, 0xEEEEEEEEu);
                probe.cpu().r[0] = b;
                probe.cpu().r[1] = bridge.guestSelector("getIndexes:");
                probe.cpu().r[2] = out;
                probe.cpu().lr() = 0;
                bridge.dispatch(probe, send);
                printf("  -getIndexes: into the guest: %u %u %u, after it %#x\n",
                       memory.read<uint32_t>(out), memory.read<uint32_t>(out + 4),
                       memory.read<uint32_t>(out + 8), memory.read<uint32_t>(out + 12));
                // An index set's: three of {2, 5, 7, 9} within [0, 8), with the
                // range written back as what is left of it.
                {
                    using SetFn = void* (*)(void*, SEL);
                    using AddFn = void (*)(void*, SEL, unsigned long);
                    void* set = ((SetFn)(void*)objc_msgSend)(
                        (void*)objc_getClass("NSMutableIndexSet"), sel_registerName("indexSet"));
                    for (unsigned long v : {2ul, 5ul, 7ul, 9ul})
                        ((AddFn)(void*)objc_msgSend)(set, sel_registerName("addIndex:"), v);
                    const uint32_t ibuf = scratch + 0x380, rng = scratch + 0x3a0;
                    for (uint32_t i = 0; i < 4; ++i) memory.write<uint32_t>(ibuf + i * 4, 0xEEEEEEEEu);
                    memory.write<uint32_t>(rng, 0);
                    memory.write<uint32_t>(rng + 4, 8);
                    probe.cpu().r[0] = bridge.handleFor(set);
                    probe.cpu().r[1] = bridge.guestSelector("getIndexes:maxCount:inIndexRange:");
                    probe.cpu().r[2] = ibuf;
                    probe.cpu().r[3] = 3;
                    memory.write<uint32_t>(probe.cpu().sp(), rng);
                    probe.cpu().lr() = 0;
                    bridge.dispatch(probe, send);
                    printf("  -getIndexes:maxCount:inIndexRange: gives %u: %u %u %u, after it %#x, "
                           "range left %u+%u\n",
                           probe.cpu().r[0], memory.read<uint32_t>(ibuf), memory.read<uint32_t>(ibuf + 4),
                           memory.read<uint32_t>(ibuf + 8), memory.read<uint32_t>(ibuf + 12),
                           memory.read<uint32_t>(rng), memory.read<uint32_t>(rng + 4));
                }
            }

            // ---- a coder's bytes are copied into the guest
            //
            // -decodeBytesForKey:returnedLength: and its unkeyed twin answer
            // an address and write the length through the caller's pointer.
            // The address has to be one the guest can read, holding the bytes
            // that were archived.
            {
                auto C = [](const char* n) { return (void*)objc_getClass(n); };
                auto S = [](const char* n) { return sel_registerName(n); };
                using Obj = void* (*)(void*, SEL);
                using Void = void (*)(void*, SEL);
                void* ar = reinterpret_cast<void* (*)(void*, SEL, bool)>(objc_msgSend)(
                    reinterpret_cast<Obj>(objc_msgSend)(C("NSKeyedArchiver"), S("alloc")),
                    S("initRequiringSecureCoding:"), false);
                const uint8_t keyed_bytes[5] = {0x4b, 0x45, 0x59, 0x45, 0x44};
                const uint8_t plain_bytes[3] = {0x70, 0x6c, 0x6e};
                void* k = reinterpret_cast<void* (*)(void*, SEL, const char*)>(objc_msgSend)(
                    C("NSString"), S("stringWithUTF8String:"), "k");
                reinterpret_cast<void (*)(void*, SEL, const void*, unsigned long, void*)>(
                    objc_msgSend)(ar, S("encodeBytes:length:forKey:"), keyed_bytes,
                                  sizeof keyed_bytes, k);
                reinterpret_cast<void (*)(void*, SEL, const void*, unsigned long)>(objc_msgSend)(
                    ar, S("encodeBytes:length:"), plain_bytes, sizeof plain_bytes);
                reinterpret_cast<Void>(objc_msgSend)(ar, S("finishEncoding"));
                void* encoded = reinterpret_cast<Obj>(objc_msgSend)(ar, S("encodedData"));
                void* un = reinterpret_cast<void* (*)(void*, SEL, void*, void**)>(objc_msgSend)(
                    reinterpret_cast<Obj>(objc_msgSend)(C("NSKeyedUnarchiver"), S("alloc")),
                    S("initForReadingFromData:error:"), encoded, nullptr);
                reinterpret_cast<void (*)(void*, SEL, bool)>(objc_msgSend)(
                    un, S("setRequiresSecureCoding:"), false);
                const uint32_t uh = bridge.handleFor((void*)un);
                const uint32_t length_at = scratch + 0x200;
                auto said = [&](const char* sel, uint32_t a2, uint32_t a3) {
                    memory.write<uint32_t>(length_at, 0xffffffffu);
                    probe.cpu().r[0] = uh;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = a2;
                    probe.cpu().r[3] = a3;
                    probe.cpu().lr() = 0;
                    if (!bridge.dispatch(probe, send).handled) return std::string("refused");
                    const uint32_t at = probe.cpu().r[0];
                    const uint32_t n = memory.read<uint32_t>(length_at);
                    if (!at || n > 64 || !memory.isMapped(at)) return std::string("not the guest's");
                    std::string text;
                    for (uint32_t i = 0; i < n; ++i) text.push_back((char)memory.read<uint8_t>(at + i));
                    return text;
                };
                printf("  decodeBytesForKey:returnedLength: gives the guest \"%s\"\n",
                       said("decodeBytesForKey:returnedLength:", bridge.handleFor(k),
                            length_at).c_str());
                printf("  decodeBytesWithReturnedLength: gives the guest \"%s\"\n",
                       said("decodeBytesWithReturnedLength:", length_at, 0).c_str());
                reinterpret_cast<Void>(objc_msgSend)(un, S("release"));
                reinterpret_cast<Void>(objc_msgSend)(ar, S("release"));
            }

            // ---- class_replaceMethod answers what it replaced
            //
            // An IMP, which a swizzler keeps to call the original through --
            // not whether it worked. A class's own framework method comes back
            // as a trap that calls the original; an inherited one, which is
            // added over rather than replaced, as NULL.
            {
                Class probe_cls = objc_getClass("Ios32ReplaceProbe");
                if (!probe_cls) {
                    probe_cls = objc_allocateClassPair(objc_getClass("NSObject"),
                                                      "Ios32ReplaceProbe", 0);
                    int (*seven)(void*, SEL) = [](void*, SEL) -> int { return 7; };
                    class_addMethod(probe_cls, sel_registerName("probeValue"),
                                    reinterpret_cast<IMP>(seven), "i16@0:8");
                    objc_registerClassPair(probe_cls);
                }
                uint32_t own = UINT32_MAX, inherited = UINT32_MAX;
                if (uint32_t trap = loader.trapForSymbol("_class_replaceMethod")) {
                    const uint32_t idx = loader.importIndexForTrap(trap);
                    auto replace = [&](const char* sel) -> uint32_t {
                        probe.cpu().r[0] = bridge.handleFor((void*)probe_cls);
                        probe.cpu().r[1] = bridge.guestSelector(sel);
                        probe.cpu().r[2] = 0;  // no replacement: only the answer is asked
                        probe.cpu().r[3] = 0;
                        probe.cpu().lr() = 0;
                        return idx < loader.imports().size() &&
                                       bridge.dispatch(probe, idx).handled
                                   ? probe.cpu().r[0] : UINT32_MAX;
                    };
                    own = replace("probeValue");
                    inherited = replace("description");
                }
                printf("  class_replaceMethod answers the class's own as a trap: %s, "
                       "an inherited one as NULL: %s\n",
                       own != UINT32_MAX && own > 1 && Loader::isTrap(own) ? "yes" : "no",
                       inherited == 0 ? "yes" : "no");
            }

            // ---- a dispatch class's +allocWithZone:, which Swift's overlay
            // makes and disposes of around every DispatchQueue(label:). The
            // host's libdispatch traps on retaining such an instance, so the
            // guest is given a placeholder, and disposing of it is nothing.
            {
                const uint32_t q = call("OS_dispatch_queue", false, "allocWithZone:", 0, 0, {});
                const bool placeholder =
                    q && bridge.objectFor(q) &&
                    strcmp(object_getClassName((id)bridge.objectFor(q)), "NSObject") == 0;
                bool disposed = false;
                if (uint32_t trap = loader.trapForSymbol("_object_dispose")) {
                    const uint32_t idx = loader.importIndexForTrap(trap);
                    probe.cpu().r[0] = q;
                    probe.cpu().lr() = 0;
                    disposed = idx < loader.imports().size() &&
                               bridge.dispatch(probe, idx).handled;
                }
                printf("  a dispatch class's alloc is a placeholder: %s, disposed of: %s\n",
                       placeholder ? "yes" : "no", disposed ? "yes" : "no");
            }

            // ---- an NSInvocation the guest fills in itself
            //
            // -[NSInvocation setArgument:atIndex:] takes a bare `void *` and
            // moves sizeof(the argument's own type) bytes through it, and
            // which type that is comes from the *invocation's* signature. A
            // guest word is four and an id is eight, so what Foundation read
            // was the guest's word with four bytes of guest memory it never
            // reserved on top -- and the word itself was a guest address
            // nothing had translated. A guest can put such a word into an
            // invocation and hand the invocation to +[NSTimer scheduledTimer-
            // WithTimeInterval:invocation:repeats:], and -retainArguments
            // sends objc_retain to it: `fault at 0x40002400, outside the
            // guest`, in objc_retain, which is above this bridge's boundary
            // and takes the launcher with the app.
            //
            // Driven exactly as the guest drives it: every step is a send
            // through the same door, with guest words in the registers.
            {
                const uint32_t sigcell = scratch + 0x200;
                const char* enc = "v16@0:4@8@12";   // -(void)f:(id)a g:(id)b
                memcpy(memory.host(sigcell + 0x40), enc, strlen(enc) + 1);
                const uint32_t sig =
                    call("NSMethodSignature", false, "signatureWithObjCTypes:",
                         sigcell + 0x40, 0, {});
                const uint32_t inv =
                    call("NSInvocation", false, "invocationWithMethodSignature:",
                         sig, 0, {});
                // An object the guest holds as a handle, and a raw guest
                // address in the next slot -- which is the shape that killed
                // the process. Both go in as four-byte cells, because that is
                // all a guest has.
                const uint32_t held = call("NSObject", true, "init", 0, 0, {});
                const uint32_t cell_a = scratch + 0x280;
                const uint32_t cell_b = scratch + 0x290;
                memory.write<uint32_t>(cell_a, held);
                memory.write<uint32_t>(cell_a + 4, 0xDEADBEEF);  // must not be read
                memory.write<uint32_t>(cell_b, 0x40002400);      // a guest address
                memory.write<uint32_t>(cell_b + 4, 0xDEADBEEF);
                call("NSInvocation", false, "setArgument:atIndex:", cell_a, 2, {});
                call("NSInvocation", false, "setArgument:atIndex:", cell_b, 3, {});
                // The receiver has to be the invocation, not the class: `call`
                // above builds a class receiver, so the two sends are made
                // again by hand with the handle the guest holds.
                auto to_inv = [&](const char* sel, uint32_t a2, uint32_t a3) {
                    probe.cpu().r[0] = inv;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = a2;
                    probe.cpu().r[3] = a3;
                    probe.cpu().lr() = 0;
                    return bridge.dispatch(probe, send).handled;
                };
                to_inv("setArgument:atIndex:", cell_a, 2);
                to_inv("setArgument:atIndex:", cell_b, 3);
                // What the framework will retain. Read back through the same
                // door, so the answer is in the guest's own words.
                const uint32_t out = scratch + 0x2A0;
                memory.write<uint32_t>(out, 0);
                to_inv("getArgument:atIndex:", out, 2);
                const uint32_t back_a = memory.read<uint32_t>(out);
                memory.write<uint32_t>(out, 0);
                to_inv("getArgument:atIndex:", out, 3);
                const uint32_t back_b = memory.read<uint32_t>(out);
                printf("  invocation arg2 in %#x out %#x (%s), "
                       "arg3 in 0x40002400 out %#x\n",
                       held, back_a, back_a == held ? "same handle" : "CHANGED",
                       back_b);
                // And what -retainArguments does with them, which is the call
                // that ended the process. Messaged through a cast; see below
                // for why this file cannot use bracket syntax.
                using VoidFn = void (*)(void*, SEL);
                void* inv_obj = bridge.objectFor(inv);
                printf("  retainArguments: ");
                    if (inv_obj) {
                    ((VoidFn)(void*)objc_msgSend)(
                        inv_obj, sel_registerName("retainArguments"));
                }
                printf("survived\n");

                // And its return value, which is the same bare `void *` with
                // the signature's return type deciding the width. One guest
                // reads the request its delegate answered on the main thread
                // with -getReturnValue: into a four-byte local, and
                // Foundation wrote a host pointer eight bytes wide there.
                const char* renc = "@8@0:4";        // -(id)f
                memcpy(memory.host(sigcell + 0x60), renc, strlen(renc) + 1);
                const uint32_t rsig =
                    call("NSMethodSignature", false, "signatureWithObjCTypes:",
                         sigcell + 0x60, 0, {});
                const uint32_t rinv =
                    call("NSInvocation", false, "invocationWithMethodSignature:",
                         rsig, 0, {});
                auto to_rinv = [&](const char* sel, uint32_t a2) {
                    probe.cpu().r[0] = rinv;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = a2;
                    probe.cpu().lr() = 0;
                    return bridge.dispatch(probe, send).handled;
                };
                to_rinv("setReturnValue:", cell_a);
                memory.write<uint32_t>(out, 0);
                memory.write<uint32_t>(out + 4, 0xDEADBEEF);   // the guest's next word
                to_rinv("getReturnValue:", out);
                const uint32_t back_r = memory.read<uint32_t>(out);
                printf("  invocation return in %#x out %#x (%s), the word after "
                       "it %#x\n",
                       held, back_r, back_r == held ? "same handle" : "CHANGED",
                       memory.read<uint32_t>(out + 4));
            }

            struct Case { const char* what; uint32_t handle; uint32_t want_len; };
            std::vector<Case> cases;
            cases.push_back({"dataWithBytesNoCopy:length:",
                             call("NSData", false, "dataWithBytesNoCopy:length:",
                                  buf, len, {}), len});
            cases.push_back({"dataWithBytesNoCopy:length:freeWhenDone:",
                             call("NSData", false,
                                  "dataWithBytesNoCopy:length:freeWhenDone:",
                                  buf, len, {1}), len});
            cases.push_back({"initWithBytesNoCopy:length:freeWhenDone:",
                             call("NSData", true,
                                  "initWithBytesNoCopy:length:freeWhenDone:",
                                  buf, len, {1}), len});
            // The length a guest actually passes: it reads an empty
            // pasteboard item, gets _NSZeroData back, asks its length and
            // hands the pointer over with that. This is the case that aborts:
            // for a real length Foundation keeps the pointer and would free it
            // at dealloc, which nothing here reaches, while for a zero length
            // it disposes of it there and then. Watched failing -- with the
            // guard above disabled the whole probe ends in SIGABRT here, and
            // the three cases above it print exactly as they do now.
            cases.push_back({"dataWithBytesNoCopy:length: with a zero length",
                             call("NSData", false, "dataWithBytesNoCopy:length:",
                                  buf, 0, {}), 0});

            // Messaged through a cast rather than with bracket syntax: this
            // file is C++, not Objective-C++, and `[x length]` there is a
            // lambda capture list.
            using LenFn = unsigned long (*)(void*, SEL);
            using StrFn = const char* (*)(void*, SEL);
            for (const Case& c : cases) {
                void* obj = bridge.objectFor(c.handle);
                unsigned long got =
                    obj ? ((LenFn)(void*)objc_msgSend)(obj, sel_registerName("length")) : 0;
                printf("  %s -> %s length %lu\n", c.what,
                       obj ? object_getClassName((id)obj) : "nil", got);
            }
            // And the string form, whose fourth argument is the encoding and
            // whose fifth is the flag.
            {
                const uint32_t sbuf = scratch + 0x200;
                const char* text = "guest";
                for (uint32_t i = 0; i < 5; ++i)
                    memory.write<uint8_t>(sbuf + i, (uint8_t)text[i]);
                uint32_t h = call("NSString", true,
                                  "initWithBytesNoCopy:length:encoding:freeWhenDone:",
                                  sbuf, 5, {4 /* NSUTF8StringEncoding */, 1});
                void* obj = bridge.objectFor(h);
                const char* text_back =
                    obj ? ((StrFn)(void*)objc_msgSend)(obj, sel_registerName("UTF8String"))
                        : nullptr;
                printf("  initWithBytesNoCopy:length:encoding:freeWhenDone: -> %s\n",
                       text_back ? text_back : "nil");
            }
            // And on NSMutableString's placeholder, which has to answer a
            // string that can be edited: FBAudienceNetwork builds one this way
            // and then sends it -replaceOccurrencesOfString:....
            {
                const uint32_t sbuf = scratch + 0x220;
                const char* text = "a-b";
                for (uint32_t i = 0; i < 3; ++i)
                    memory.write<uint8_t>(sbuf + i, (uint8_t)text[i]);
                uint32_t h = call("NSMutableString", true,
                                  "initWithBytesNoCopy:length:encoding:freeWhenDone:",
                                  sbuf, 3, {4 /* NSUTF8StringEncoding */, 1});
                void* obj = bridge.objectFor(h);
                using AppendFn = void (*)(void*, SEL, void*);
                using MakeFn = void* (*)(void*, SEL, const char*);
                bool edited = false;
                if (obj) {
                    void* tail = ((MakeFn)(void*)objc_msgSend)(
                        (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                        "-c");
                    // An Objective-C exception is a C++ one under this
                    // runtime, so an immutable string's raise lands here.
                    try {
                        ((AppendFn)(void*)objc_msgSend)(obj, sel_registerName("appendString:"), tail);
                        edited = true;
                    } catch (...) {
                    }
                }
                const char* text_back =
                    obj ? ((StrFn)(void*)objc_msgSend)(obj, sel_registerName("UTF8String"))
                        : nullptr;
                printf("  a mutable string from guest bytes: %s, %s\n",
                       text_back ? text_back : "nil", edited ? "editable" : "not editable");
            }
            // And the C-string form of 2.0, with no encoding and the free
            // as its third argument; a guest can make its strings this way.
            {
                const uint32_t sbuf = scratch + 0x240;
                const char* text = "dig it";
                for (uint32_t i = 0; i < 6; ++i)
                    memory.write<uint8_t>(sbuf + i, (uint8_t)text[i]);
                uint32_t h = call("NSString", true,
                                  "initWithCStringNoCopy:length:freeWhenDone:",
                                  sbuf, 6, {1});
                void* obj = bridge.objectFor(h);
                const char* text_back =
                    obj ? ((StrFn)(void*)objc_msgSend)(obj, sel_registerName("UTF8String"))
                        : nullptr;
                printf("  initWithCStringNoCopy:length:freeWhenDone: -> %s\n",
                       text_back ? text_back : "nil");
            }
            // A struct read and written through a pointer: an NSRange is two
            // words in the guest and two of eight bytes here, so the effective
            // range comes back narrowed and the word after it untouched.
            {
                using MakeFn = void* (*)(void*, SEL);
                using InitFn = void* (*)(void*, SEL, void*);
                struct Range64 { unsigned long location, length; };
                using AddFn = void (*)(void*, SEL, void*, void*, Range64);
                void* str = ((InitFn)(void*)objc_msgSend)(
                    ((MakeFn)(void*)objc_msgSend)((void*)objc_getClass("NSMutableAttributedString"),
                                                  sel_registerName("alloc")),
                    sel_registerName("initWithString:"),
                    ((void* (*)(void*, SEL, const char*))(void*)objc_msgSend)(
                        (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                        "abcdef"));
                void* key = ((void* (*)(void*, SEL, const char*))(void*)objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), "k");
                ((AddFn)(void*)objc_msgSend)(str, sel_registerName("addAttribute:value:range:"), key,
                                             key, Range64{2, 3});
                const uint32_t rng = scratch + 0x280;
                memory.write<uint32_t>(rng, 0xEEEEEEEEu);
                memory.write<uint32_t>(rng + 4, 0xEEEEEEEEu);
                memory.write<uint32_t>(rng + 8, 0xEEEEEEEEu);
                probe.cpu().r[0] = bridge.handleFor(str);
                probe.cpu().r[1] = bridge.guestSelector("attributesAtIndex:effectiveRange:");
                probe.cpu().r[2] = 3;
                probe.cpu().r[3] = rng;
                probe.cpu().lr() = 0;
                const uint32_t send_idx = loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                if (send_idx != UINT32_MAX) bridge.dispatch(probe, send_idx);
                printf("  an effective range through a pointer: %u+%u, after it %#x\n",
                       memory.read<uint32_t>(rng), memory.read<uint32_t>(rng + 4),
                       memory.read<uint32_t>(rng + 8));
            }
            // An object written back through an `NSDate **`: a guest's
            // date arithmetic can ask for the start of the day
            // this way and then hands both dates to
            // components:fromDate:toDate:options:.
            {
                auto on = [&](uint32_t recv, const char* sel, uint32_t a2,
                              uint32_t a3, const std::vector<uint32_t>& stack) {
                    probe.cpu().r[0] = recv;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = a2;
                    probe.cpu().r[3] = a3;
                    for (size_t i = 0; i < stack.size(); ++i)
                        memory.write<uint32_t>(probe.cpu().sp() + (uint32_t)i * 4, stack[i]);
                    probe.cpu().lr() = 0;
                    BridgeResult br = bridge.dispatch(probe, send);
                    if (!br.handled) {
                        printf("  %s: \033[33m%s\033[0m\n", sel, br.error.c_str());
                        return 0u;
                    }
                    return probe.cpu().r[0];
                };
                const uint32_t cal = call("NSCalendar", false, "currentCalendar", 0, 0, {});
                const uint32_t now = call("NSDate", false, "date", 0, 0, {});
                const uint32_t start = scratch + 0x300;
                memory.write<uint32_t>(start, 0);
                const uint32_t ok = on(cal, "rangeOfUnit:startDate:interval:forDate:",
                                       16 /* NSCalendarUnitDay */, start, {0, now});
                const uint32_t got = memory.read<uint32_t>(start);
                void* back = bridge.objectFor(got);
                printf("  rangeOfUnit:startDate:interval:forDate: answered %u and wrote "
                       "%s\n", ok,
                       back ? object_getClassName((id)back) : "a word that is no object");
            }
            // ---- a pointer to a real double is the guest's eight bytes
            //
            // `^d` spells a CGFloat * and a double * alike, and only the
            // selector's declaration says which. -[NSScanner scanDouble:] and
            // NSCalendar's NSTimeInterval * are doubles on both sides; each
            // is handed eight bytes of 0xA5 and a word of it after them, so a
            // value narrowed to a float shows as a float's bits beside
            // a5a5a5a5. The scan goes once through NSInvocation, which is
            // where any send with a `d` in it goes, and once as a super send,
            // which is the libffi path's, and on both into a double of which
            // only four bytes are mapped. A method under UIColor's
            // -getRed:green:blue:alpha:, made here, writes four CGFloats, and
            // the guest's four floats are still what it gets.
            {
                auto to = [&](uint32_t trap, uint32_t r0, const char* sel, uint32_t a2,
                              uint32_t a3, const std::vector<uint32_t>& stack) {
                    probe.cpu().r[0] = r0;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = a2;
                    probe.cpu().r[3] = a3;
                    for (size_t i = 0; i < stack.size(); ++i)
                        memory.write<uint32_t>(probe.cpu().sp() + (uint32_t)i * 4, stack[i]);
                    probe.cpu().lr() = 0;
                    BridgeResult br = bridge.dispatch(probe, trap);
                    if (!br.handled) {
                        printf("  %s: \033[33m%s\033[0m\n", sel, br.error.c_str());
                        return 0u;
                    }
                    return probe.cpu().r[0];
                };
                auto filled = [&](uint32_t at, uint32_t bytes) {
                    memset(memory.host(at), 0xA5, bytes);
                    return at;
                };
                auto words = [&](uint32_t at, int n) {
                    std::string s;
                    char w[16];
                    for (int k = 0; k < n; ++k) {
                        snprintf(w, sizeof w, "%s%08x", k ? " " : "",
                                 memory.read<uint32_t>(at + 4u * (uint32_t)k));
                        s += w;
                    }
                    return s;
                };
                using StrOf = void* (*)(void*, SEL, const char*);
                void* text = ((StrOf)(void*)objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                    "150.5");
                // 150.5 is 4062d000 as a double's high word and 43168000 as
                // a float.
                const uint32_t scanner = call("NSScanner", false, "scannerWithString:",
                                              bridge.handleFor(text), 0, {});
                const uint32_t scanned = filled(scratch + 0x500, 12);
                const uint32_t scan_ok = to(send, scanner, "scanDouble:", scanned, 0, {});
                printf("  scanDouble: of 150.5 answered %u and wrote %s\n", scan_ok,
                       words(scanned, 3).c_str());
                using ObjOf = void* (*)(void*, SEL, void*);
                auto fresh_scanner = [&] {
                    return ((ObjOf)(void*)objc_msgSend)((void*)objc_getClass("NSScanner"),
                                                        sel_registerName("scannerWithString:"),
                                                        text);
                };
                // And a double whose last four bytes run off the end of what
                // is mapped. Written through from this side, that ended the
                // host; it goes over as nil, which -scanDouble: takes as "skip
                // the number" and answers YES to, and the four bytes that are
                // mapped are left as they were. On a page of its own: the
                // scratch page has a neighbour above it, and a span runs on
                // through every region that abuts it.
                const uint32_t lone = 0xC0950000u;
                std::string lone_err;
                const bool lone_ok = !memory.isMapped(lone) && !memory.isMapped(lone + 4096) &&
                                     memory.mapRange(lone, 4096, kProtRead | kProtWrite, &lone_err) &&
                                     memory.commit(&lone_err);
                const uint32_t edge = lone + 4096 - 4;
                const char* const edge_is =
                    !lone_ok ? "no page of its own"
                    : memory.regionEnd(edge) < static_cast<uint64_t>(edge) + 8 ? "four bytes mapped"
                                                                               : "all eight mapped";
                memory.write<uint32_t>(edge, 0xA5A5A5A5u);
                const uint32_t edge_ok =
                    to(send, bridge.handleFor(fresh_scanner()), "scanDouble:", edge, 0, {});
                printf("  scanDouble: into a double off the end of memory (%s) answered %u and "
                       "left %08x\n", edge_is, edge_ok, memory.read<uint32_t>(edge));
                uint32_t super2 = UINT32_MAX;
                for (size_t i = 0; i < loader.imports().size(); ++i) {
                    if (loader.imports()[i].symbol == "_objc_msgSendSuper2") super2 = (uint32_t)i;
                }
                void* scanner_obj = bridge.objectFor(scanner);
                if (super2 == UINT32_MAX || !scanner_obj) {
                    printf("  scanDouble: of 150.5 sent to super: (no objc_msgSendSuper2)\n");
                } else {
                    // A class below the scanner's, so that a super send from
                    // one of its methods starts at the scanner's own.
                    Class below = objc_allocateClassPair(object_getClass((id)scanner_obj),
                                                         "Ios32ProbeScannerBelow", 0);
                    if (below) objc_registerClassPair(below);
                    else below = objc_getClass("Ios32ProbeScannerBelow");
                    const uint32_t again = filled(scratch + 0x520, 12);
                    const uint32_t sup = scratch + 0x5e0;
                    memory.write<uint32_t>(sup, bridge.handleFor(fresh_scanner()));
                    memory.write<uint32_t>(sup + 4, bridge.handleFor((void*)below));
                    const uint32_t super_ok = to(super2, sup, "scanDouble:", again, 0, {});
                    printf("  scanDouble: of 150.5 sent to super answered %u and wrote %s\n",
                           super_ok,
                           words(again, 3).c_str());
                    memory.write<uint32_t>(sup, bridge.handleFor(fresh_scanner()));
                    memory.write<uint32_t>(edge, 0xA5A5A5A5u);
                    const uint32_t super_edge_ok = to(super2, sup, "scanDouble:", edge, 0, {});
                    printf("  scanDouble: into a double off the end of memory (%s) sent to super "
                           "answered %u and left %08x\n",
                           edge_is, super_edge_ok, memory.read<uint32_t>(edge));
                }
                // A day's length, of a day in the middle of January -- no
                // time zone moves its clocks then -- so 86400, which is
                // 40f51800 as a double's high word and 47a8c000 as a float.
                using DateOf = void* (*)(void*, SEL, double);
                void* january = ((DateOf)(void*)objc_msgSend)(
                    (void*)objc_getClass("NSDate"),
                    sel_registerName("dateWithTimeIntervalSinceReferenceDate:"), 790000000.0);
                const uint32_t cal = call("NSCalendar", false, "currentCalendar", 0, 0, {});
                const uint32_t start = scratch + 0x538;
                memory.write<uint32_t>(start, 0);
                const uint32_t length = filled(scratch + 0x540, 12);
                const uint32_t day = to(send, cal, "rangeOfUnit:startDate:interval:forDate:",
                                        16 /* NSCalendarUnitDay */, start,
                                        {length, bridge.handleFor(january)});
                printf("  rangeOfUnit:startDate:interval:forDate: of a day answered %u and "
                       "wrote %s\n", day, words(length, 3).c_str());
                // Four CGFloats, 0.25, 0.5, 0.75 and 1, written as a UIColor
                // writes them.
                Class colour = objc_getClass("Ios32ProbeColour");
                if (!colour) {
                    colour = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32ProbeColour", 0);
                    using Rgba = BOOL (*)(void*, SEL, CGFloat*, CGFloat*, CGFloat*, CGFloat*);
                    Rgba rgba = +[](void*, SEL, CGFloat* r, CGFloat* g, CGFloat* b,
                                    CGFloat* a) -> BOOL {
                        if (r) *r = 0.25;
                        if (g) *g = 0.5;
                        if (b) *b = 0.75;
                        if (a) *a = 1.0;
                        return YES;
                    };
                    class_addMethod(colour, sel_registerName("getRed:green:blue:alpha:"),
                                    reinterpret_cast<IMP>(rgba), "B48@0:8^d16^d24^d32^d40");
                    objc_registerClassPair(colour);
                }
                using Make = void* (*)(void*, SEL);
                const uint32_t paint = bridge.handleFor(((Make)(void*)objc_msgSend)(
                    ((Make)(void*)objc_msgSend)((void*)colour, sel_registerName("alloc")),
                    sel_registerName("init")));
                const uint32_t parts = filled(scratch + 0x560, 20);
                const uint32_t got = to(send, paint, "getRed:green:blue:alpha:", parts, parts + 4,
                                        {parts + 8, parts + 12});
                printf("  getRed:green:blue:alpha: answered %u and wrote %s\n", got,
                       words(parts, 5).c_str());
            }
            // An NSString written back through `NSString **`, the way JSONModel
            // reads a property's type out of its attribute string with
            // NSScanner: "Tf,N,Vydpi" scanned past the T and up to the comma.
            {
                auto on = [&](uint32_t recv, const char* sel, uint32_t a2,
                              uint32_t a3) {
                    probe.cpu().r[0] = recv;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = a2;
                    probe.cpu().r[3] = a3;
                    probe.cpu().lr() = 0;
                    BridgeResult br = bridge.dispatch(probe, send);
                    if (!br.handled) {
                        printf("  %s: \033[33m%s\033[0m\n", sel, br.error.c_str());
                        return 0u;
                    }
                    return probe.cpu().r[0];
                };
                using StrOf = void* (*)(void*, SEL, const char*);
                void* attrs = ((StrOf)(void*)objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                    "Tf,N,Vydpi");
                void* comma = ((StrOf)(void*)objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                    ",");
                void* t = ((StrOf)(void*)objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), "T");
                using SetOf = void* (*)(void*, SEL, void*);
                void* set = ((SetOf)(void*)objc_msgSend)(
                    (void*)objc_getClass("NSCharacterSet"),
                    sel_registerName("characterSetWithCharactersInString:"), comma);
                const uint32_t scanner = call("NSScanner", false, "scannerWithString:",
                                              bridge.handleFor(attrs), 0, {});
                on(scanner, "scanString:intoString:", bridge.handleFor(t), 0);
                const uint32_t into = scratch + 0x320;
                memory.write<uint32_t>(into, 0);
                const uint32_t ok = on(scanner, "scanUpToCharactersFromSet:intoString:",
                                       bridge.handleFor(set), into);
                void* got = bridge.objectFor(memory.read<uint32_t>(into));
                using Utf8 = const char* (*)(void*, SEL);
                printf("  scanUpToCharactersFromSet:intoString: answered %u and wrote \"%s\"\n", ok,
                       got ? ((Utf8)(void*)objc_msgSend)(got, sel_registerName("UTF8String")) : "(nothing)");
            }
            // The guest's own bytes, after every one of those has taken
            // ownership of them: unchanged, and still the guest's to read.
            bool intact = true;
            for (uint32_t i = 0; i < len; ++i)
                if (memory.read<uint8_t>(buf + i) != (uint8_t)(0xC0 + i)) intact = false;
            printf("  the guest's buffer is %s\n", intact ? "intact" : "CLOBBERED");
            // A method signature's return width, which a guest measures in its
            // own sizes: Titanium keeps a factory's answer only when it is 4.
            {
                auto length = [&](uint32_t sig) -> uint32_t {
                    if (!sig) return 0xFFFFFFFFu;
                    probe.cpu().r[0] = sig;
                    probe.cpu().r[1] = bridge.guestSelector("methodReturnLength");
                    probe.cpu().lr() = 0;
                    if (!bridge.dispatch(probe, send).handled) return 0xFFFFFFFFu;
                    return probe.cpu().r[0];
                };
                const uint32_t len = length(call("NSObject", false,
                                                 "instanceMethodSignatureForSelector:",
                                                 bridge.guestSelector("description"), 0, {}));
                const uint32_t vlen = length(call("NSObject", false,
                                                  "instanceMethodSignatureForSelector:",
                                                  bridge.guestSelector("dealloc"), 0, {}));
                printf("  methodReturnLength of an object return: %u, of a void one: %u\n", len,
                       vlen);
            }
            // An ordered set made from an array, which the Foundation of the era
            // read with -count and -getObjects:range: and today's refuses.
            {
                const void* vals[] = {CFSTR("a"), CFSTR("b"), CFSTR("c")};
                CFArrayRef three = CFArrayCreate(nullptr, vals, 3, &kCFTypeArrayCallBacks);
                const uint32_t set = call("NSMutableOrderedSet", true, "initWithOrderedSet:",
                                          bridge.handleFor((void*)three), 0, {});
                void* got = bridge.objectFor(set);
                using Count = unsigned long (*)(void*, SEL);
                if (got) {
                    printf("  initWithOrderedSet: given an array: %lu members\n",
                           ((Count)(void*)objc_msgSend)(got, sel_registerName("count")));
                } else {
                    printf("  initWithOrderedSet: given an array: refused\n");
                }
            }
            // The variadic -initWithObjects:, which NSSet and NSOrderedSet
            // answer as well as NSArray: what comes back is the kind alloc's
            // placeholder was for. A guest made an ordered set so and
            // was handed an array.
            {
                const uint32_t a = bridge.handleFor((void*)CFSTR("a"));
                const uint32_t b = bridge.handleFor((void*)CFSTR("b"));
                for (const char* cls : {"NSMutableOrderedSet", "NSMutableSet", "NSMutableArray"}) {
                    const uint32_t made = call(cls, true, "initWithObjects:", a, b, {0});
                    void* got = bridge.objectFor(made);
                    using Is = bool (*)(void*, SEL, Class);
                    printf("  [[%s alloc] initWithObjects:a, b, nil]: %s\n", cls,
                           !got ? "nothing"
                           : ((Is)(void*)objc_msgSend)(got, sel_registerName("isKindOfClass:"),
                                                       objc_getClass(cls))
                               ? "a kind of it"
                               : object_getClassName((id)got));
                }
            }
            // ES 1.1's paletted textures, which neither backend has a format
            // for: a guest can upload its map pieces as PALETTE8_R5_G6_B5.
            {
                std::vector<uint8_t> p4(16 * 4 + 2);
                for (int i = 0; i < 16; ++i) {
                    p4[i * 4] = uint8_t(i * 16);
                    p4[i * 4 + 1] = uint8_t(255 - i * 16);
                    p4[i * 4 + 2] = uint8_t(i);
                    p4[i * 4 + 3] = uint8_t(200 + i);
                }
                p4[64] = 0x12;
                p4[65] = 0xF0;
                std::vector<std::vector<uint8_t>> lv;
                const bool ok4 = expandPalettedTexture(0x8B91, 0, 3, 1, p4.data(), p4.size(), &lv);
                printf("  PALETTE4_RGBA8 3x1:");
                for (size_t t = 0; ok4 && t < 3; ++t)
                    printf(" %u,%u,%u,%u", lv[0][t * 4], lv[0][t * 4 + 1], lv[0][t * 4 + 2],
                           lv[0][t * 4 + 3]);
                printf("%s\n", ok4 ? "" : " refused");
                std::vector<uint8_t> p8(256 * 2 + 4 + 1, 0);
                auto entry = [&](int i, unsigned v) {
                    p8[i * 2] = uint8_t(v);
                    p8[i * 2 + 1] = uint8_t(v >> 8);
                };
                entry(7, 0xF800);
                entry(9, 0x07E0);
                entry(3, 0x001F);
                const uint8_t idx[] = {7, 9, 3, 7, 9};
                memcpy(&p8[512], idx, 5);
                const bool ok8 = expandPalettedTexture(0x8B97, -1, 2, 2, p8.data(), p8.size(), &lv);
                printf("  PALETTE8_R5_G6_B5 2x2 with its 1x1: %zu levels;", ok8 ? lv.size() : 0);
                if (ok8 && lv.size() == 2)
                    printf(" %u,%u,%u,%u then %u,%u,%u,%u, and %u,%u,%u,%u", lv[0][0], lv[0][1],
                           lv[0][2], lv[0][3], lv[0][8], lv[0][9], lv[0][10], lv[0][11],
                           lv[1][0], lv[1][1], lv[1][2], lv[1][3]);
                printf("\n");
                printf("  a paletted texture with its indices cut short: %s\n",
                       expandPalettedTexture(0x8B97, -1, 2, 2, p8.data(), 512 + 4, &lv)
                           ? "taken" : "refused");
            }
            // -copy sent to a block literal still on the stack, which an MRC
            // caller of the era wrote where ARC writes objc_retainBlock:
            // NXOAuth2Connection copies its handlers so. isa, flags (not
            // global), reserved, invoke, descriptor {reserved, size}.
            if (const uint32_t isa = bridge.stackBlockIsa()) {
                const uint32_t lit = scratch + 0x400, desc = scratch + 0x440;
                memory.write<uint32_t>(desc, 0);
                memory.write<uint32_t>(desc + 4, 20);
                memory.write<uint32_t>(lit, isa);
                memory.write<uint32_t>(lit + 4, 0);
                memory.write<uint32_t>(lit + 8, 0);
                memory.write<uint32_t>(lit + 12, loader.trapForSymbol("_getpid"));
                memory.write<uint32_t>(lit + 16, desc);
                probe.cpu().r[0] = lit;
                probe.cpu().r[1] = bridge.guestSelector("copy");
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, send);
                const uint32_t copy = probe.cpu().r[0];
                printf("  -copy of a stack block literal: %s\n",
                       !br.handled ? "refused"
                       : copy && copy != lit ? "a copy elsewhere"
                                             : "the literal itself");
                if (!br.handled) printf("    (%s)\n", br.error.c_str());
                // Asked of objectFor first -- a send trace or an argument
                // conversion can -- the literal must not become the opaque
                // stand-in, which is kept by address and would take every
                // later literal built there.
                void* asked = bridge.objectFor(lit);
                const bool stand_in = asked && bridge.swiftObjectOf(asked) != 0;
                probe.cpu().r[0] = lit;
                probe.cpu().r[1] = bridge.guestSelector("copy");
                probe.cpu().lr() = 0;
                BridgeResult again = bridge.dispatch(probe, send);
                const uint32_t copy2 = probe.cpu().r[0];
                printf("  a literal objectFor was asked about: %s, and -copy gives %s\n",
                       stand_in ? "a stand-in" : "no stand-in",
                       !again.handled ? "refused"
                       : copy2 && copy2 != lit ? "a copy elsewhere"
                                               : "the literal itself");
            } else {
                printf("  this app has no stack block isa\n");
            }
            printf("  the process is still here\n");
            return 0;
        }

        if (do_libm) {
            hdr("libm shims");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50020000u;
            std::string perr;
            if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            probe.cpu().sp() = scratch + 4096 - 64;
            const uint32_t out = scratch + 0x40;

            // A shim that declines leaves r0 alone, and r0 poisoned is a value
            // no answer here can be, so "no shim" cannot be mistaken for one.
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                uint32_t i = 0;
                for (uint32_t v : regs) probe.cpu().r[i++] = v;
                probe.cpu().sp() = scratch + 4096 - 64;
                probe.cpu().lr() = 0;
                std::string serr;
                if (!bridge.libc().call(sym, probe, bridge, &serr)) {
                    printf("  %s = no shim\n", sym);
                    return false;
                }
                return true;
            };
            auto words = [](double d) {
                uint64_t b;
                memcpy(&b, &d, 8);
                return std::pair<uint32_t, uint32_t>{static_cast<uint32_t>(b),
                                                     static_cast<uint32_t>(b >> 32)};
            };
            auto word = [](float f) {
                uint32_t b;
                memcpy(&b, &f, 4);
                return b;
            };
            auto asDouble = [&] {
                uint64_t b = probe.cpu().r[0] |
                             (static_cast<uint64_t>(probe.cpu().r[1]) << 32);
                double d;
                memcpy(&d, &b, 8);
                return d;
            };
            auto asFloat = [&] {
                float f;
                memcpy(&f, &probe.cpu().r[0], 4);
                return f;
            };
            auto oned = [&](const char* sym, double x) {
                auto w = words(x);
                if (call(sym, {w.first, w.second})) printf("  %s = %.6f\n", sym, asDouble());
            };
            auto onef = [&](const char* sym, float x) {
                if (call(sym, {word(x)})) printf("  %s = %.6f\n", sym, asFloat());
            };
            oned("_exp2", 10.0);
            oned("_rint", 2.5);
            oned("_log2", 8.0);
            onef("_asinf", 0.5f);
            onef("_log2f", 8.0f);
            onef("_truncf", -2.7f);
            // The integral part comes back through the pointer, and a shim that
            // writes eight bytes there for a float overruns whatever follows.
            memory.write<uint32_t>(out, 0xA5A5A5A5u);
            memory.write<uint32_t>(out + 4, 0xA5A5A5A5u);
            if (call("_modff", {word(-2.75f), out})) {
                float whole;
                uint32_t bits = memory.read<uint32_t>(out);
                memcpy(&whole, &bits, 4);
                printf("  _modff = %.6f, whole %.6f, guard %s\n", asFloat(), whole,
                       memory.read<uint32_t>(out + 4) == 0xA5A5A5A5u ? "intact"
                                                                  : "CLOBBERED");
            }
            // div and ldiv, the way a guest calls them: the result is a struct
            // of two words, so the caller passes the address of its own in r0
            // and the two declared arguments follow in r1 and r2. Mono's
            // _wapi_calc_timeout is the caller this is shaped on --
            // `add r0, sp, #8; mov r1, ms; mov r2, #1000; bl _div` -- and a
            // shim that answers in r0 and r1 instead leaves that frame's div_t
            // holding whatever the stack held, which is where the deadline of
            // every one of that runtime's timed waits came from. The third word
            // is a guard: eight bytes are the whole of the answer.
            for (const char* sym : {"_div", "_ldiv"}) {
                for (uint32_t o = 0; o < 12; o += 4)
                    memory.write<uint32_t>(out + o, 0xA5A5A5A5u);
                if (!call(sym, {out, 7u, static_cast<uint32_t>(-2)})) continue;
                printf("  %s(7, -2) = quot %d rem %d, r0 %s, guard %s\n", sym,
                       static_cast<int32_t>(memory.read<uint32_t>(out)),
                       static_cast<int32_t>(memory.read<uint32_t>(out + 4)),
                       probe.cpu().r[0] == out ? "the caller's buffer" : "something else",
                       memory.read<uint32_t>(out + 8) == 0xA5A5A5A5u ? "intact"
                                                                  : "CLOBBERED");
            }
            return 0;
        }

        if (do_dataconst) {
            hdr("framework constants that change width");
            // A constant no import names, asked of dlsym by name. Chartboost
            // resolves NSSQLiteStoreType out of CoreData this way; through a
            // framework's handle the variable is read and found to hold an
            // object, through the default handle the name is left to the
            // guest's own exports, and a function's name is never a cell.
            {
                dlopen("/System/Library/Frameworks/CoreData.framework/CoreData", RTLD_LAZY);
                using CStrFn = const char* (*)(void*, SEL);
                auto said = [&](const char* label, const char* name, bool any) {
                    const uint32_t c = bridge.namedObjectCell(name, any);
                    void* o = c ? bridge.objectFor(memory.read<uint32_t>(c)) : nullptr;
                    const char* text =
                        o ? ((CStrFn)(void*)objc_msgSend)(o, sel_registerName("UTF8String"))
                          : nullptr;
                    printf("  %-44s  %s\n", label,
                           !c ? "no cell" : text ? text : "a cell holding no string");
                };
                said("dlsym NSSQLiteStoreType, the default handle", "NSSQLiteStoreType",
                     false);
                said("dlsym NSSQLiteStoreType, a framework handle", "NSSQLiteStoreType",
                     true);
                said("dlsym NSLog, a framework handle", "NSLog", true);
                // IOKit's master port, which is not an object but the null
                // port: a cell holding zero, whichever handle asks.
                const uint32_t port = bridge.namedObjectCell("kIOMasterPortDefault", false);
                printf("  %-44s  %s\n", "dlsym kIOMasterPortDefault, the default handle",
                       !port ? "no cell" : memory.read<uint32_t>(port) ? "a cell not zero"
                                                                     : "a cell holding zero");
            }
            // basic_string's npos, which a guest that takes it by reference
            // imports: the value each of the four names is bound to, and a
            // static of the same class this table does not hold. Then what
            // the bind's last pass names -- a C++ variable is named, a
            // function is not -- and how many it found unanswered in this
            // image. IOS32_STRING_NPOS=0 answers none of the four.
            {
                auto constant = [&](const char* label, const char* sym) {
                    uint32_t v = 0;
                    if (ObjCBridge::basicStringConstant(sym, &v))
                        printf("  %-44s  %u\n", label, v);
                    else
                        printf("  %-44s  not answered\n", label);
                };
                constant("std::string::npos", "__ZNSs4nposE");
                constant("std::wstring::npos", "__ZNSbIwSt11char_traitsIwESaIwEE4nposE");
                constant("std::__1::string::npos",
                         "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE4nposE");
                constant("std::__1::wstring::npos",
                         "__ZNSt3__112basic_stringIwNS_11char_traitsIwEENS_9allocatorIwEEE4nposE");
                constant("std::string::_Rep::_S_terminal, not npos",
                         "__ZNSs4_Rep11_S_terminalE");
                auto variable = [&](const char* label, const char* sym) {
                    const std::string name = ObjCBridge::cxxVariableName(sym);
                    printf("  %-44s  %s\n", label, name.empty() ? "not a variable" : name.c_str());
                };
                variable("a static member is a variable", "__ZNSs4nposE");
                variable("...and so is a facet's id", "__ZNSt8numpunctIcE2idE");
                variable("...and a table", "__ZTVSt9exception");
                variable("...a member function is not", "__ZNKSs4sizeEv");
                variable("...nor a function with no arguments", "__ZSt9terminatev");
                variable("...nor a C name", "_malloc");
                printf("  %-44s  %zu\n", "C++ variables this image is left reading as 0",
                       bridge.unansweredCxxVariables().size());
            }
            // Read back out of guest memory at the width the guest reads it,
            // which is the only reading that settles anything: a CGFloat
            // written as eight bytes and read as four is two halves of a
            // number, and two halves of a number still look like a number when
            // printed from this side.
            //
            // Two spaces between the name and the value, always. Several
            // labels below are a name plus a word about how it was asked for,
            // so one space is inside a label as often as it is after one.
            auto floats = [&](const char* label, const char* sym,
                              const void* host, int n) {
                const uint32_t at = bridge.bindSizedConstant(sym, host);
                if (!at) {
                    printf("  %-44s  not exported here\n", label);
                    return;
                }
                printf("  %-44s ", label);
                for (int i = 0; i < n; ++i)
                    printf(" %.9g", static_cast<double>(memory.read<float>(at + i * 4)));
                printf("\n");
            };
            auto word = [&](const char* label, const char* sym, const void* host,
                            int bytes) {
                const uint32_t at = bridge.bindSizedConstant(sym, host);
                if (!at) {
                    printf("  %-44s  not exported here\n", label);
                    return;
                }
                if (bytes == 4) {
                    printf("  %-44s  %u\n", label, memory.read<uint32_t>(at));
                    return;
                }
                const uint64_t bits = memory.read<uint64_t>(at);
                double as_double;
                memcpy(&as_double, &bits, 8);
                printf("  %-44s  %llu  as a double %.17g\n", label,
                       static_cast<unsigned long long>(bits), as_double);
            };

            // A constant that is the same bytes on both sides, bound and then
            // compared with this host's own copy byte for byte.
            dlopen("/System/Library/Frameworks/CoreMedia.framework/CoreMedia", RTLD_LAZY);
            dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork", RTLD_LAZY);
            auto same = [&](const char* sym, size_t n) {
                const uint32_t at = bridge.bindSizedConstant(sym);
                const void* host = dlsym(RTLD_DEFAULT, sym + 1);
                printf("  %-44s  %s\n", sym,
                       !at || !host                         ? "not exported here"
                       : memcmp(memory.host(at), host, n) == 0 ? "the host's bytes"
                                                            : "DIFFERENT bytes");
            };
            printf("\n  the same bytes as the host's\n");
            same("_in6addr_any", 16);
            same("_in6addr_loopback", 16);
            same("_kCMTimeRangeZero", 48);
            same("_kCMTimeRangeInvalid", 48);
            same("_kCMTimingInfoInvalid", 72);
            same("_kCMTimeMappingInvalid", 96);
            same("_kCFStreamErrorDomainNetDB", 4);
            same("_kCFStreamErrorDomainSSL", 4);

            printf("\n  from this host's own frameworks\n");
            floats("_CGRectNull", "_CGRectNull", nullptr, 4);
            floats("_CGRectInfinite", "_CGRectInfinite", nullptr, 4);
            floats("_CATransform3DIdentity", "_CATransform3DIdentity", nullptr, 16);
            // More of UIKit's than one would expect, and worth knowing why:
            // the font weights are not UIKit's at all. dladdr puts them in
            // UIFoundation, the private framework AppKit and UIKit share, so
            // a Mac exports them with the same values a phone does -- 0.23 for
            // Medium and 0.4 for Bold on both. They are here rather than
            // among the stated numbers because a value read from a framework
            // settles more than a value typed into a test.
            floats("_UIFontWeightMedium", "_UIFontWeightMedium", nullptr, 1);
            floats("_UIFontWeightBold", "_UIFontWeightBold", nullptr, 1);
            word("_NSFoundationVersionNumber", "_NSFoundationVersionNumber",
                 nullptr, 8);
            word("_NSURLSessionTransferSizeUnknown",
                 "_NSURLSessionTransferSizeUnknown", nullptr, 8);
            // Left alone rather than guessed at. UIKit proper is not on a Mac
            // in any form, and an import that stays a trap is the right answer
            // for a value nothing here knows -- the alternative is a plausible
            // number with nothing to say it came from anywhere.
            floats("_UIEdgeInsetsZero unasked", "_UIEdgeInsetsZero", nullptr, 4);
            floats("_UIWindowLevelAlert unasked", "_UIWindowLevelAlert", nullptr, 1);

            printf("\n  from the doubles UIKit holds, measured on the simulator\n");
            static const double kZero4[4] = {0, 0, 0, 0};
            static const double kExpanded[2] = {10000, 10000};
            static const double kMinusOne = -1;
            static const double kLevelAlert = 2000, kLevelStatusBar = 1000;
            static const double kDecelNormal = 0.998;
            floats("_UIEdgeInsetsZero", "_UIEdgeInsetsZero", kZero4, 4);
            floats("_UIOffsetZero", "_UIOffsetZero", kZero4, 2);
            floats("_UILayoutFittingExpandedSize", "_UILayoutFittingExpandedSize",
                   kExpanded, 2);
            floats("_UITableViewAutomaticDimension",
                   "_UITableViewAutomaticDimension", &kMinusOne, 1);
            floats("_UIWindowLevelNormal", "_UIWindowLevelNormal", kZero4, 1);
            floats("_UIWindowLevelAlert", "_UIWindowLevelAlert", &kLevelAlert, 1);
            floats("_UIWindowLevelStatusBar", "_UIWindowLevelStatusBar",
                   &kLevelStatusBar, 1);
            floats("_UIScrollViewDecelerationRateNormal",
                   "_UIScrollViewDecelerationRateNormal", &kDecelNormal, 1);
            static const unsigned long kTraitLink = 2, kScreenChanged = 1000;
            word("_UIAccessibilityTraitLink", "_UIAccessibilityTraitLink",
                 &kTraitLink, 8);
            word("_UIAccessibilityScreenChangedNotification",
                 "_UIAccessibilityScreenChangedNotification", &kScreenChanged, 4);
            // What UIKit really holds, which is not what the name suggests.
            static const unsigned long kInvalid = 0;
            word("_UIBackgroundTaskInvalid", "_UIBackgroundTaskInvalid",
                 &kInvalid, 4);
            // And the same symbol given the value it is usually assumed to
            // have, because truncating an NSUInteger is only obviously right
            // for a small one: the guest's NSUIntegerMax is 0xFFFFFFFF and has
            // to arrive as that rather than as the low half of a wider word
            // meaning something else.
            static const unsigned long kAllOnes = ~0UL;
            word("_UIBackgroundTaskInvalid were it NSUIntegerMax",
                 "_UIBackgroundTaskInvalid", &kAllOnes, 4);

            // And the last link, which every line above steps over: that
            // bindDataSymbols put the address of what it wrote into the
            // guest's own import sites. Everything so far calls the writer
            // directly, so a bind that allocated the right bytes and then
            // wrote the address nowhere would pass all of it.
            //
            // Whichever path bound it. CGRectZero and CGAffineTransformIdentity
            // were already answered and are read exactly the same way, and they
            // are what makes this checkable on the staged apps at all: an app
            // that imports CGRectZero and none of the constants this file adds
            // has the two halves of the question -- does a bind reach the site,
            // and is the number at the far end right -- asked of the same
            // image. Another is where the second half has a new name in it.
            static const struct {
                const char* symbol;
                int floats;
            } kAtSites[] = {
                {"_CGPointZero", 2}, {"_CGSizeZero", 2}, {"_CGRectZero", 4},
                {"_CGAffineTransformIdentity", 6},
                {"_CGRectNull", 4}, {"_CGRectInfinite", 4},
                {"_UIEdgeInsetsZero", 4}, {"_UIOffsetZero", 2},
                {"_UILayoutFittingCompressedSize", 2},
                {"_UILayoutFittingExpandedSize", 2},
                {"_UITableViewAutomaticDimension", 1},
                {"_UIViewNoIntrinsicMetric", 1},
                {"_UIWindowLevelNormal", 1}, {"_UIWindowLevelAlert", 1},
                {"_UIWindowLevelStatusBar", 1},
                {"_UIScrollViewDecelerationRateNormal", 1},
                {"_UIScrollViewDecelerationRateFast", 1},
                {"_UIFontWeightMedium", 1}, {"_UIFontWeightBold", 1},
            };
            printf("\n  in this image's own import sites\n");
            int at_sites = 0;
            for (const Import& imp : loader.imports()) {
                if (imp.sites.empty()) continue;
                int n = 0;
                for (const auto& e : kAtSites) {
                    if (imp.symbol == e.symbol) n = e.floats;
                }
                if (!n) continue;
                const uint32_t slot = memory.read<uint32_t>(imp.sites[0]);
                // Still the trap the loader planted, so nothing bound it --
                // which is the right answer on a host without the framework
                // and has to be printed rather than skipped.
                if (slot >= kTrapBase) {
                    printf("  %-44s  still a trap at %#x\n", imp.symbol.c_str(),
                           slot);
                    ++at_sites;
                    continue;
                }
                printf("  %-44s  %#x ->", imp.symbol.c_str(), slot);
                for (int i = 0; i < n; ++i)
                    printf(" %.9g", static_cast<double>(memory.read<float>(slot + i * 4)));
                printf("\n");
                ++at_sites;
            }
            if (!at_sites) printf("  this image imports none of them\n");
            return 0;
        }

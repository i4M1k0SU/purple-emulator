// Part of core/host/m32run.cpp: main's probes --dlsym, --heapbooks, --runloops, --cfnet, --format, --digest, --scanf, --identity, --superwalk, --isawords and --dsp.
        if (!dl_asks.empty() && use_bridge) {
            hdr("names resolved at run time");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0600000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x4000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            // One call through the bridge, imports and all: the guest's own
            // code runs, and every trap it takes is answered the way the
            // launcher answers it.
            auto run = [&](uint32_t addr, std::initializer_list<uint32_t> regs,
                           std::string* stopped) -> uint32_t {
                probe.cpu().sp() = scratch + 0x3000;
                StopReason r = probe.call(addr, regs, 4000000000ull);
                while (r == StopReason::ImportTrap) {
                    const uint32_t idx = probe.stopImport();
                    BridgeResult br = bridge.dispatch(probe, idx);
                    if (!br.handled) {
                        *stopped = idx < loader.imports().size()
                                       ? loader.imports()[idx].symbol + ": " + br.error
                                       : br.error;
                        return 0;
                    }
                    r = probe.run(4000000000ull);
                }
                if (r != StopReason::Returned) *stopped = stopReasonName(r);
                return probe.cpu().r[0];
            };
            auto put = [&](uint32_t at, const std::string& s) {
                memcpy(memory.host(at), s.c_str(), s.size() + 1);
                return at;
            };
            using CStrFn = const char* (*)(void*, SEL);
            // What a word is, as far as a guest could tell: nothing, a trap,
            // an object of some class (with the text, for a string), or an
            // address in its own memory.
            auto describe = [&](uint32_t w) -> std::string {
                char buf[96];
                if (!w) return "zero";
                if (Loader::isTrap(w)) {
                    const uint32_t idx = loader.importIndexForTrap(w);
                    return idx < loader.imports().size() ? "a trap for " + loader.imports()[idx].symbol
                                                         : std::string("a trap");
                }
                if (ObjCBridge::isHandle(w)) {
                    void* o = bridge.objectFor(w);
                    if (!o) return "a dead handle";
                    if (object_isClass((id)o)) return std::string("the class ") + class_getName((Class)o);
                    std::string out = std::string("a ") + object_getClassName((id)o);
                    using KindFn = bool (*)(void*, SEL, Class);
                    if (((KindFn)(void*)objc_msgSend)(o, sel_registerName("isKindOfClass:"),
                                                      objc_getClass("NSString"))) {
                        const char* t = ((CStrFn)(void*)objc_msgSend)(o, sel_registerName("UTF8String"));
                        out += std::string(" \"") + (t ? t : "") + "\"";
                    }
                    snprintf(buf, sizeof buf, " (%#x)", w);
                    return out + buf;
                }
                if (memory.isMapped(w)) {
                    snprintf(buf, sizeof buf, "guest memory %#x", w);
                    return buf;
                }
                snprintf(buf, sizeof buf, "%#x", w);
                return buf;
            };
            std::string stopped;
            const uint32_t handle = run(loader.trapForSymbol("_dlopen"),
                {put(scratch, "/System/Library/Frameworks/Security.framework/Security"), 1}, &stopped);
            printf("  dlopen Security  %s\n",
                   stopped.empty() ? (handle ? "a handle" : "null") : ("stopped: " + stopped).c_str());
            // Every method of the classes --methods-back names, by what it
            // calls: those the guest's categories put there among them.
            std::map<std::pair<std::string, std::string>, IMP> had;
            const auto methodsOf = [&](auto&& each) {
                std::stringstream names(methods_back ? methods_back : "");
                for (std::string name; std::getline(names, name, ',');) {
                    unsigned n = 0;
                    Method* list = class_copyMethodList(objc_getClass(name.c_str()), &n);
                    for (unsigned i = 0; i < n; ++i)
                        each(std::make_pair(name, std::string(sel_getName(method_getName(list[i])))),
                             method_getImplementation(list[i]));
                    free(list);
                }
            };
            methodsOf([&](const auto& key, IMP imp) { had[key] = imp; });
            for (const size_t k : do_begins ? loader.beginnings() : std::vector<size_t>()) {
                const auto& [image, slide] = loader.images()[k];
                const auto loads = bridge.guestLoadMethods(*image, slide);
                for (const auto& [self, imp] : loads) run(imp, {self, bridge.guestSelector("load")}, &stopped);
                for (uint32_t i = 0; i < image->initialiserCount(); ++i)
                    run(image->initialisers()[i] + slide, {}, &stopped);
                printf("  begins %s: %zu +load methods, %u initialisers%s%s\n", k ? std::string(image->installName()).c_str() : "the app",
                       loads.size(), image->initialiserCount(), stopped.empty() ? "" : ", stopped: ", stopped.c_str());
            }
            for (const auto& [by_name, what] : dl_asks) {
                stopped.clear();
                if (by_name) {
                    const uint32_t at = run(loader.trapForSymbol("_dlsym"),
                                            {handle, put(scratch + 0x100, what)}, &stopped);
                    std::string said = stopped.empty() ? describe(at) : "stopped: " + stopped;
                    if (stopped.empty() && at && !Loader::isTrap(at) && !ObjCBridge::isHandle(at) &&
                        memory.regionEnd(at) >= uint64_t(at) + 4)
                        said += ", holding " + describe(memory.read<uint32_t>(at));
                    printf("  dlsym %s  %s\n", what.c_str(), said.c_str());
                } else {
                    const uint32_t fn = static_cast<uint32_t>(strtoul(what.c_str(), nullptr, 0));
                    const uint32_t r0 = run(fn, {}, &stopped);
                    printf("  call %#x  %s\n", fn,
                           stopped.empty() ? ("returned " + describe(r0)).c_str()
                                           : ("stopped: " + stopped).c_str());
                }
            }
            if (methods_back) {
                const auto elsewhere = [&] {
                    std::string out;
                    methodsOf([&](const auto& key, IMP imp) {
                        const auto was = had.find(key);
                        if (was != had.end() && was->second != imp) out += " " + key.second;
                    });
                    return out.empty() ? std::string(" none") : out;
                };
                printf("  methods elsewhere after the calls %s\n", elsewhere().c_str());
                bridge.shutdown();
                printf("  methods elsewhere after the session %s\n", elsewhere().c_str());
                return 0;
            }
        }

        if (do_heapbooks) {
            hdr("guest heap books");
            // What one session of a Mono app leaves on the books: a Mono
            // guest's came to 218,644 entries a session, kept for the life of the
            // process because the bridge that owns them is. Two hundred
            // thousand small blocks with every other one given back puts live
            // and given-back entries on them in the proportion an app makes.
            GuestHeap& heap = bridge.libc().heap();
            auto host_in_use = [] {
                malloc_statistics_t st{};
                malloc_zone_statistics(malloc_default_zone(), &st);
                return static_cast<int64_t>(st.size_in_use);
            };
            constexpr uint32_t kBlocks = 200000;
            std::vector<uint32_t> got;
            got.reserve(kBlocks);
            for (uint32_t i = 0; i < kBlocks; ++i) {
                const uint32_t p = heap.alloc(48);
                if (!p) break;
                got.push_back(p);
            }
            for (size_t i = 0; i < got.size(); i += 2) heap.free(got[i]);
            const int64_t before = host_in_use();
            const uint64_t stray_before = heap.strayFrees();
            const size_t forgot = heap.forgetBlocks();
            const int64_t after = host_in_use();
            printf("  %-40s %zu\n", "blocks handed out", got.size());
            printf("  %-40s %zu\n", "entries forgotten", forgot);
            // Per entry, so the line does not depend on the count -- and a
            // floor rather than a figure, because what an entry costs is the
            // containers' business: at least its own key and value.
            printf("  %-40s %s\n", "at least 16 bytes given back an entry",
                   forgot && before - after >= int64_t(16 * forgot) ? "yes" : "no");
            // A free that arrives afterwards finds nothing on the books. It
            // is a stray, counted and ignored -- not acted on, which would put
            // a block of an arena the next app owns on a free list.
            if (got.size() > 1) heap.free(got[1]);
            printf("  %-40s %llu\n", "late frees counted as stray",
                   static_cast<unsigned long long>(heap.strayFrees() - stray_before));
            printf("  %-40s %u\n", "size malloc_size answers afterwards",
                   got.size() > 1 ? heap.blockSize(got[1]) : 0u);
            printf("  %-40s %zu\n", "entries left to forget", heap.forgetBlocks());
            return 0;
        }

        if (do_heapleftovers) {
            hdr("what a freed block leaves behind");
            // What the next owner of a freed block's bytes finds in them. A
            // large block is filled and freed, and small blocks are taken
            // until one is cut from the hole it left; then a small block is
            // filled and freed and its place taken again. The first has to
            // be zero -- on a device nothing small was ever cut from a large
            // block's bytes -- and the second has to be what the small block
            // left, which is what says small blocks are not being zeroed to
            // get there. IOS32_LARGE_FREED_ZERO=0 leaves the large one's
            // bytes where they were.
            GuestHeap& heap = bridge.libc().heap();
            constexpr uint32_t kLarge = 64 * 1024, kSmall = 160;
            auto all = [&](uint32_t at, uint32_t n, uint8_t byte) {
                const uint8_t* p = static_cast<const uint8_t*>(memory.host(at));
                for (uint32_t i = 0; i < n; ++i)
                    if (p[i] != byte) return false;
                return true;
            };
            setQuarantineBudget(0);
            {
                const uint32_t big = heap.alloc(kLarge);
                // Live on the far side, so the hole ends where the block did.
                const uint32_t fence = heap.alloc(kSmall);
                const char* found = "never landed there";
                if (big && fence) {
                    memset(memory.host(big), 0xA5, kLarge);
                    heap.free(big);
                    // Best fit uses up every smaller hole first.
                    for (uint32_t i = 0; i < 400000; ++i) {
                        const uint32_t p = heap.alloc(kSmall);
                        if (!p) break;
                        if (p < big || p >= big + kLarge) continue;
                        found = all(p, kSmall, 0)      ? "zero"
                                : all(p, kSmall, 0xA5) ? "what the large one left"
                                                       : "something else";
                        break;
                    }
                }
                printf("  %-44s  %s\n", "a small block cut from a large one's hole", found);
            }
            {
                const uint32_t before = heap.alloc(kSmall);
                const uint32_t small = heap.alloc(kSmall);
                const uint32_t after = heap.alloc(kSmall);
                const char* found = "never landed there";
                if (before && small && after) {
                    memset(memory.host(small), 0x5A, kSmall);
                    heap.free(small);
                    for (uint32_t i = 0; i < 400000; ++i) {
                        const uint32_t p = heap.alloc(kSmall);
                        if (!p) break;
                        if (p != small) continue;
                        found = all(p, kSmall, 0x5A) ? "what the small one left"
                                : all(p, kSmall, 0)  ? "zero"
                                                     : "something else";
                        break;
                    }
                }
                printf("  %-44s  %s\n", "a small block where a small one was", found);
            }
            // And when: not at the free, while the block is held back from
            // reuse and a stale pointer may still write to it, but as it is
            // let go. A megabyte of hold-back keeps the first block; a block
            // twice that, freed after it, pushes both out.
            {
                setQuarantineBudget(1024 * 1024);
                const uint32_t big = heap.alloc(kLarge);
                const uint32_t huge = heap.alloc(2 * 1024 * 1024);
                if (big && huge) {
                    memset(memory.host(big), 0xA5, kLarge);
                    heap.free(big);
                    printf("  %-44s  %s\n", "a large block held back keeps its bytes",
                           all(big, kLarge, 0xA5) ? "yes" : "no");
                    heap.free(huge);
                    printf("  %-44s  %s\n", "...and is zero once it is let go",
                           all(big, kLarge, 0) ? "yes" : "no");
                }
            }
            return 0;
        }

        if (do_runloops) {
            hdr("guest run loops");
            using Send = void* (*)(void*, SEL);
            auto current_loop = [] {
                return reinterpret_cast<Send>(objc_msgSend)(
                    (void*)objc_getClass("NSRunLoop"),
                    sel_registerName("currentRunLoop"));
            };
            // The words msgSend would have marshalled: receiver, selector,
            // then the arguments, objects as host pointers.
            auto words = [](void* loop, const char* sel, const void* a,
                            const void* b) {
                std::vector<uint64_t> w{reinterpret_cast<uint64_t>(loop),
                                        reinterpret_cast<uint64_t>(sel_registerName(sel))};
                if (a) w.push_back(reinterpret_cast<uint64_t>(a));
                if (b) w.push_back(reinterpret_cast<uint64_t>(b));
                return w;
            };
            // A source nobody signals is what keeps a loop from running out of
            // things to do, and so what keeps -run from coming back at all.
            auto quiet_source = [] {
                CFRunLoopSourceContext ctx{};
                ctx.perform = [](void*) {};
                return CFRunLoopSourceCreate(nullptr, 0, &ctx);
            };
            auto say = [](const char* what, const std::string& v) {
                printf("  %-50s %s\n", what, v.c_str());
            };
            auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };
            // A repeating timer, a sixtieth of a second, counting its fires:
            // what a sound thread puts on its own loop before it runs it.
            auto ticking = [](std::atomic<int>* fired) {
                CFRunLoopTimerContext ctx{};
                ctx.info = fired;
                return CFRunLoopTimerCreate(
                    nullptr, CFAbsoluteTimeGetCurrent(), 1.0 / 60.0, 0, 0,
                    [](CFRunLoopTimerRef, void* info) {
                        static_cast<std::atomic<int>*>(info)->fetch_add(1);
                    },
                    &ctx);
            };

            // A loop goes with its thread: by the time the join returns it
            // has been deallocated, so that a timer which was on it can be
            // invalidated by whoever joined. It did not when the run was cut
            // into timed passes -- CoreFoundation's timer for a pass gives
            // the loop back from a queue of its own, later -- and the
            // invalidate then met the deallocation; see ListedGuestLoop.
            //
            // Counted rather than waited for, twice a round. While the run
            // goes on the loop is held once more than before it, by the
            // bridge's list; a timed run is held a second time, by the timer
            // CoreFoundation made for it, and that is the reference that
            // comes back late. And after the join a loop nothing holds but
            // the probe, which the thread keeps one reference for, has a
            // count of one. The first is the same on every host; the second
            // is the race itself, lost one round in five by CoreFoundation
            // alone and less often behind what a guest thread does on its
            // way out. In passes the tally is printed and nothing is asked
            // of it.
            constexpr int kRounds = 40;
            // The lowest of a few readings: a callout in flight can hold the
            // loop for a moment.
            auto held = [](CFRunLoopRef loop) {
                CFIndex least = CFGetRetainCount(loop);
                for (int i = 0; i < 4; ++i) {
                    usleep(100);
                    const CFIndex now = CFGetRetainCount(loop);
                    if (now < least) least = now;
                }
                return least;
            };
            auto cf_loops_gone = [&] {
                int gone = 0;
                for (int i = 0; i < kRounds; ++i) {
                    std::atomic<int> fired{0};
                    std::atomic<bool> back{false};
                    std::atomic<CFRunLoopRef> theirs{nullptr};
                    CFRunLoopTimerRef timer = ticking(&fired);
                    std::atomic<CFIndex> before{0};
                    std::thread t([&] {
                        CFRunLoopRef mine = CFRunLoopGetCurrent();
                        CFRetain(mine);
                        CFRunLoopAddTimer(mine, timer, kCFRunLoopCommonModes);
                        before = CFGetRetainCount(mine);
                        theirs = mine;
                        bridge.guestCFRunLoopRun(0);
                        back = true;
                    });
                    // Once the run is running, which its timer says; and
                    // again until it is heard, because a stop that arrives
                    // before the run does is dropped, there as on the device.
                    for (int w = 0; w < 5000 && !fired.load(); ++w) usleep(200);
                    const CFIndex during = fired.load() ? held(theirs.load()) : 0;
                    while (!back.load()) {
                        bridge.guestCFRunLoopStop(theirs.load());
                        usleep(500);
                    }
                    t.join();
                    if (during == before.load() + 1 &&
                        CFGetRetainCount(theirs.load()) == 1) {
                        ++gone;
                    }
                    CFRunLoopTimerInvalidate(timer);
                    CFRelease(timer);
                    CFRelease(theirs.load());
                }
                return std::to_string(gone) + " of " + std::to_string(kRounds);
            };

            // With IOS32_RUNLOOP_PASSES=1 a run is cut into passes of a second,
            // and what is asked is the one thing only passes have: a stop
            // that lands between two of them, which CoreFoundation drops.
            // Sent here from the loop's own exit observer, which runs at the
            // end of a pass, after the last test of the stop a pass makes.
            // The timer goes on, so nothing else ends the run.
            //
            // The thread takes its timer and its observer off its loop itself
            // and the probe keeps the loop until it is done with it: a loop
            // that has been through a timed pass can be deallocated after its
            // thread has ended, by a queue of the system's, and neither a
            // stop nor an invalidate is to meet that. See ListedGuestLoop.
            const char* passes_env = getenv("IOS32_RUNLOOP_PASSES");
            if (passes_env && passes_env[0] == '1') {
                struct Asked {
                    ObjCBridge* bridge;
                    std::atomic<int> exits{0};
                } asked{&bridge};
                std::atomic<int> fired{0};
                std::atomic<bool> back{false};
                std::atomic<CFRunLoopRef> theirs{nullptr};
                double took = 0;
                CFRunLoopTimerRef timer = ticking(&fired);
                CFRunLoopObserverContext octx{};
                octx.info = &asked;
                CFRunLoopObserverRef leaving = CFRunLoopObserverCreate(
                    nullptr, kCFRunLoopExit, true, 0,
                    [](CFRunLoopObserverRef, CFRunLoopActivity, void* info) {
                        Asked* a = static_cast<Asked*>(info);
                        if (a->exits.fetch_add(1) == 0) {
                            a->bridge->guestCFRunLoopStop(CFRunLoopGetCurrent());
                        }
                    },
                    &octx);
                std::thread t([&] {
                    CFRunLoopRef mine = CFRunLoopGetCurrent();
                    CFRetain(mine);
                    CFRunLoopAddTimer(mine, timer, kCFRunLoopCommonModes);
                    CFRunLoopAddObserver(mine, leaving, kCFRunLoopDefaultMode);
                    theirs = mine;
                    const double t0 = CFAbsoluteTimeGetCurrent();
                    bridge.guestCFRunLoopRun(0);
                    took = CFAbsoluteTimeGetCurrent() - t0;
                    CFRunLoopTimerInvalidate(timer);
                    CFRunLoopObserverInvalidate(leaving);
                    back = true;
                });
                while (!theirs.load()) usleep(1000);
                for (int i = 0; i < 300 && !back.load(); ++i) usleep(10 * 1000);
                const bool heard = back.load();
                // A run that did not hear it is still stopped, so that the
                // probe ends and says so.
                while (!back.load()) {
                    bridge.guestCFRunLoopStop(theirs.load());
                    usleep(10 * 1000);
                }
                t.join();
                CFRelease(theirs.load());
                CFRelease(timer);
                CFRelease(leaving);
                say("a stop sent between two passes still ends the run",
                    yes(heard));
                say("...at the end of the pass it followed",
                    yes(heard && took > 0.9 && took < 1.5 && asked.exits.load() == 1));
                say("in passes, loops held once and gone at the join", cf_loops_gone());
                return 0;
            }

            // A loop with nothing in it: -runMode:beforeDate: answers NO, and
            // at once, which is what tells a guest polling it that there is
            // nothing to wait for.
            {
                uint64_t answer = 7;
                bool turned = false;
                double took = 0;
                std::thread t([&] {
                    void* loop = current_loop();
                    CFDateRef later = CFDateCreate(nullptr, CFAbsoluteTimeGetCurrent() + 5);
                    const auto w = words(loop, "runMode:beforeDate:",
                                         kCFRunLoopDefaultMode, later);
                    const double t0 = CFAbsoluteTimeGetCurrent();
                    turned = bridge.turnGuestRunLoop(loop, "runMode:beforeDate:",
                                                     w, &answer);
                    took = CFAbsoluteTimeGetCurrent() - t0;
                    CFRelease(later);
                });
                t.join();
                say("an empty loop's runMode:beforeDate: answers",
                    turned ? (answer ? "YES" : "NO") : "not turned");
                say("...at once", yes(took < 0.5));
            }
            // A source handled ends it, with YES -- and a pass that runs out
            // first is not an answer: the source is signalled a second and a
            // half in, past the end of the first pass.
            {
                uint64_t answer = 7;
                double took = 0;
                std::atomic<CFRunLoopRef> theirs{nullptr};
                CFRunLoopSourceRef source = quiet_source();
                std::thread t([&] {
                    void* loop = current_loop();
                    CFRunLoopAddSource(CFRunLoopGetCurrent(), source,
                                       kCFRunLoopDefaultMode);
                    CFDateRef later = CFDateCreate(nullptr, CFAbsoluteTimeGetCurrent() + 30);
                    const auto w = words(loop, "runMode:beforeDate:",
                                         kCFRunLoopDefaultMode, later);
                    theirs = CFRunLoopGetCurrent();
                    const double t0 = CFAbsoluteTimeGetCurrent();
                    bridge.turnGuestRunLoop(loop, "runMode:beforeDate:", w, &answer);
                    took = CFAbsoluteTimeGetCurrent() - t0;
                    CFRelease(later);
                });
                while (!theirs.load()) usleep(1000);
                usleep(1500 * 1000);
                CFRunLoopSourceSignal(source);
                CFRunLoopWakeUp(theirs.load());
                t.join();
                CFRelease(source);
                say("a source handled answers", answer ? "YES" : "NO");
                say("...when it is handled, past the first pass",
                    yes(took > 1.3 && took < 2.5));
            }
            // CFRunLoopRun, which is the other way a guest thread turns its
            // loop, and the one that is called once: a repeating timer on the
            // thread's own loop, the run, and whatever follows the run only
            // when somebody stops it. A sixtieth of a second, in the common
            // modes, as a sound thread's is.
            //
            // And a second timer whose callout autoreleases something, as a
            // callout into Foundation does: the run is one call that can last
            // the session, so what is autoreleased under it has to be given
            // back while it goes on. Counted by the allocator the bytes are
            // given back to.
            {
                std::atomic<int> fired{0};
                std::atomic<int> given_back{0};
                std::atomic<bool> back{false};
                std::atomic<CFRunLoopRef> theirs{nullptr};
                CFRunLoopTimerRef timer = ticking(&fired);
                CFAllocatorContext actx{};
                actx.info = &given_back;
                actx.deallocate = [](void*, void* info) {
                    static_cast<std::atomic<int>*>(info)->fetch_add(1);
                };
                CFAllocatorRef counting = CFAllocatorCreate(nullptr, &actx);
                CFRunLoopTimerContext lctx{};
                lctx.info = const_cast<void*>(static_cast<const void*>(counting));
                CFRunLoopTimerRef littering = CFRunLoopTimerCreate(
                    nullptr, CFAbsoluteTimeGetCurrent(), 1.0 / 60.0, 0, 0,
                    [](CFRunLoopTimerRef, void* info) {
                        static const UInt8 byte = 0;
                        CFAutorelease(CFDataCreateWithBytesNoCopy(
                            nullptr, &byte, 1, static_cast<CFAllocatorRef>(info)));
                    },
                    &lctx);
                std::thread t([&] {
                    CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer,
                                      kCFRunLoopCommonModes);
                    CFRunLoopAddTimer(CFRunLoopGetCurrent(), littering,
                                      kCFRunLoopCommonModes);
                    theirs = CFRunLoopGetCurrent();
                    bridge.guestCFRunLoopRun(0);
                    back = true;
                });
                while (!theirs.load()) usleep(1000);
                // Past a second, so that what is seen is the run and not one
                // turn of it.
                usleep(1300 * 1000);
                say("CFRunLoopRun on a thread, still going at a second",
                    yes(!back.load()));
                say("...its timer firing all the while", yes(fired.load() >= 30));
                say("...and what its callouts autoreleased given back",
                    yes(!back.load() && given_back.load() >= 1));
                const double t0 = CFAbsoluteTimeGetCurrent();
                bridge.guestCFRunLoopStop(theirs.load());
                t.join();
                const double took = CFAbsoluteTimeGetCurrent() - t0;
                // From here and not from the thread, after the join: which is
                // sound where the loop went with its thread, as it does on
                // the device, and is what the rounds below count.
                CFRunLoopTimerInvalidate(timer);
                CFRelease(timer);
                CFRunLoopTimerInvalidate(littering);
                CFRelease(littering);
                CFRelease(counting);
                say("...comes back when another thread stops the loop",
                    yes(back.load()));
                say("...within a tenth of a second", yes(took < 0.1));
            }
            say("CFRunLoopRun's loop held once, gone at the join", cf_loops_gone());
            // And the same of -run, which ends when its loop has nothing left
            // in it: the timer says the run is running, and is then taken
            // away with the source.
            {
                int gone = 0;
                for (int i = 0; i < kRounds; ++i) {
                    std::atomic<int> fired{0};
                    std::atomic<bool> back{false};
                    std::atomic<CFRunLoopRef> theirs{nullptr};
                    CFRunLoopTimerRef timer = ticking(&fired);
                    CFRunLoopSourceRef source = quiet_source();
                    std::atomic<CFIndex> before{0};
                    std::thread t([&] {
                        void* loop = current_loop();
                        CFRunLoopRef mine = CFRunLoopGetCurrent();
                        CFRetain(mine);
                        CFRunLoopAddTimer(mine, timer, kCFRunLoopCommonModes);
                        CFRunLoopAddSource(mine, source, kCFRunLoopDefaultMode);
                        const auto w = words(loop, "run", nullptr, nullptr);
                        uint64_t unused = 0;
                        before = CFGetRetainCount(mine);
                        theirs = mine;
                        bridge.turnGuestRunLoop(loop, "run", w, &unused);
                        back = true;
                    });
                    for (int w = 0; w < 5000 && !fired.load(); ++w) usleep(200);
                    while (!theirs.load()) usleep(200);
                    const CFIndex during = fired.load() ? held(theirs.load()) : 0;
                    CFRunLoopTimerInvalidate(timer);
                    CFRunLoopRemoveSource(theirs.load(), source, kCFRunLoopDefaultMode);
                    while (!back.load()) {
                        CFRunLoopWakeUp(theirs.load());
                        usleep(500);
                    }
                    t.join();
                    if (during == before.load() + 1 &&
                        CFGetRetainCount(theirs.load()) == 1) {
                        ++gone;
                    }
                    CFRelease(timer);
                    CFRelease(source);
                    CFRelease(theirs.load());
                }
                say("run's loop held once, gone at the join",
                    std::to_string(gone) + " of " + std::to_string(kRounds));
            }
            // On the main thread it is one bounded turn, as it always was:
            // that loop is the launcher's, and a timer on it that would keep
            // the real call for ever keeps this one ten milliseconds.
            {
                std::atomic<int> fired{0};
                CFRunLoopTimerRef timer = ticking(&fired);
                CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, kCFRunLoopCommonModes);
                const double t0 = CFAbsoluteTimeGetCurrent();
                bridge.guestCFRunLoopRun(0);
                const double took = CFAbsoluteTimeGetCurrent() - t0;
                CFRunLoopTimerInvalidate(timer);
                CFRelease(timer);
                say("the main thread's CFRunLoopRun is a bounded turn",
                    yes(took < 0.2));
                say("...that ran the loop", yes(fired.load() >= 1));
            }
            // -run with a source in its loop: still turning while the session
            // lives, and back promptly once the session's end stops it. And a
            // CFRunLoopRun beside it, which the same stop has to reach.
            {
                std::atomic<int> cf_fired{0};
                std::atomic<bool> cf_back{false};
                std::atomic<CFRunLoopRef> cf_theirs{nullptr};
                CFRunLoopTimerRef cf_timer = ticking(&cf_fired);
                std::thread cf([&] {
                    CFRunLoopAddTimer(CFRunLoopGetCurrent(), cf_timer,
                                      kCFRunLoopCommonModes);
                    cf_theirs = CFRunLoopGetCurrent();
                    bridge.guestCFRunLoopRun(0);
                    cf_back = true;
                });
                while (!cf_theirs.load()) usleep(1000);
                std::atomic<bool> back{false};
                std::atomic<CFRunLoopRef> theirs{nullptr};
                bool turned = false;
                CFRunLoopSourceRef source = quiet_source();
                std::thread t([&] {
                    void* loop = current_loop();
                    CFRunLoopAddSource(CFRunLoopGetCurrent(), source,
                                       kCFRunLoopDefaultMode);
                    const auto w = words(loop, "run", nullptr, nullptr);
                    uint64_t unused = 0;
                    theirs = CFRunLoopGetCurrent();
                    turned = bridge.turnGuestRunLoop(loop, "run", w, &unused);
                    back = true;
                });
                while (!theirs.load()) usleep(1000);
                // And a third, whose CFRunLoopRun is inside a run of its own
                // when the stop comes: a callout of its loop turns the loop
                // again, as a callout that waits for an answer does. A stop
                // ends the innermost run and no other, so the session's
                // CFRunLoopStop ends that one, and the run the bridge is
                // turning has to hear of the session's end some other way.
                // The inner run is a timed one, so this thread takes its
                // timer off its loop itself.
                std::atomic<int> nest_fired{0};
                std::atomic<bool> nest_inside{false};
                std::atomic<bool> nest_back{false};
                CFRunLoopTimerRef nest_timer = ticking(&nest_fired);
                CFRunLoopTimerContext nctx{};
                nctx.info = &nest_inside;
                CFRunLoopTimerRef nesting = CFRunLoopTimerCreate(
                    nullptr, CFAbsoluteTimeGetCurrent(), 0, 0, 0,
                    [](CFRunLoopTimerRef, void* info) {
                        static_cast<std::atomic<bool>*>(info)->store(true);
                        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 30.0, false);
                    },
                    &nctx);
                std::thread nest([&] {
                    CFRunLoopAddTimer(CFRunLoopGetCurrent(), nest_timer,
                                      kCFRunLoopCommonModes);
                    CFRunLoopAddTimer(CFRunLoopGetCurrent(), nesting,
                                      kCFRunLoopCommonModes);
                    bridge.guestCFRunLoopRun(0);
                    CFRunLoopTimerInvalidate(nest_timer);
                    nest_back = true;
                });
                for (int w = 0; w < 5000 && !nest_inside.load(); ++w) usleep(200);
                usleep(1200 * 1000);
                say("run, with a source, still turning after a second",
                    yes(!back.load()));
                const bool cf_was_running = !cf_back.load();
                const bool nest_was_inside = nest_inside.load() && !nest_back.load();
                const double t0 = CFAbsoluteTimeGetCurrent();
                bridge.stopGuestRunLoops();
                t.join();
                const double took = CFAbsoluteTimeGetCurrent() - t0;
                cf.join();
                const double cf_took = CFAbsoluteTimeGetCurrent() - t0;
                nest.join();
                const double nest_took = CFAbsoluteTimeGetCurrent() - t0;
                CFRelease(source);
                CFRunLoopTimerInvalidate(cf_timer);
                CFRelease(cf_timer);
                CFRelease(nest_timer);
                CFRelease(nesting);
                say("...comes back when the session stops it",
                    yes(turned && back.load()));
                say("...within half a second", yes(took < 0.5));
                say("the session stopping it ends a CFRunLoopRun",
                    yes(cf_was_running && cf_back.load()));
                say("...within half a second too", yes(cf_took < 0.5));
                say("...and one that was inside a run of its own",
                    yes(nest_was_inside && nest_back.load()));
                say("...within half a second as well", yes(nest_took < 0.5));
            }
            // A CFRunLoopRun asked for after the stop is not made at all: its
            // guest is on its way out. The same goes for a turn, below.
            {
                std::atomic<int> fired{0};
                double took = 0;
                CFRunLoopTimerRef timer = ticking(&fired);
                std::thread t([&] {
                    CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer,
                                      kCFRunLoopCommonModes);
                    const double t0 = CFAbsoluteTimeGetCurrent();
                    bridge.guestCFRunLoopRun(0);
                    took = CFAbsoluteTimeGetCurrent() - t0;
                });
                t.join();
                CFRunLoopTimerInvalidate(timer);
                CFRelease(timer);
                say("a CFRunLoopRun after the stop comes back at once",
                    yes(took < 0.1));
            }
            // And a turn asked for after the stop is not made at all.
            {
                double took = 0;
                CFRunLoopSourceRef source = quiet_source();
                std::thread t([&] {
                    void* loop = current_loop();
                    CFRunLoopAddSource(CFRunLoopGetCurrent(), source,
                                       kCFRunLoopDefaultMode);
                    const auto w = words(loop, "run", nullptr, nullptr);
                    uint64_t unused = 0;
                    const double t0 = CFAbsoluteTimeGetCurrent();
                    bridge.turnGuestRunLoop(loop, "run", w, &unused);
                    took = CFAbsoluteTimeGetCurrent() - t0;
                });
                t.join();
                CFRelease(source);
                say("a run asked for after the stop comes back at once",
                    yes(took < 0.1));
            }
            // On the main thread nothing is turned here: that loop is the
            // launcher's.
            {
                void* loop = current_loop();
                uint64_t unused = 0;
                const auto w = words(loop, "run", nullptr, nullptr);
                say("the main thread's run is left to NSRunLoop",
                    yes(!bridge.turnGuestRunLoop(loop, "run", w, &unused)));
            }
            return 0;
        }

        if (do_cfnet) {
            hdr("cfnetwork");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50020000u;
            std::string perr;
            if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 4096);
            probe.cpu().sp() = scratch + 4096 - 64;

            bool missing = false, unhandled = false;
            auto shim = [&](const char* sym, uint32_t a0, uint32_t a1, uint32_t a2,
                            uint32_t a3) -> uint32_t {
                uint32_t idx = UINT32_MAX;
                for (size_t i = 0; i < loader.imports().size(); ++i) {
                    if (loader.imports()[i].symbol == sym) idx = (uint32_t)i;
                }
                if (idx == UINT32_MAX) {
                    printf("  %s is not imported by this app\n", sym);
                    missing = true;
                    return 0;
                }
                probe.cpu().r[0] = a0;
                probe.cpu().r[1] = a1;
                probe.cpu().r[2] = a2;
                probe.cpu().r[3] = a3;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %s: \033[33m%s\033[0m\n", sym, br.error.c_str());
                    unhandled = true;
                    return 0;
                }
                return probe.cpu().r[0];
            };

            // Every import in the group, driven with the null handle the guest
            // is holding by the time it gets to them. What is being checked
            // first is only that each one answers: the guest thread dies on an
            // import with no bridge, and dying halfway through a download is
            // the failure this group replaces.
            static const char* const group[] = {
                "_CFHTTPMessageCreateRequest", "_CFHTTPMessageSetHeaderFieldValue",
                "_CFHTTPMessageIsHeaderComplete", "_CFHTTPMessageGetResponseStatusCode",
                "_CFHTTPMessageCopyResponseStatusLine", "_CFHTTPMessageCopyAllHeaderFields",
                "_CFHTTPMessageApplyCredentialDictionary",
                "_CFHTTPAuthenticationCreateFromResponse", "_CFHTTPAuthenticationIsValid",
                "_CFHTTPAuthenticationCopyMethod", "_CFHTTPAuthenticationCopyRealm",
                "_CFHTTPAuthenticationRequiresAccountDomain",
                "_CFHTTPAuthenticationRequiresUserNameAndPassword",
                "_CFReadStreamCreateForHTTPRequest",
                "_CFReadStreamCreateForStreamedHTTPRequest", "_CFReadStreamSetProperty",
                "_CFReadStreamCopyProperty", "_CFReadStreamSetClient",
                "_CFReadStreamScheduleWithRunLoop", "_CFReadStreamUnscheduleFromRunLoop",
                "_CFReadStreamOpen", "_CFReadStreamGetStatus",
                "_CFReadStreamHasBytesAvailable", "_CFReadStreamRead",
                "_CFReadStreamClose", "_CFReadStreamCopyError",
                "_CFNetworkCopySystemProxySettings", "_CFNetworkCopyProxiesForURL",
                "_CFNetworkCopyProxiesForAutoConfigurationScript",
            };
            for (const char* sym : group) shim(sym, 0, 0, 0, 0);
            printf("  %zu imports in the group, %s, %s\n", sizeof group / sizeof *group,
                   missing ? "SOME NOT IMPORTED" : "all imported",
                   unhandled ? "SOME UNANSWERED" : "all answered");

            // The answers a caller branches on.
            printf("  request %#x, stream %#x, open %#x\n",
                   shim("_CFHTTPMessageCreateRequest", 0, 0, 0, 0),
                   shim("_CFReadStreamCreateForHTTPRequest", 0, 0, 0, 0),
                   shim("_CFReadStreamOpen", 0, 0, 0, 0));
            printf("  status %u, read %d, status code %u\n",
                   shim("_CFReadStreamGetStatus", 0, 0, 0, 0),
                   (int32_t)shim("_CFReadStreamRead", 0, 0, 0, 0),
                   shim("_CFHTTPMessageGetResponseStatusCode", 0, 0, 0, 0));
            // What a handle holds, without the class in front of it: which
            // concrete class Foundation gives a string back as moves with its
            // contents -- tagged pointer here, __NSCFString there -- and none
            // of that is what is being asked.
            auto text = [&](uint32_t h) {
                std::string d = bridge.describe(h);
                size_t at = d.find(": ");
                return at == std::string::npos ? d : d.substr(at + 2);
            };
            printf("  error is [%s]\n",
                   bridge.describe(shim("_CFReadStreamCopyError", 0, 0, 0, 0)).c_str());

            // The proxy questions, read the way their caller reads them: a
            // settings dictionary whose switches are numbers, then a list for
            // a URL whose first entry says which kind of proxy -- and null
            // for that list is not "none", it is the question failing, at
            // which an HTTP library gives the request up. The keys are spelt
            // out because their spelling is what a guest's own constants
            // hold.
            {
                auto word = [](CFTypeRef v) -> std::string {
                    if (!v) return "absent";
                    char b[64] = "?";
                    if (CFGetTypeID(v) == CFStringGetTypeID()) {
                        CFStringGetCString((CFStringRef)v, b, sizeof b, kCFStringEncodingUTF8);
                    } else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
                        int n = -1;
                        CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &n);
                        snprintf(b, sizeof b, "%d", n);
                    }
                    return b;
                };
                const uint32_t settings_h = shim("_CFNetworkCopySystemProxySettings", 0, 0, 0, 0);
                CFTypeRef settings = (CFTypeRef)bridge.objectFor(settings_h);
                const bool a_dict = settings && CFGetTypeID(settings) == CFDictionaryGetTypeID();
                auto setting = [&](CFStringRef key) {
                    return a_dict ? word(CFDictionaryGetValue((CFDictionaryRef)settings, key))
                                  : std::string("no dictionary");
                };
                printf("  proxy settings: HTTP [%s], HTTPS [%s], automatic [%s], %ld held\n",
                       setting(CFSTR("HTTPEnable")).c_str(), setting(CFSTR("HTTPSEnable")).c_str(),
                       setting(CFSTR("ProxyAutoConfigEnable")).c_str(),
                       a_dict ? (long)CFGetRetainCount(settings) : 0L);
                CFURLRef url = CFURLCreateWithString(nullptr, CFSTR("http://example.invalid/a"), nullptr);
                const uint32_t list_h = shim("_CFNetworkCopyProxiesForURL",
                                             bridge.handleFor((void*)url), settings_h, 0, 0);
                CFTypeRef list = (CFTypeRef)bridge.objectFor(list_h);
                const bool an_array = list && CFGetTypeID(list) == CFArrayGetTypeID();
                CFTypeRef first = an_array && CFArrayGetCount((CFArrayRef)list) > 0
                                      ? CFArrayGetValueAtIndex((CFArrayRef)list, 0) : nullptr;
                const bool entry = first && CFGetTypeID(first) == CFDictionaryGetTypeID();
                auto of = [&](CFStringRef key) {
                    return entry ? word(CFDictionaryGetValue((CFDictionaryRef)first, key))
                                 : std::string("no entry");
                };
                printf("  proxies for a URL: %ld, type [%s], host [%s], port [%s], %ld held\n",
                       an_array ? (long)CFArrayGetCount((CFArrayRef)list) : -1L,
                       of(CFSTR("kCFProxyTypeKey")).c_str(), of(CFSTR("kCFProxyHostNameKey")).c_str(),
                       of(CFSTR("kCFProxyPortNumberKey")).c_str(),
                       an_array ? (long)CFGetRetainCount(list) : 0L);
                printf("  proxies for a script: %#x\n",
                       shim("_CFNetworkCopyProxiesForAutoConfigurationScript", 0, 0, 0, 0));
            }

            // Percent escaping. The two character-set arguments are what the
            // guest actually passes -- ASIFormDataRequest's form set and
            // Facebook's "?=&+" -- and a shim that reads only the string looks
            // right on the first line below and wrong on every other.
            const uint32_t utf8 = 0x08000100u;  // kCFStringEncodingUTF8
            uint32_t subject = bridge.stringHandle("a b&c=d?e/f");
            uint32_t form = bridge.stringHandle(":/?#[]@!$ &'()*+,;=\"<>%{}|\\^~`");
            uint32_t space = bridge.stringHandle(" ");
            memory.write<uint32_t>(probe.cpu().sp(), utf8);
            printf("  escape none [%s]\n",
                   text(shim("_CFURLCreateStringByAddingPercentEscapes", 0, subject, 0, 0)).c_str());
            printf("  escape form [%s]\n",
                   text(shim("_CFURLCreateStringByAddingPercentEscapes", 0, subject, 0, form)).c_str());
            printf("  escape kept [%s]\n",
                   text(shim("_CFURLCreateStringByAddingPercentEscapes", 0, subject, space, form)).c_str());
            uint32_t escaped = bridge.stringHandle("a%20b%26c");
            uint32_t amp = bridge.stringHandle("&");
            uint32_t empty = bridge.stringHandle("");
            printf("  unescape all [%s]\n",
                   text(shim("_CFURLCreateStringByReplacingPercentEscapesUsingEncoding",
                        0, escaped, empty, utf8)).c_str());
            printf("  unescape amp [%s]\n",
                   text(shim("_CFURLCreateStringByReplacingPercentEscapesUsingEncoding",
                        0, escaped, amp, utf8)).c_str());
            // Null is not "unescape everything": it is "leave them all".
            printf("  unescape null [%s]\n",
                   text(shim("_CFURLCreateStringByReplacingPercentEscapesUsingEncoding",
                        0, escaped, 0, utf8)).c_str());
            printf("  NSUTF8StringEncoding is %#x\n",
                   shim("_CFStringConvertNSStringEncodingToEncoding", 4, 0, 0, 0));
            return 0;
        }

        if (!format_cases.empty()) {
            hdr("guest format arguments");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50030000u;
            std::string perr;
            // A second range for the strings a case asks for by length: a word
            // written "str:N" is the address of N bytes and a terminator, and
            // "wstr:N" of N UTF-16 units and theirs. The bytes run a to z, so
            // a string cut short or doubled reads as neither.
            const uint32_t text = 0x50040000u;
            const uint32_t text_size = 0x20000u;
            if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &perr) ||
                !memory.mapRange(text, text_size, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            for (const std::vector<std::string>& one : format_cases) {
                uint32_t text_at = text;
                auto word_of = [&](const std::string& w) -> uint32_t {
                    const bool wide = w.compare(0, 5, "wstr:") == 0;
                    if (!wide && w.compare(0, 4, "str:") != 0)
                        return (uint32_t)strtoll(w.c_str(), nullptr, 0);
                    const uint32_t n = (uint32_t)strtoul(w.c_str() + (wide ? 5 : 4), nullptr, 0);
                    const uint32_t unit = wide ? 2 : 1;
                    const uint32_t at = text_at;
                    if ((uint64_t)at + (uint64_t)(n + 1) * unit > (uint64_t)text + text_size) return 0;
                    for (uint32_t k = 0; k < n; ++k) {
                        if (wide) memory.write<uint16_t>(at + k * 2, (uint16_t)('a' + k % 26));
                        else memory.write<uint8_t>(at + k, (uint8_t)('a' + k % 26));
                    }
                    if (wide) memory.write<uint16_t>(at + n * 2, 0);
                    else memory.write<uint8_t>(at + n, 0);
                    text_at = (at + (n + 1) * unit + 3) & ~3u;
                    return at;
                };
                // Poisoned rather than zeroed, and this is the whole value of
                // the fixture. A conversion that eats one word too many off a
                // cleared stack reads nought, and nought is a number a format
                // string can plausibly have been given -- so the case passes
                // and the bug is still there. Read past the words below and
                // the answer is unmistakable instead.
                for (uint32_t off = 0; off < 4096; off += 4) {
                    memory.write<uint32_t>(scratch + off, 0xDEADBEEFu);
                }
                probe.cpu().sp() = scratch + 2048;
                for (uint32_t r = 0; r < 4; ++r) probe.cpu().r[r] = 0xDEADBEEFu;
                // Word 1 in r3, the rest from sp upwards: the argument area a
                // caller of a printf-style method leaves behind it, given that
                // r0-r2 are the receiver, the selector and the format itself.
                for (size_t w = 1; w < one.size(); ++w) {
                    uint32_t v = word_of(one[w]);
                    if (w == 1) probe.cpu().r[3] = v;
                    else memory.write<uint32_t>(probe.cpu().sp() + (uint32_t)(w - 2) * 4, v);
                }
                std::string got = one.empty()
                                      ? std::string()
                                      : bridge.formatFromGuest(one[0], probe, 3);
                // Tab-separated, so a test can key the answers by the case the
                // way --encoding's are keyed by the encoding.
                printf("%s\t%s\n", one.empty() ? "" : one[0].c_str(), got.c_str());
            }
            return 0;
        }

        if (do_digest) {
            hdr("commoncrypto digests");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50010000u;
            std::string perr;
            if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            probe.cpu().sp() = scratch + 4096 - 64;

            // "abc" is the digest test vector every one of these algorithms
            // publishes an answer for, so the expected values are not this
            // emulator's opinion of itself.
            // A caller's frame: the context, the digest's buffer just past
            // the largest of the three contexts, and whatever it spilled
            // behind the buffer, which a Final that writes a whole context
            // where the digest goes runs into.
            const uint32_t ctx = scratch + 0x40;
            const uint32_t digest = ctx + sizeof(CC_SHA256_CTX);
            const uint32_t guard = digest + CC_SHA256_DIGEST_LENGTH;  // its spilled registers
            const uint32_t text = scratch + 0x400;
            memcpy(memory.host(text), "abc", 3);

            auto shim = [&](const char* sym, uint32_t a0, uint32_t a1, uint32_t a2) {
                probe.cpu().r[0] = a0;
                probe.cpu().r[1] = a1;
                probe.cpu().r[2] = a2;
                probe.cpu().lr() = 0;
                std::string serr;
                if (!bridge.libc().call(sym, probe, bridge, &serr)) {
                    printf("  %s: \033[33m%s\033[0m\n", sym,
                           serr.empty() ? "no shim" : serr.c_str());
                }
            };
            struct Algo { const char* name; unsigned len; } algos[] = {
                {"MD5", 16}, {"SHA1", 20}, {"SHA256", 32}};
            for (const Algo& alg : algos) {
                memset(memory.host(ctx), 0xA5, 256);
                shim((std::string("_CC_") + alg.name + "_Init").c_str(), ctx, 0, 0);
                shim((std::string("_CC_") + alg.name + "_Update").c_str(), ctx, text, 3);
                shim((std::string("_CC_") + alg.name + "_Final").c_str(), digest, ctx, 0);
                std::string hex;
                for (unsigned i = 0; i < alg.len; ++i) {
                    char b[3];
                    snprintf(b, sizeof b, "%02x", memory.read<uint8_t>(digest + i));
                    hex += b;
                }
                bool intact = true;
                for (uint32_t i = 0; i < 64; ++i) {
                    if (memory.read<uint8_t>(guard + i) != 0xA5) intact = false;
                }
                printf("  %s(\"abc\") = %s, guard %s\n", alg.name, hex.c_str(),
                       intact ? "intact" : "CLOBBERED");
            }
            return 0;
        }

        if (do_scanf) {
            hdr("scanf over a file that ends in a newline");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50051000u;
            std::string perr;
            if (!memory.mapRange(scratch, 8192, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 8192);
            probe.cpu().sp() = scratch + 8192 - 256;

            auto shim = [&](const char* sym,
                            std::initializer_list<uint32_t> args) -> uint32_t {
                unsigned i = 0;
                for (uint32_t v : args) probe.cpu().r[i++] = v;
                probe.cpu().lr() = 0;
                std::string serr;
                if (!bridge.libc().call(sym, probe, bridge, &serr)) {
                    printf("  %s: \033[33m%s\033[0m\n", sym,
                           serr.empty() ? "no shim" : serr.c_str());
                    return 0;
                }
                return probe.cpu().r[0];
            };
            auto put = [&](uint32_t at, const char* text) {
                memcpy(memory.host(at), text, strlen(text) + 1);
                return at;
            };
            // The shape a guest's gesture tables can have, and the shape its
            // reader has: a count, then that many entries, each a pair of
            // integers and then that many pairs of floats, tab separated,
            // and a newline at the end of the file.
            const std::string path = std::string(::getenv("TMPDIR") ?: "/tmp") +
                                     "/ios32-scanf-probe.txt";
            if (FILE* w = ::fopen(path.c_str(), "w")) {
                fputs("2\n1\t2\t1.5\t2.5\t3.5\t4.5\n2\t2\t5.5\t6.5\t7.5\t8.5\n", w);
                ::fclose(w);
            }
            const uint32_t fmt_head = put(scratch + 16, "%3d");
            const uint32_t fmt_pair = put(scratch + 32, "%d   %d");
            const uint32_t fmt_two = put(scratch + 64, "%f  %f");
            const uint32_t mode = put(scratch + 96, "r");
            const uint32_t gpath = put(scratch + 256, path.c_str());
            const uint32_t a0 = scratch, a1 = scratch + 4;

            // The guest's loop, run through the bridge. A reader that is told
            // 0 where libc says EOF never leaves it, which is what 1000 here
            // stands for.
            uint32_t f = shim("_fopen", {gpath, mode});
            int rounds = 0, last = 0;
            if (!f) {
                printf("  fopen: \033[33mfailed\033[0m\n");
            } else {
                printf("  header: %d entries\n",
                       (shim("_fscanf", {f, fmt_head, a0, 0}),
                        (int)memory.read<uint32_t>(a0)));
                while (rounds < 1000) {
                    last = static_cast<int32_t>(
                        shim("_fscanf", {f, fmt_pair, a0, a1}));
                    if (last == -1) break;
                    ++rounds;
                    const int pairs = static_cast<int32_t>(memory.read<uint32_t>(a1));
                    for (int i = 0; i < pairs && i < 64; ++i) {
                        shim("_fscanf", {f, fmt_two, a0, a1});
                    }
                }
                shim("_fclose", {f});
            }
            printf("  bridge: %d entries read, last answer %d\n", rounds, last);

            // And the same loop against this host's own stdio, which is the
            // only statement of what the answer should be.
            int hrounds = 0, hlast = 0;
            if (FILE* h = ::fopen(path.c_str(), "r")) {
                int head = 0;
                (void)::fscanf(h, "%3d", &head);
                while (hrounds < 1000) {
                    int id = 0, pairs = 0;
                    hlast = ::fscanf(h, "%d   %d", &id, &pairs);
                    if (hlast == EOF) break;
                    ++hrounds;
                    for (int i = 0; i < pairs && i < 64; ++i) {
                        float x = 0, y = 0;
                        (void)::fscanf(h, "%f  %f", &x, &y);
                    }
                }
                ::fclose(h);
            }
            printf("  libc:   %d entries read, last answer %d\n", hrounds, hlast);
            printf("  the two %s\n",
                   rounds == hrounds && last == hlast ? "agree" : "DISAGREE");
            ::remove(path.c_str());
        }

        if (do_identity) {
            hdr("who the guest is");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50041000u;
            std::string perr;
            if (!memory.mapRange(scratch, 8192, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 8192);
            probe.cpu().sp() = scratch + 8192 - 256;

            auto shim = [&](const char* sym,
                            std::initializer_list<uint32_t> args) -> bool {
                unsigned i = 0;
                for (uint32_t v : args) probe.cpu().r[i++] = v;
                probe.cpu().lr() = 0;
                std::string serr;
                if (bridge.libc().call(sym, probe, bridge, &serr)) return true;
                printf("  %s: \033[33m%s\033[0m\n", sym,
                       serr.empty() ? "no shim" : serr.c_str());
                return false;
            };
            auto put = [&](uint32_t at, const char* text) {
                memcpy(memory.host(at), text, strlen(text) + 1);
                return at;
            };
            auto cstr = [&](uint32_t at) -> std::string {
                return at ? std::string((const char*)memory.host(at)) : std::string();
            };
            const uint32_t name = scratch + 16;      // whatever is being asked
            const uint32_t buf = scratch + 256;      // a string coming back
            const uint32_t uts = scratch + 1024;     // five fields of 256
            const uint32_t lenp = scratch + 2304;    // sysctl's in-out length
            const uint32_t oldp = scratch + 2320;

            if (shim("_getprogname", {})) {
                printf("  getprogname: %s\n", cstr(probe.cpu().r[0]).c_str());
            }
            if (shim("_gethostname", {buf, 256})) {
                printf("  gethostname: %s\n", cstr(buf).c_str());
            }
            if (shim("_uname", {uts})) {
                // nodename is the second field and machine the fifth, at
                // _SYS_NAMELEN each; see the shim.
                printf("  uname: nodename %s, machine %s\n",
                       cstr(uts + 256).c_str(), cstr(uts + 4 * 256).c_str());
            }
            for (const char* asked : {"hw.machine", "hw.model"}) {
                memory.write<uint32_t>(lenp, 64);
                memset(memory.host(oldp), 0, 64);
                if (shim("_sysctlbyname", {put(name, asked), oldp, lenp, 0, 0})) {
                    printf("  sysctlbyname %s: %s\n", asked, cstr(oldp).c_str());
                }
            }
            // And for a guest shown as an iPad, the iPad its era had, by
            // every route: a guest's HD test can be the machine.
            ios32::setGuestMachine("iPad1,1");
            memory.write<uint32_t>(lenp, 64);
            memset(memory.host(oldp), 0, 64);
            if (shim("_sysctlbyname", {put(name, "hw.machine"), oldp, lenp, 0, 0}) &&
                shim("_uname", {uts})) {
                printf("  as an iPad: sysctlbyname hw.machine %s, uname machine %s\n",
                       cstr(oldp).c_str(), cstr(uts + 4 * 256).c_str());
            }
            ios32::setGuestMachine(nullptr);
            // Which machine an app is told, from what its bundle says: the
            // SDK it was built against and the screen it declares. An app
            // looks the answer up in a table that ends at its own year.
            {
                struct Asked { const char* what; bool pad; double sdk; bool tall; };
                const Asked asked[] = {
                    {"a phone app with no SDK named", false, 0, false},
                    {"a phone app built with SDK 4.3", false, 4.3, false},
                    {"a phone app built with SDK 6.1", false, 6.1, false},
                    {"a phone app built with SDK 6.1 for 568 points", false, 6.1, true},
                    {"a phone app built with SDK 7.0", false, 7.0, false},
                    {"a phone app built with SDK 7.0 for 568 points", false, 7.0, true},
                    {"an iPad app built with SDK 3.2", true, 3.2, false},
                    {"an iPad app built with SDK 4.3", true, 4.3, false},
                    {"an iPad app built with SDK 6.1", true, 6.1, false},
                    // And as the launcher decides it, by the family and the
                    // device under it: see guestRunsAsPadFor.
                    {"a universal app on an iPad, SDK 6.1",
                     ios32::guestRunsAsPadFor(true, true, true), 6.1, false},
                    {"a universal app on a phone, SDK 6.1",
                     ios32::guestRunsAsPadFor(true, true, false), 6.1, false},
                    {"a phone app on an iPad, SDK 6.1",
                     ios32::guestRunsAsPadFor(false, true, true), 6.1, false},
                };
                for (const Asked& q : asked) {
                    // By the two routes a guest has, as it is set for a launch.
                    ios32::setGuestMachine(ios32::guestMachineFor(q.pad, q.sdk, q.tall));
                    memory.write<uint32_t>(lenp, 64);
                    memset(memory.host(oldp), 0, 64);
                    if (shim("_sysctlbyname", {put(name, "hw.machine"), oldp, lenp, 0, 0}) &&
                        shim("_uname", {uts})) {
                        printf("  %s: %s, uname %s\n", q.what, cstr(oldp).c_str(),
                               cstr(uts + 4 * 256).c_str());
                    }
                }
                ios32::setGuestMachine(nullptr);
            }
            for (const char* asked : {"hw.ncpu", "hw.physmem"}) {
                memory.write<uint32_t>(lenp, 4);
                memory.write<uint32_t>(oldp, 0);
                if (shim("_sysctlbyname", {put(name, asked), oldp, lenp, 0, 0})) {
                    printf("  sysctlbyname %s: %u\n", asked,
                           memory.read<uint32_t>(oldp));
                }
            }
            // The cache line, by number as an engine's static initialiser
            // asks it and by name: an int. A buffer the shim left alone still
            // holds the 0xAB it was filled with.
            {
                const uint32_t mibp = scratch + 192;
                memory.write<uint32_t>(mibp, 6);        // CTL_HW
                memory.write<uint32_t>(mibp + 4, 16);   // HW_CACHELINE
                memory.write<uint32_t>(lenp, 4);
                memset(memory.host(oldp), 0xAB, 8);
                if (shim("_sysctl", {mibp, 2, oldp, lenp, 0, 0})) {
                    printf("  sysctl hw.cachelinesize by number: %d, %u bytes, %u, then %#x\n",
                           (int)probe.cpu().r[0], memory.read<uint32_t>(lenp),
                           memory.read<uint32_t>(oldp), memory.read<uint32_t>(oldp + 4));
                }
                memory.write<uint32_t>(lenp, 4);
                memset(memory.host(oldp), 0xAB, 8);
                if (shim("_sysctlbyname", {put(name, "hw.cachelinesize"), oldp, lenp, 0, 0})) {
                    printf("  sysctlbyname hw.cachelinesize: %d, %u bytes, %u\n",
                           (int)probe.cpu().r[0], memory.read<uint32_t>(lenp),
                           memory.read<uint32_t>(oldp));
                }
            }
            // One process's kinfo_proc, which a debugger check asks for its
            // own pid: success, the size the guest passed, and nothing traced.
            {
                const uint32_t mibp = scratch + 192;
                memory.write<uint32_t>(mibp, 1);        // CTL_KERN
                memory.write<uint32_t>(mibp + 4, 14);   // KERN_PROC
                memory.write<uint32_t>(mibp + 8, 1);    // KERN_PROC_PID
                memory.write<uint32_t>(mibp + 12, static_cast<uint32_t>(::getpid()));
                memory.write<uint32_t>(lenp, 492);
                memset(memory.host(oldp), 0xAB, 492);
                if (shim("_sysctl", {mibp, 4, oldp, lenp, 0, 0})) {
                    printf("  sysctl kern.proc.pid: %d, %u bytes, p_flag %#x\n",
                           (int)probe.cpu().r[0], memory.read<uint32_t>(lenp),
                           memory.read<uint32_t>(oldp + 16));
                }
            }
            // When the kernel started, as a browser's TimeTicks asks: a 32-bit
            // timeval, eight bytes, seconds this side of now. Whether it is in
            // the past is the half that is checked; a buffer the shim left
            // alone still holds the 0xAB it was filled with.
            {
                const uint32_t mibp = scratch + 192;
                memory.write<uint32_t>(mibp, 1);        // CTL_KERN
                memory.write<uint32_t>(mibp + 4, 21);   // KERN_BOOTTIME
                memory.write<uint32_t>(lenp, 8);
                memset(memory.host(oldp), 0xAB, 8);
                if (shim("_sysctl", {mibp, 2, oldp, lenp, 0, 0})) {
                    const uint32_t sec = memory.read<uint32_t>(oldp);
                    const uint32_t usec = memory.read<uint32_t>(oldp + 4);
                    printf("  sysctl kern.boottime: %d, %u bytes, %s\n",
                           (int)probe.cpu().r[0], memory.read<uint32_t>(lenp),
                           sec > 0 && sec <= static_cast<uint32_t>(::time(nullptr)) &&
                                   usec < 1000000
                               ? "in the past"
                               : "not a boot time");
                }
            }
            // A 64-bit number asked for into an int, as memory-budget code of
            // the 32-bit years asks for hw.memsize: the int when the number
            // fits one, as the kernel's sysctl_io_number gives it. Asked into
            // eight bytes it is still eight; and eight bytes that are no
            // number (the boot time) into four are the kernel's ENOMEM, which
            // its sysctl() passes over: success, a length of nothing, and the
            // buffer -- 0xAB before each call -- left alone.
            {
                const uint32_t mibp = scratch + 192;
                memory.write<uint32_t>(mibp, 6);        // CTL_HW
                memory.write<uint32_t>(mibp + 4, 24);   // HW_MEMSIZE
                memory.write<uint32_t>(lenp, 4);
                memset(memory.host(oldp), 0xAB, 8);
                if (shim("_sysctl", {mibp, 2, oldp, lenp, 0, 0})) {
                    printf("  sysctl hw.memsize into an int: %d, %u bytes, %u, then %#x\n",
                           (int)probe.cpu().r[0], memory.read<uint32_t>(lenp),
                           memory.read<uint32_t>(oldp), memory.read<uint32_t>(oldp + 4));
                }
                memory.write<uint32_t>(lenp, 8);
                memset(memory.host(oldp), 0xAB, 8);
                if (shim("_sysctl", {mibp, 2, oldp, lenp, 0, 0})) {
                    printf("  sysctl hw.memsize into eight bytes: %d, %u bytes, %llu\n",
                           (int)probe.cpu().r[0], memory.read<uint32_t>(lenp),
                           (unsigned long long)memory.read<uint64_t>(oldp));
                }
                memory.write<uint32_t>(mibp, 1);        // CTL_KERN
                memory.write<uint32_t>(mibp + 4, 21);   // KERN_BOOTTIME
                memory.write<uint32_t>(lenp, 4);
                memset(memory.host(oldp), 0xAB, 8);
                if (shim("_sysctl", {mibp, 2, oldp, lenp, 0, 0})) {
                    printf("  sysctl kern.boottime into four bytes: %d, %u bytes, %#x\n",
                           (int)probe.cpu().r[0], memory.read<uint32_t>(lenp),
                           memory.read<uint32_t>(oldp));
                }
            }
            // The environment, which is built rather than passed through --
            // so a name this process really has and a phone does not must
            // come back empty. Set here rather than assumed to be absent: the
            // check is that the host's is not consulted, and a name nobody
            // has proves nothing.
            ::setenv("IOS32_IDENTITY_PROBE", "the host's", 1);
            for (const char* asked : {"USER", "LOGNAME", "PATH", "SHELL",
                                      "IOS32_IDENTITY_PROBE"}) {
                if (shim("_getenv", {put(name, asked)})) {
                    const uint32_t got = probe.cpu().r[0];
                    printf("  getenv %s: %s\n", asked,
                           got ? cstr(got).c_str() : "(null)");
                }
            }
            // HOME is the container's and the container is this harness's own
            // home, so the path itself says nothing; what is worth printing is
            // that the two answers are the same one.
            uint32_t home = 0;
            if (shim("_getenv", {put(name, "HOME")})) home = probe.cpu().r[0];
            uint32_t cffixed = 0;
            if (shim("_getenv", {put(name, "CFFIXED_USER_HOME")})) {
                cffixed = probe.cpu().r[0];
            }
            printf("  getenv HOME: %s CFFIXED_USER_HOME\n",
                   home && cffixed && cstr(home) == cstr(cffixed) ? "is"
                                                                  : "differs from");
        }

        if (do_loads) {
            hdr("+load methods");
            const auto loads = bridge.guestLoadMethods(img);
            for (const auto& [self, imp] : loads) {
                // The class's name out of its own class_t, the way the guest's
                // runtime would read it: data at +16, the name at +16 in that.
                std::string name = "?";
                if (!ObjCBridge::isHandle(self)) {
                    const uint32_t ro = memory.read<uint32_t>(self + 16) & ~3u;
                    if (ro) name = reinterpret_cast<const char*>(memory.host(memory.read<uint32_t>(ro + 16)));
                }
                printf("  %s at %#x\n", name.c_str(), imp);
            }
            printf("  %zu +load methods\n", loads.size());
            return 0;
        }

        if (do_superwalk) {
            hdr("the superclass chain as memory");
            // What a guest that walks its own classes finds: class_t's
            // superclass word, then data (masked), then class_ro_t's name --
            // up to a root. A guest's +load can do exactly this to find which
            // of its classes descend from UIViewController.
            const ImageSection* list = img.findSection("__DATA", "__objc_classlist");
            uint32_t classes = 0, ended = 0, at_nsobject = 0;
            for (uint32_t off = 0; list && off + 4 <= list->size; off += 4) {
                uint32_t cls = memory.read<uint32_t>(list->addr + off);
                if (!cls) continue;
                // A superclass this host has no class for -- UIKit's, on a
                // Mac -- is left as its import trap; nothing to walk.
                if (Loader::isTrap(memory.read<uint32_t>(cls + 4))) continue;
                ++classes;
                std::string last;
                for (int depth = 0; depth < 64; ++depth) {
                    const uint32_t up = memory.read<uint32_t>(cls + 4);
                    if (!up) { ++ended; break; }
                    // A handle or a trap is not walkable, and neither is a
                    // word outside the mapped image and arenas.
                    if (ObjCBridge::isHandle(up) || !memory.isMapped(up) ||
                        memory.regionEnd(up) < uint64_t(up) + 20) break;
                    uint32_t ro = memory.read<uint32_t>(up + 16) & ~3u;
                    if (!ro || !memory.isMapped(ro)) break;
                    if (static_cast<int32_t>(memory.read<uint32_t>(ro)) < 0) ro = memory.read<uint32_t>(ro + 8);
                    if (!ro || !memory.isMapped(ro)) break;
                    const uint32_t name = memory.read<uint32_t>(ro + 16);
                    last = name && memory.isMapped(name) ? reinterpret_cast<const char*>(memory.host(name)) : "";
                    cls = up;
                }
                if (last == "NSObject") ++at_nsobject;
                else if (getenv("IOS32_SUPERWALK_WHY")) {
                    const uint32_t up = memory.read<uint32_t>(cls + 4);
                    printf("  stops at %#x (superclass word %#x, last name \"%s\")\n", cls, up,
                           last.c_str());
                }
            }
            printf("  %u classes; %u chains end, %u of them at NSObject\n", classes, ended,
                   at_nsobject);
            return 0;
        }

        if (do_isawords) {
            hdr("the word at a handle");
            // What a guest finds when it loads from a handle rather than
            // messaging it: the class, as the handle it would be given for it.
            using Send = void* (*)(void*, SEL);
            void* str = reinterpret_cast<Send>(objc_msgSend)(
                (void*)objc_getClass("NSMutableString"), sel_registerName("new"));
            const uint32_t h = bridge.handleFor(str);
            const uint32_t cls = bridge.handleFor((void*)object_getClass((id)str));
            printf("  an instance's word is its class's handle: %s\n",
                   memory.read<uint32_t>(h) == cls ? "yes" : "no");
            // A handle made before its class could be named reads as zero;
            // the next time it is asked for, the word is written. Swift's
            // dictionary bridging reads such a word as the class.
            // Only where the guest carries Swift, so the probe answers as one.
            memory.write<uint32_t>(h, 0);
            bridge.assumeSwiftForProbe(true);
            const uint32_t again = bridge.handleFor(str);
            const uint32_t named = memory.read<uint32_t>(h);
            const uint32_t swift_cls = bridge.handleFor((void*)object_getClass((id)str));
            bridge.assumeSwiftForProbe(false);
            printf("  a handle asked for again is named if it read as no class: %s\n",
                   again == h && named != 0 && named == swift_cls ? "yes" : "no");
            memory.write<uint32_t>(h, cls);
            // A small number is a tagged pointer on this host, and a short
            // string another, and the two must not read as one class.
            void* num = reinterpret_cast<void* (*)(void*, SEL, int)>(objc_msgSend)(
                (void*)objc_getClass("NSNumber"), sel_registerName("numberWithInt:"), 7);
            void* tiny = reinterpret_cast<void* (*)(void*, SEL, const char*)>(objc_msgSend)(
                (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), "ab");
            const uint32_t nw = memory.read<uint32_t>(bridge.handleFor(num));
            const uint32_t sw = memory.read<uint32_t>(bridge.handleFor(tiny));
            printf("  a tagged number and a tagged string read as two classes: %s\n",
                   nw && sw && nw != sw ? "yes" : "no");
            Class ns = objc_getClass("NSObject");
            const uint32_t nsh = bridge.handleFor((void*)ns);
            const uint32_t meta = bridge.handleFor((void*)object_getClass((id)ns));
            printf("  a class's word is its metaclass's handle: %s\n",
                   memory.read<uint32_t>(nsh) == meta ? "yes" : "no");
            printf("  the root metaclass's word is itself: %s\n",
                   memory.read<uint32_t>(meta) == meta ? "yes" : "no");
            printf("  a handle is still not guest memory: %s\n",
                   !memory.isMapped(h) && memory.regionEnd(h) == h ? "yes" : "no");
            // A handle handed back as though it were a host object is the
            // same handle, not a new one whose object is the number; and a
            // small opaque token -- an AudioConverterRef is 0x161de000 -- is
            // still filed as one and still comes back out.
            printf("  a live handle given back is itself: %s\n",
                   bridge.handleFor(reinterpret_cast<void*>(uintptr_t{h})) == h ? "yes" : "no");
            void* small = reinterpret_cast<void*>(uintptr_t{0x161de000});
            const uint32_t sh = bridge.handleFor(small);
            printf("  a small token still has a handle: %s\n",
                   sh && sh != 0x161de000u && bridge.objectFor(sh) == small ? "yes" : "no");
            // An activity begun with no reason, which iOS 7 took and this
            // Foundation raises on: one comes back, and it can be ended.
            if (Class pi = objc_getClass("Ios32ProcessInfo")) {
                using Get = void* (*)(void*, SEL);
                using Begin = void* (*)(void*, SEL, unsigned long long, void*);
                using End = void (*)(void*, SEL, void*);
                void* info = reinterpret_cast<Get>(objc_msgSend)(
                    (void*)pi, sel_registerName("processInfo"));
                void* act = reinterpret_cast<Begin>(objc_msgSend)(
                    info, sel_registerName("beginActivityWithOptions:reason:"), 0x00FFFFFFULL, nullptr);
                printf("  an activity with no reason is begun: %s\n", act ? "yes" : "no");
                if (act) reinterpret_cast<End>(objc_msgSend)(info, sel_registerName("endActivity:"), act);
            }
            // Something that is not a block, arriving where an encoding said
            // one: the object it is, and not a Block_copy of it.
            {
                const uint32_t nb = bridge.guestBlockForNative(str, "v8@?0");
                printf("  a non-block where a block was declared is its handle: %s\n",
                       nb && nb == bridge.handleFor(str) ? "yes" : "no");
            }
            return 0;
        }

        if (do_dsp) {
            hdr("most-significant-word multiplies");
            Interpreter probe(img, memory, loader);
            // r1 * r2 = 0x40000000 * 3 = 0xC0000000, and with r3 = 5 on top.
            // The rounding forms add 0x80000000 first, which carries into the
            // top word exactly when bit 31 of the low word is set: it is for
            // the product and for 5 plus it, so those two R forms answer one
            // more than their plain twins, and it is not for 5 minus it.
            auto run = [&](const char* name, uint16_t op, uint32_t rn, uint32_t rm,
                           uint32_t ra) {
                Record in{};
                in.op = op;
                in.cond = 14;  // AL
                in.size = 4;
                in.rd = 0; in.rn = 1; in.rm = 2; in.rs = 3;
                probe.cpu().r[0] = 0xDEADBEEFu;
                probe.cpu().r[1] = rn;
                probe.cpu().r[2] = rm;
                probe.cpu().r[3] = ra;
                const bool ran = probe.runRecord(in);
                printf("  %-28s %s %#x\n", name, ran ? "=" : "not run,",
                       probe.cpu().r[0]);
            };
            run("smmul 0x40000000*3", OP_SMMUL, 0x40000000u, 3, 0);
            run("smmulr 0x40000000*3", OP_SMMULR, 0x40000000u, 3, 0);
            run("smmla +5", OP_SMMLA, 0x40000000u, 3, 5);
            run("smmlar +5", OP_SMMLAR, 0x40000000u, 3, 5);
            run("smmls 5-", OP_SMMLS, 0x40000000u, 3, 5);
            run("smmlsr 5-", OP_SMMLSR, 0x40000000u, 3, 5);
            // A negative product: -2 * 0x80000000 = +0x1_0000_0000.
            run("smmls 0-(-2*min)", OP_SMMLS, 0xFFFFFFFEu, 0x80000000u, 0);
            // The other three SMLAxy, B the low halfword and T the high:
            // rn holds 3 low and 5 high, rm 2 low and 7 high, ra is 100.
            run("smlabt 3*7+100", OP_SMLABT, 0x00050003u, 0x00070002u, 100);
            run("smlatb 5*2+100", OP_SMLATB, 0x00050003u, 0x00070002u, 100);
            run("smlatt 5*7+100", OP_SMLATT, 0x00050003u, 0x00070002u, 100);
            run("smlatt -1*3", OP_SMLATT, 0xFFFF0000u, 0x00030000u, 0);
            // The word-by-halfword forms, the top 32 of 48 bits: 0x40000 * 3
            // is 0xC0000, and >> 16 is 0xC; a guest's mixer can be
            // SMLAWB. A negative halfword keeps its sign.
            run("smulwb 0x40000*3", OP_SMULWB, 0x40000u, 0x00070003u, 0);
            run("smulwt 0x40000*7", OP_SMULWT, 0x40000u, 0x00070003u, 0);
            run("smlawb +100", OP_SMLAWB, 0x40000u, 0x00070003u, 100);
            run("smlawt -1*0x40000+100", OP_SMLAWT, 0x40000u, 0xFFFF0003u, 100);
            // The dual forms over rn 3|5 (low|high) and rm 2|7.
            run("smuad 3*2+5*7", OP_SMUAD, 0x00050003u, 0x00070002u, 0);
            run("smuadx 3*7+5*2", OP_SMUADX, 0x00050003u, 0x00070002u, 0);
            run("smusd 3*2-5*7", OP_SMUSD, 0x00050003u, 0x00070002u, 0);
            run("smlsdx 3*7-5*2+100", OP_SMLSDX, 0x00050003u, 0x00070002u, 100);
            // And a 64-bit one: rd is the low word (r0) and rs the high (r3),
            // so 0xFFFFFFFF : 0 plus 5*7 carries into the high word.
            {
                Record in{};
                in.op = OP_SMLALTT;
                in.cond = 14;
                in.size = 4;
                in.rd = 0; in.rn = 1; in.rm = 2; in.rs = 3;
                probe.cpu().r[0] = 0xFFFFFFFFu;
                probe.cpu().r[1] = 0x00050003u;
                probe.cpu().r[2] = 0x00070002u;
                probe.cpu().r[3] = 0;
                const bool ran = probe.runRecord(in);
                printf("  %-28s %s %#x:%#x\n", "smlaltt carries", ran ? "=" : "not run,",
                       probe.cpu().r[3], probe.cpu().r[0]);
            }
            // SSAT and USAT, the source in rm and the width in imm.
            auto sat = [&](const char* name, uint16_t op, uint32_t value, uint32_t bits,
                           uint8_t shift_type, uint8_t shift_amt) {
                Record in{};
                in.op = op;
                in.cond = 14;
                in.size = 4;
                in.rd = 0; in.rm = 1; in.rn = in.rs = 0xFF;
                in.imm = bits;
                in.shift_type = shift_type;
                in.shift_amt = shift_amt;
                probe.cpu().r[0] = 0xDEADBEEFu;
                probe.cpu().r[1] = value;
                const bool ran = probe.runRecord(in);
                printf("  %-28s %s %#x\n", name, ran ? "=" : "not run,", probe.cpu().r[0]);
            };
            sat("usat4 300", OP_USAT, 300, 4, 0, 0);
            sat("usat4 -5", OP_USAT, static_cast<uint32_t>(-5), 4, 0, 0);
            sat("usat8 200", OP_USAT, 200, 8, 0, 0);
            sat("ssat8 300", OP_SSAT, 300, 8, 0, 0);
            sat("ssat8 -300", OP_SSAT, static_cast<uint32_t>(-300), 8, 0, 0);
            sat("ssat16 -5", OP_SSAT, static_cast<uint32_t>(-5), 16, 0, 0);
            sat("ssat32 min", OP_SSAT, 0x80000000u, 32, 0, 0);
            sat("ssat8 0x7f00 asr 8", OP_SSAT, 0x7f00u, 8, SH_ASR, 8);
            // PKHTB: rn's top half over rm's bottom half after an arithmetic
            // right shift, and a missing shift is #32.
            auto pkh = [&](const char* name, uint32_t rn, uint32_t rm, uint8_t shift_type,
                           uint8_t shift_amt) {
                Record in{};
                in.op = OP_PKHTB;
                in.cond = 14;
                in.size = 4;
                in.rd = 0; in.rn = 2; in.rm = 1; in.rs = 0xFF;
                in.shift_type = shift_type;
                in.shift_amt = shift_amt;
                probe.cpu().r[0] = 0xDEADBEEFu;
                probe.cpu().r[1] = rm;
                probe.cpu().r[2] = rn;
                const bool ran = probe.runRecord(in);
                printf("  %-28s %s %#x\n", name, ran ? "=" : "not run,", probe.cpu().r[0]);
            };
            pkh("pkhtb asr 8", 0x12345678u, 0xAABBCCDDu, SH_ASR, 8);
            pkh("pkhtb asr 16", 0x12345678u, 0x8000FFFFu, SH_ASR, 16);
            pkh("pkhtb no shift", 0x12345678u, 0x80000000u, 0, 0);
            // ARMv6's parallel adds and subtracts, with the GE bits they leave,
            // and SEL reading them: RVCT's strlen finds a zero byte with
            // `uadd8 ip, r3, r6; sel ip, r7, r6`, r6 all ones and r7 zero.
            // And APSR.Q, which the register file keeps beside GE in bit 27
            // (the Rust's state::Q): cleared before each, since it is sticky
            // and the saturations above set it, so that each says whether it
            // saturated -- QADD and QDSUB, as an iPhone 5's do, and none of
            // the parallel forms, saturating or not.
            constexpr uint32_t kApsrQ = 1u << 27;
            auto par = [&](const char* name, uint16_t op, uint32_t form, uint32_t rn,
                           uint32_t rm, uint32_t rs) {
                Record in{};
                in.op = op;
                in.cond = 14;
                in.size = 4;
                in.rd = 0; in.rn = 2; in.rm = 1; in.rs = 3;
                in.imm = form;
                probe.cpu().r[0] = 0xDEADBEEFu;
                probe.cpu().r[1] = rm;
                probe.cpu().r[2] = rn;
                probe.cpu().r[3] = rs;
                probe.cpu().ge &= ~kApsrQ;
                const bool ran = probe.runRecord(in);
                printf("  %-28s %s %#x ge %x q %u\n", name, ran ? "=" : "not run,",
                       probe.cpu().r[0], probe.cpu().ge & 0xFu,
                       (probe.cpu().ge & kApsrQ) ? 1u : 0u);
            };
            // form = kind * 8 + operation; kinds s q sh u uq uh, operations
            // add16 asx sax sub16 add8 sub8.
            par("uadd8 strlen", OP_PARALLEL, 3 * 8 + 4, 0x41004243u, 0xFFFFFFFFu, 0);
            par("sel strlen", OP_SEL, 0, 0, 0xFFFFFFFFu, 0);
            par("uadd8 carries", OP_PARALLEL, 3 * 8 + 4, 0x00FF00FFu, 0x01010101u, 0);
            par("sel by those", OP_SEL, 0, 0xAABBCCDDu, 0x11223344u, 0);
            par("usub8 borrows", OP_PARALLEL, 3 * 8 + 5, 0x01020304u, 0x02020202u, 0);
            par("sasx", OP_PARALLEL, 0 * 8 + 1, 0x00050003u, 0x00020001u, 0);
            par("ssub16 negative", OP_PARALLEL, 0 * 8 + 3, 0x00010005u, 0x00020003u, 0);
            par("uqsub16 clamps", OP_PARALLEL, 4 * 8 + 3, 0x00010005u, 0x00020003u, 0);
            par("qadd8 clamps", OP_PARALLEL, 1 * 8 + 4, 0x7F80017Fu, 0x01FF0101u, 0);
            par("shadd16 halves", OP_PARALLEL, 2 * 8 + 0, 0xFFFF0001u, 0xFFFF0001u, 0);
            par("uhsax", OP_PARALLEL, 5 * 8 + 2, 0x00040006u, 0x00020002u, 0);
            par("usad8", OP_USAD8, 0, 0x01020304u, 0x04030201u, 0);
            par("usada8 +100", OP_USADA8, 0, 0x01020304u, 0x04030201u, 100);
            par("qadd saturates", OP_QADD, 0, 1, 0x7FFFFFFFu, 0);
            par("qdsub doubles first", OP_QDSUB, 0, 0x40000000u, 0, 0);
            // And MRS reads GE in 19:16, MSR APSR_g writes it. MRS reads Q in
            // bit 27 and the user mode, 0x10, in the low five bits, as an
            // iPhone 5 does, and MSR APSR_nzcvq writes Q and leaves GE.
            {
                probe.cpu().n = probe.cpu().z = probe.cpu().c = probe.cpu().v = false;
                probe.cpu().ge = 0x5;
                Record in{};
                in.op = OP_MRS;
                in.cond = 14;
                in.size = 4;
                in.rd = 0; in.rn = in.rm = in.rs = 0xFF;
                probe.runRecord(in);
                const uint32_t read = probe.cpu().r[0];
                Record msr = in;
                msr.op = OP_MSR;
                msr.rd = 0xFF; msr.rm = 1;
                msr.extra = 2;
                probe.cpu().r[1] = 0x000A0000u;
                probe.runRecord(msr);
                printf("  mrs reads ge 5 as %#x, msr g writes ge %x\n", read, probe.cpu().ge & 0xFu);
                probe.cpu().ge = 0x5 | kApsrQ;
                probe.runRecord(in);
                const uint32_t with_q = probe.cpu().r[0];
                msr.extra = 1;
                probe.cpu().r[1] = 0;
                probe.runRecord(msr);
                printf("  mrs reads ge 5 and q as %#x, msr nzcvq writes q %u and leaves ge %x\n", with_q,
                       (probe.cpu().ge & kApsrQ) ? 1u : 0u, probe.cpu().ge & 0xFu);
                probe.cpu().ge = 0;
            }
            // UMAAL: rd:rs = rn * rm + rd + rs, which every input at its
            // largest fills to exactly 2^64 - 1 and never past.
            auto umaal = [&](const char* name, uint32_t lo, uint32_t hi, uint32_t rn,
                             uint32_t rm) {
                Record in{};
                in.op = OP_UMAAL;
                in.cond = 14;
                in.size = 4;
                in.rd = 0; in.rs = 1; in.rn = 2; in.rm = 3;
                probe.cpu().r[0] = lo;
                probe.cpu().r[1] = hi;
                probe.cpu().r[2] = rn;
                probe.cpu().r[3] = rm;
                const bool ran = probe.runRecord(in);
                printf("  %-28s %s %#x:%#x\n", name, ran ? "=" : "not run,",
                       probe.cpu().r[1], probe.cpu().r[0]);
            };
            umaal("umaal small", 7, 1, 3, 5);
            umaal("umaal largest", 0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu);
            // An inline Darwin trap: ptrace(PT_DENY_ATTACH) answers success,
            // and a call the kernel does not have still stops the run.
            auto svc = [&](const char* name, uint32_t number) {
                Record in{};
                in.op = OP_SVC;
                in.cond = 14;
                in.size = 2;
                in.imm = 0x80;
                in.rd = in.rn = in.rm = in.rs = 0xFF;
                probe.cpu().r[0] = 31;
                probe.cpu().r[12] = number;
                probe.cpu().c = true;
                const bool ran = probe.runRecord(in);
                printf("  %-28s %s %#x c%d\n", name, ran ? "=" : "not run,", probe.cpu().r[0],
                       probe.cpu().c ? 1 : 0);
            };
            svc("svc ptrace", 26);
            svc("svc unknown", 5);
            // kill(pid, sig) made inline: a number that is no signal is
            // EINVAL with the carry set, signal 0 asks after the process, and
            // a real signal sent to itself still stops the run.
            auto kill_svc = [&](const char* name, uint32_t pid, uint32_t sig) {
                Record in{};
                in.op = OP_SVC;
                in.cond = 14;
                in.size = 2;
                in.imm = 0x80;
                in.rd = in.rn = in.rm = in.rs = 0xFF;
                probe.cpu().r[0] = pid;
                probe.cpu().r[1] = sig;
                probe.cpu().r[12] = 37;
                probe.cpu().c = sig == 0;
                const bool ran = probe.runRecord(in);
                if (ran) printf("  %-28s = %#x c%d\n", name, probe.cpu().r[0],
                                probe.cpu().c ? 1 : 0);
                else printf("  %-28s not run\n", name);
            };
            const uint32_t self = static_cast<uint32_t>(getpid());
            kill_svc("svckill no signal", self, 0xf0000094u);
            kill_svc("svckill signal 32", self, 32);
            kill_svc("svckill signal 0", self, 0);
            kill_svc("svckill signal 0, pid 0", 0, 0);
            kill_svc("svckill signal 0, other", 1, 0);
            kill_svc("svckill other", 1, 15);
            kill_svc("svckill other, no signal", 1, 77);
            kill_svc("svckill itself", self, 6);
            // sysctl({CTL_KERN, KERN_PROC, KERN_PROC_PID, pid}) made inline,
            // as a guest can make it: the kinfo_proc comes back all zero
            // (nobody traces this process) and its length is written back.
            {
                const uint32_t at = 0x50034000u;
                std::string serr;
                if (memory.mapRange(at, 4096, kProtRead | kProtWrite, &serr) && memory.commit(&serr)) {
                    const uint32_t mib = at, oldp = at + 0x100, oldlenp = at + 0x40;
                    memory.write<uint32_t>(mib, 1);
                    memory.write<uint32_t>(mib + 4, 14);
                    memory.write<uint32_t>(mib + 8, 1);
                    memory.write<uint32_t>(mib + 12, 77);
                    for (uint32_t k = 0; k < 492; ++k) memory.write<uint8_t>(oldp + k, 0xAB);
                    memory.write<uint32_t>(oldlenp, 492);
                    Record in{};
                    in.op = OP_SVC;
                    in.cond = 14;
                    in.size = 2;
                    in.imm = 0x80;
                    in.rd = in.rn = in.rm = in.rs = 0xFF;
                    probe.cpu().r[0] = mib;
                    probe.cpu().r[1] = 4;
                    probe.cpu().r[2] = oldp;
                    probe.cpu().r[3] = oldlenp;
                    probe.cpu().r[12] = 202;
                    probe.cpu().c = true;
                    const bool ran = probe.runRecord(in);
                    bool zero = true;
                    for (uint32_t k = 0; k < 492; ++k)
                        if (memory.read<uint8_t>(oldp + k)) zero = false;
                    printf("  svc sysctl own proc         %s %#x c%d, %u bytes, %s\n",
                           ran ? "=" : "not run,", probe.cpu().r[0], probe.cpu().c ? 1 : 0,
                           memory.read<uint32_t>(oldlenp), zero ? "all zero" : "not cleared");
                    memory.write<uint32_t>(mib + 8, 0);  // KERN_PROC_ALL: not answered
                    probe.cpu().r[0] = mib;
                    probe.cpu().r[1] = 3;
                    probe.cpu().r[12] = 202;
                    probe.runRecord(in);
                    printf("  svc sysctl other            %#x c%d\n", probe.cpu().r[0],
                           probe.cpu().c ? 1 : 0);
                }
            }
            // The doubleword exclusive pair, through a reservation and then
            // without one.
            {
                const uint32_t at = 0x50033000u;
                std::string perr;
                if (memory.mapRange(at, 4096, kProtRead | kProtWrite, &perr) && memory.commit(&perr)) {
                    memory.write<uint64_t>(at, 0x1122334455667788ull);
                    Record ld{};
                    ld.op = OP_LDREXD;
                    ld.cond = 14;
                    ld.size = 4;
                    ld.rd = 0; ld.rs = 1; ld.rn = 4; ld.rm = 0xFF;
                    probe.cpu().r[4] = at;
                    probe.runRecord(ld);
                    printf("  ldrexd reads %#x:%#x\n", probe.cpu().r[1], probe.cpu().r[0]);
                    Record st{};
                    st.op = OP_STREXD;
                    st.cond = 14;
                    st.size = 4;
                    st.rd = 5; st.rm = 2; st.rs = 3; st.rn = 4;
                    probe.cpu().r[2] = 0xAAAA0000u;
                    probe.cpu().r[3] = 0xBBBBu;
                    probe.runRecord(st);
                    printf("  strexd stores with status %u, leaving %#llx\n", probe.cpu().r[5],
                           (unsigned long long)memory.read<uint64_t>(at));
                    probe.runRecord(st);
                    printf("  strexd without a reservation: status %u\n", probe.cpu().r[5]);

                    // MRS and MSR: NZCV out to a core register and back in.
                    // clang keeps a split 64-bit compare's carry this way.
                    {
                        Record mrs{};
                        mrs.op = OP_MRS;
                        mrs.cond = 14;
                        mrs.size = 4;
                        mrs.rd = 7; mrs.rn = mrs.rm = mrs.rs = 0xFF;
                        probe.cpu().n = true; probe.cpu().z = false;
                        probe.cpu().c = true; probe.cpu().v = false;
                        // No GE and no Q, so that what is read is the four
                        // flags and the user mode's 0x10 below them.
                        probe.cpu().ge = 0;
                        probe.runRecord(mrs);
                        printf("  mrs reads n.c. as %#x\n", probe.cpu().r[7]);
                        Record msr{};
                        msr.op = OP_MSR;
                        msr.cond = 14;
                        msr.size = 4;
                        msr.rm = 7; msr.rd = msr.rn = msr.rs = 0xFF;
                        msr.extra = 1;
                        probe.cpu().r[7] = 0x60000000u;  // z and c
                        probe.runRecord(msr);
                        printf("  msr nzcvq writes nzcv %d%d%d%d\n", probe.cpu().n, probe.cpu().z,
                               probe.cpu().c, probe.cpu().v);
                        msr.extra = 0;
                        probe.cpu().r[7] = 0xF0000000u;
                        probe.runRecord(msr);
                        printf("  msr g leaves nzcv %d%d%d%d\n", probe.cpu().n, probe.cpu().z,
                               probe.cpu().c, probe.cpu().v);
                    }

                    // TPIDRURO against the pthread key calls: a value set
                    // through pthread_setspecific is the word at the key's
                    // slot in the array the register names, and a word
                    // written there is what pthread_getspecific answers.
                    std::string serr;
                    const uint32_t keyp = at + 0x100;
                    probe.cpu().r[0] = keyp;
                    probe.cpu().r[1] = 0;
                    bridge.libc().call("_pthread_key_create", probe, bridge, &serr);
                    const uint32_t key = memory.read<uint32_t>(keyp);
                    probe.cpu().r[0] = key;
                    probe.cpu().r[1] = 0xC0FFEEu;
                    bridge.libc().call("_pthread_setspecific", probe, bridge, &serr);
                    Record mrc{};
                    mrc.op = OP_MRC_TPIDRURO;
                    mrc.cond = 14;
                    mrc.size = 4;
                    mrc.rd = 6; mrc.rn = mrc.rm = mrc.rs = 0xFF;
                    probe.cpu().r[6] = 0;
                    probe.runRecord(mrc);
                    const uint32_t base = probe.cpu().r[6] & ~3u;
                    printf("  tpidruro names an array: %s\n", base && memory.isMapped(base) ? "yes" : "no");
                    if (base && memory.isMapped(base)) {
                        printf("  slot 0 is the thread's own block: %s\n",
                               memory.read<uint32_t>(base) == base - ObjCBridge::kThreadTsdOffset
                                   ? "yes" : "no");
                        printf("  setspecific's value is at the key's slot: %#x\n",
                               memory.read<uint32_t>(base + key * 4));
                        memory.write<uint32_t>(base + key * 4, 0xBEEFu);
                        probe.cpu().r[0] = key;
                        bridge.libc().call("_pthread_getspecific", probe, bridge, &serr);
                        printf("  getspecific reads the slot: %#x\n", probe.cpu().r[0]);
                        probe.cpu().r[0] = key;
                        bridge.libc().call("_pthread_key_delete", probe, bridge, &serr);
                        printf("  a deleted key's slot is cleared: %#x\n",
                               memory.read<uint32_t>(base + key * 4));
                    }
                }
            }
            return 0;
        }

// Part of core/host/m32run.cpp: main's probe --cfcontext.
        if (do_cfcontext) {
            hdr("the guest's retain and release of a CoreFoundation context's info");
            // A timer, an observer, a file descriptor and a run loop source
            // are made with a context, and a stream, a host and a net service
            // are given a client with one: version, info, retain, release,
            // copyDescription. CoreFoundation calls retain on the info when it
            // makes the object or sets the client and keeps what retain
            // answers; it hands that to every callback, takes a hold of its
            // own around each callout of a timer, a descriptor and a stream,
            // and calls release when it lets go -- at the invalidation, at a
            // source's deallocation, at a client's replacement. Here every one
            // of those is the guest's own function, and every call is made
            // through the call's trap, as a guest makes it.
            //
            // The info is a record of the guest's with a count, which the
            // guest's own reference is one of: retain counts itself and adds
            // one, release counts itself and takes one away, and the record
            // is let go of when the count reaches nothing. The callouts count
            // themselves on the info they are handed, and count apart the
            // calls handed one that was let go of.
            //
            //   retain(p):  ++p->retains; ++p->count; p->retained_arg = p;
            //               return p->answer;
            //   release(p): ++p->releases; p->released_arg = p; drop(p);
            //   drop(p):    if (--p->count == 0) p->freed = 1;
            //   callout_rN: note(the info, from rN)
            //   note(p):    if (!p) return; ++p->calls; p->seen = p;
            //               if (p->freed) ++p->dead_calls;
            static const uint32_t kCode[] = {
                0xe5901004, 0xe2811001, 0xe5801004, 0xe5901000,  // retain
                0xe2811001, 0xe5801000, 0xe5800020, 0xe590000c,
                0xe12fff1e, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe5901008, 0xe2811001, 0xe5801008, 0xe5800024,  // release
                0xe5901000, 0xe2511001, 0xe5801000, 0x03a01001,  // drop
                0x05801010, 0xe12fff1e, 0xe320f000, 0xe320f000,
                0xea000006, 0xe1a00001, 0xea000004, 0xe1a00002,  // callout_r0..r3
                0xea000002, 0xe1a00003, 0xea000000, 0xe320f000,
                0xe3500000, 0x012fff1e, 0xe5901014, 0xe2811001,  // note
                0xe5801014, 0xe5800018, 0xe5901010, 0xe3510000,
                0x1590101c, 0x12811001, 0x1580101c, 0xe12fff1e,
            };
            const uint32_t scratch = 0xB6000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            memcpy(memory.host(scratch), kCode, sizeof kCode);
            // The one way code outside an image is run at all; see
            // noteCodeCopiedOutOfAnImage.
            noteCodeCopiedOutOfAnImage(scratch, sizeof kCode);
            const uint32_t retain_fn = scratch + 0x00, release_fn = scratch + 0x30;
            const uint32_t drop_fn = scratch + 0x40;
            const uint32_t callout_r0 = scratch + 0x60, callout_r1 = scratch + 0x64;
            const uint32_t callout_r2 = scratch + 0x6c, callout_r3 = scratch + 0x74;
            // The record's words; the offsets are the ones assembled above.
            enum : uint32_t {
                kCount = 0, kRetains = 4, kReleases = 8, kAnswer = 12, kFreed = 16,
                kCalls = 20, kSeen = 24, kDeadCalls = 28, kRetainedArg = 32,
                kReleasedArg = 36,
            };
            const uint32_t stack_top = scratch + 0x10000 - 256;

            Interpreter probe(img, memory, loader);
            // A C function through its trap, as the guest's call arrives: the
            // registers, then the words above sp. A call that returns moves the
            // pc to lr, which is what says it completed -- and so what has a
            // Create function's answer written down as the guest's.
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs,
                            std::initializer_list<uint32_t> stack = {}) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                uint32_t i = 0;
                for (uint32_t v : regs) probe.cpu().r[i++] = v;
                i = 0;
                for (uint32_t v : stack) memory.write<uint32_t>(stack_top + 4 * i++, v);
                probe.cpu().lr() = 0;
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (!trap || idx == UINT32_MAX) {
                    printf("  no trap for %s\n", sym);
                    return ~0u;
                }
                probe.cpu().pc() = trap;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %s: \033[33m%s\033[0m\n", sym, br.error.c_str());
                    return ~0u;
                }
                return probe.cpu().r[0];
            };
            uint32_t next = scratch + 0x1000;
            // An info with one reference, the guest's own, whose retain answers
            // itself.
            auto info = [&]() -> uint32_t {
                const uint32_t at = next;
                next += 0x40;
                memset(memory.host(at), 0, 0x40);
                memory.write<uint32_t>(at + kCount, 1);
                memory.write<uint32_t>(at + kAnswer, at);
                return at;
            };
            // A context as the guest lays it out: version zero, the info,
            // retain and release, and every word after them zero.
            auto context = [&](uint32_t of, uint32_t retain, uint32_t release) -> uint32_t {
                const uint32_t at = next;
                next += 0x40;
                memset(memory.host(at), 0, 0x40);
                memory.write<uint32_t>(at + 4, of);
                memory.write<uint32_t>(at + 8, retain);
                memory.write<uint32_t>(at + 12, release);
                return at;
            };
            auto at = [&](uint32_t record, uint32_t offset) {
                return memory.read<uint32_t>(record + offset);
            };
            // The guest letting go of its own reference: its own code.
            auto drop = [&](uint32_t record) {
                std::string why;
                if (!bridge.callGuestPointer(drop_fn, {record}, {}, nullptr, &why))
                    printf("  the guest's drop FAILED: %s\n", why.c_str());
            };
            auto yes = [](bool b) { return b ? "yes" : "no"; };
            auto turn = [](double seconds) {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
            };
            const uint32_t rl = call("_CFRunLoopGetCurrent", {});
            const uint32_t mode = bridge.handleFor((void*)kCFRunLoopDefaultMode);
            // (allocator, fire date, interval, flags, order, callout, context):
            // the date in r1:r2, the interval across r3 and the first stack
            // word. A one-shot timer due now.
            auto timer = [&](uint32_t callout, uint32_t ctx) {
                const double now = CFAbsoluteTimeGetCurrent();
                uint64_t bits;
                memcpy(&bits, &now, 8);
                return call("_CFRunLoopTimerCreate",
                            {0, static_cast<uint32_t>(bits), static_cast<uint32_t>(bits >> 32), 0},
                            {0, 0, 0, callout, ctx});
            };

            // Each line is a name, what it says, and the answer after the
            // colon; tests/checks reads them by name.
            auto say = [](const char* label, const std::string& v) {
                printf("  %s: %s\n", label, v.c_str());
            };
            auto n = [](uint32_t v) { return std::to_string(v); };
            auto both = [](const std::string& a, const std::string& b) { return a + " " + b; };

            // ---- a timer
            {
                const uint32_t s = info();
                const uint32_t t = timer(callout_r1, context(s, retain_fn, release_fn));
                say("timer: retained when it is made, with its info",
                    both(n(at(s, kRetains)), yes(at(s, kRetainedArg) == s)));
                drop(s);
                say("timer: the guest's own reference let go, the info still held",
                    yes(!at(s, kFreed)));
                call("_CFRunLoopAddTimer", {rl, t, mode});
                turn(0.05);
                say("timer: fired once, its callout given the info, never one let go of",
                    both(yes(at(s, kCalls) == 1 && at(s, kSeen) == s), yes(!at(s, kDeadCalls))));
                say("timer: retained and released in all, around the callout and at the "
                    "invalidation that ends a one-shot timer",
                    both(n(at(s, kRetains)), n(at(s, kReleases))));
                say("timer: the last release lets the info go", yes(at(s, kFreed)));
                call("_CFRelease", {t});
                say("timer: its CFRelease releases nothing more", yes(at(s, kReleases) == 2));
            }
            {
                // Never scheduled: released at the invalidation, and the
                // context reads back the guest's own functions.
                const uint32_t s = info();
                const uint32_t t = timer(callout_r1, context(s, retain_fn, release_fn));
                const uint32_t back = next;
                next += 0x40;
                auto context_says = [&] {
                    call("_CFRunLoopTimerGetContext", {t, back});
                    return both(both(n(at(back, 4) == s ? 1 : at(back, 4) == 0 ? 0 : 2),
                                     yes(at(back, 8) == retain_fn)),
                                yes(at(back, 12) == release_fn));
                };
                say("unscheduled timer: its context's info (1 the guest's, 0 none), retain, "
                    "release", context_says());
                const uint32_t before = at(s, kReleases);
                call("_CFRunLoopTimerInvalidate", {t});
                turn(0.02);  // the release is entered from the main queue
                say("unscheduled timer: released before its invalidation, and at it",
                    both(n(before), n(at(s, kReleases) - before)));
                say("unscheduled timer: after it, its context's info, retain, release",
                    context_says());
                call("_CFRelease", {t});
            }
            {
                // A retain that answers another info than it was asked
                // about: that one is what the callout is given and what is
                // released after.
                const uint32_t s = info(), other = info();
                memory.write<uint32_t>(s + kAnswer, other);
                const uint32_t t = timer(callout_r1, context(s, retain_fn, release_fn));
                call("_CFRunLoopAddTimer", {rl, t, mode});
                turn(0.05);
                say("timer whose retain answers another info: the callout given that one",
                    yes(at(other, kCalls) == 1 && at(other, kSeen) == other &&
                        at(s, kCalls) == 0));
                say("timer whose retain answers another info: that one retained and released, "
                    "the one it was made with retained and released",
                    both(both(n(at(other, kRetains)), n(at(other, kReleases))),
                         both(n(at(s, kRetains)), n(at(s, kReleases)))));
                call("_CFRelease", {t});
            }
            {
                // A null function is not called, and the other one still is,
                // when CoreFoundation calls it: a release with no retain only
                // at the invalidation, since the hold around a callout is
                // taken by retain.
                const uint32_t none = info(), kept = info(), freed = info();
                const uint32_t t1 = timer(callout_r1, context(none, 0, 0));
                const uint32_t t2 = timer(callout_r1, context(kept, retain_fn, 0));
                const uint32_t t3 = timer(callout_r1, context(freed, 0, release_fn));
                for (uint32_t t : {t1, t2, t3}) call("_CFRunLoopAddTimer", {rl, t, mode});
                turn(0.05);
                say("timer with neither function: the callout has its info, nothing else is "
                    "called",
                    yes(at(none, kCalls) == 1 && at(none, kSeen) == none &&
                        !at(none, kRetains) && !at(none, kReleases)));
                say("timer with a retain and no release: retained, released",
                    both(n(at(kept, kRetains)), n(at(kept, kReleases))));
                say("timer with a release and no retain: retained, released",
                    both(n(at(freed, kRetains)), n(at(freed, kReleases))));
                for (uint32_t t : {t1, t2, t3}) call("_CFRelease", {t});
            }

            // ---- a release CoreFoundation makes holding the object's lock
            //
            // A timer's and an observer's release at their invalidation are
            // made holding the object's own lock, and a thread inside the
            // bridge may be asking that object something. Here one thread
            // holds the bridge, another invalidates the object from outside
            // it, as the run loop's thread does a one-shot timer, and a third
            // asks the object for something that takes its lock: none of them
            // waits for another, and the release is made afterwards.
            auto held_elsewhere = [&](const char* label, CFTypeRef object, uint32_t s,
                                      void (*invalidate)(CFTypeRef), void (*ask)(CFTypeRef)) {
                std::atomic<bool> held{false}, let_go{false}, invalidated{false}, asked{false};
                std::thread holder([&] {
                    BridgeSection section(bridge);
                    held = true;
                    while (!let_go.load()) usleep(1000);
                });
                while (!held.load()) usleep(1000);
                std::thread invalidator([&] {
                    invalidate(object);
                    invalidated = true;
                });
                usleep(100000);
                std::thread asker([&] {
                    ask(object);
                    asked = true;
                });
                for (int i = 0; i < 1000 && !(invalidated.load() && asked.load()); ++i) usleep(1000);
                const bool both_back = invalidated.load() && asked.load();
                const uint32_t meanwhile = at(s, kReleases);
                let_go = true;
                holder.join();
                invalidator.join();
                asker.join();
                turn(0.05);
                std::string what = std::string(label) + ": invalidated outside the bridge while "
                                   "another thread holds it, the invalidation and a third "
                                   "thread's call on it come back, released meanwhile and after";
                say(what.c_str(), both(yes(both_back), both(n(meanwhile), n(at(s, kReleases)))));
            };
            {
                const uint32_t s = info();
                const uint32_t t = timer(callout_r1, context(s, retain_fn, release_fn));
                held_elsewhere(
                    "timer", bridge.objectFor(t), s,
                    [](CFTypeRef o) { CFRunLoopTimerInvalidate((CFRunLoopTimerRef)o); },
                    [](CFTypeRef o) { (void)CFRunLoopTimerGetNextFireDate((CFRunLoopTimerRef)o); });
                call("_CFRelease", {t});
                const uint32_t so = info();
                const uint32_t o = call("_CFRunLoopObserverCreate", {0, 0x0FFFFFFF, 1, 0},
                                        {callout_r2, context(so, retain_fn, release_fn)});
                held_elsewhere(
                    "observer", bridge.objectFor(o), so,
                    [](CFTypeRef x) { CFRunLoopObserverInvalidate((CFRunLoopObserverRef)x); },
                    [](CFTypeRef x) { CFRunLoopObserverInvalidate((CFRunLoopObserverRef)x); });
                call("_CFRelease", {o});
            }
            {
                // A release CoreFoundation makes while a hold of its own is
                // out -- one around a callout, taken under its lock -- is put
                // off until that hold is given back, so that nothing releases
                // the info between CoreFoundation's hold and the callout's.
                const uint32_t s = info();
                const uint32_t t = timer(callout_r1, context(s, retain_fn, release_fn));
                CFRunLoopTimerContext hc{};
                CFRunLoopTimerGetContext((CFRunLoopTimerRef)bridge.objectFor(t), &hc);
                if (hc.retain) hc.retain(hc.info);
                call("_CFRunLoopTimerInvalidate", {t});
                turn(0.02);
                const uint32_t out = at(s, kReleases);
                if (hc.release) hc.release(hc.info);
                turn(0.02);
                say("timer invalidated while a hold of CoreFoundation's is out: released while "
                    "it is out, and once it is given back",
                    both(n(out), n(at(s, kReleases))));
                call("_CFRelease", {t});
            }
            {
                // A timer of another kind standing where one of these was, as
                // a timer made with a handler or an NSTimer may once it has
                // gone: its context names nothing of that one's record.
                const uint32_t s = info();
                const uint32_t t = timer(callout_r1, context(s, retain_fn, release_fn));
                call("_CFRunLoopTimerInvalidate", {t});
                turn(0.02);
                CFRunLoopTimerRef plain = CFRunLoopTimerCreate(
                    nullptr, CFAbsoluteTimeGetCurrent() + 1000, 0, 0, 0,
                    [](CFRunLoopTimerRef, void*) {}, nullptr);
                const uint32_t hp = bridge.handleFor((void*)plain);
                const void* gone = bridge.objectFor(t);
                for (auto& c : bridge.cf_callouts_)
                    if (c.object == gone) c.object = plain;
                const uint32_t back = next;
                next += 0x40;
                memset(memory.host(back), 0xEE, 20);
                call("_CFRunLoopTimerGetContext", {hp, back});
                say("a timer with no record where an invalidated one's record points: its "
                    "context's info, retain, release",
                    both(both(n(at(back, 4)), n(at(back, 8))), n(at(back, 12))));
                CFRunLoopTimerInvalidate(plain);
                CFRelease(plain);
                call("_CFRelease", {t});
            }

            // ---- an observer: no hold around its callout, released at its
            // invalidation
            {
                const uint32_t s = info();
                const uint32_t o = call("_CFRunLoopObserverCreate", {0, 0x0FFFFFFF, 1, 0},
                                        {callout_r2, context(s, retain_fn, release_fn)});
                say("observer: retained when it is made, with its info",
                    both(n(at(s, kRetains)), yes(at(s, kRetainedArg) == s)));
                drop(s);
                call("_CFRunLoopAddObserver", {rl, o, mode});
                turn(0.02);
                say("observer: its callout given the info, never one let go of",
                    both(yes(at(s, kCalls) > 0 && at(s, kSeen) == s), yes(!at(s, kDeadCalls))));
                say("observer: retained and released before its invalidation",
                    both(n(at(s, kRetains)), n(at(s, kReleases))));
                call("_CFRunLoopObserverInvalidate", {o});
                turn(0.02);
                say("observer: released by its invalidation, which lets the info go",
                    both(n(at(s, kReleases)), yes(at(s, kFreed))));
                call("_CFRelease", {o});
            }

            // ---- a file descriptor: a hold around its callout, released at
            // its invalidation
            {
                const uint32_t fds = next;
                next += 0x10;
                call("_pipe", {fds});
                const uint32_t rfd = at(fds, 0), wfd = at(fds, 4);
                const uint32_t s = info();
                const uint32_t f = call("_CFFileDescriptorCreate", {0, rfd, 0, callout_r2},
                                        {context(s, retain_fn, release_fn)});
                say("file descriptor: made, and retained when it is made",
                    both(yes(f != 0 && f != ~0u), n(at(s, kRetains))));
                drop(s);
                call("_CFFileDescriptorEnableCallBacks", {f, 1});
                const uint32_t src = call("_CFFileDescriptorCreateRunLoopSource", {0, f, 0});
                call("_CFRunLoopAddSource", {rl, src, mode});
                if (write(static_cast<int>(wfd), "x", 1) != 1) printf("  the pipe took no byte\n");
                turn(0.05);
                say("file descriptor: its callout given the info, never one let go of",
                    both(yes(at(s, kCalls) == 1 && at(s, kSeen) == s), yes(!at(s, kDeadCalls))));
                say("file descriptor: retained and released in all, around the callout",
                    both(n(at(s, kRetains)), n(at(s, kReleases))));
                call("_CFFileDescriptorInvalidate", {f});
                turn(0.02);
                say("file descriptor: released by its invalidation, which lets the info go",
                    both(n(at(s, kReleases)), yes(at(s, kFreed))));
                call("_CFRunLoopRemoveSource", {rl, src, mode});
                call("_CFRelease", {src});
                call("_CFRelease", {f});
                call("_close", {rfd});
                call("_close", {wfd});
            }

            // ---- a run loop source: no hold around perform, released only
            // when it is deallocated -- which is when the guest has let go of
            // it and so has the loop, at the end of a turn
            auto source = [&](uint32_t of) {
                const uint32_t ctx = context(of, retain_fn, release_fn);
                memory.write<uint32_t>(ctx + 36, callout_r0);  // perform
                return call("_CFRunLoopSourceCreate", {0, 0, ctx});
            };
            {
                const uint32_t s = info();
                const uint32_t src = source(s);
                say("source: retained when it is made, with its info",
                    both(n(at(s, kRetains)), yes(at(s, kRetainedArg) == s)));
                drop(s);
                call("_CFRunLoopAddSource", {rl, src, mode});
                call("_CFRunLoopSourceSignal", {src});
                turn(0.02);
                say("source: performed with the info, never one let go of",
                    both(yes(at(s, kCalls) == 1 && at(s, kSeen) == s), yes(!at(s, kDeadCalls))));
                call("_CFRunLoopRemoveSource", {rl, src, mode});
                call("_CFRunLoopSourceInvalidate", {src});
                say("source: released by the perform, the remove and the invalidation",
                    n(at(s, kReleases)));
                call("_CFRelease", {src});
                say("source: released by the guest's CFRelease, within the turn",
                    n(at(s, kReleases)));
                bridge.sweepTransientHandles();
                say("source: released once the turn is over, which lets the info go",
                    both(n(at(s, kReleases)), yes(at(s, kFreed))));
            }
            {
                // Let go of while it is still on the loop: the loop holds it,
                // the word still names it, and the release comes when the
                // loop lets go.
                const uint32_t s = info();
                const uint32_t src = source(s);
                call("_CFRunLoopAddSource", {rl, src, mode});
                call("_CFRelease", {src});
                bridge.sweepTransientHandles();
                say("source let go of on a loop: released at the turn's end",
                    n(at(s, kReleases)));
                call("_CFRunLoopSourceSignal", {src});
                turn(0.02);
                say("source let go of on a loop: its word still signals it, performed",
                    n(at(s, kCalls)));
                call("_CFRunLoopSourceInvalidate", {src});
                say("source let go of on a loop: released once the invalidation takes it off",
                    n(at(s, kReleases)));
            }

            // ---- a stream's client: a hold around each delivery, released
            // when the client is replaced or taken away
            {
                static const UInt8 bytes[3] = {'a', 'b', 'c'};
                CFReadStreamRef stream =
                    CFReadStreamCreateWithBytesNoCopy(nullptr, bytes, 3, kCFAllocatorNull);
                const uint32_t h = bridge.handleFor((void*)stream);
                CFRelease(stream);
                const uint32_t s = info();
                call("_CFReadStreamSetClient", {h, 3, callout_r2, context(s, retain_fn, release_fn)});
                say("stream client: retained when it is set, with its info",
                    both(n(at(s, kRetains)), yes(at(s, kRetainedArg) == s)));
                drop(s);
                call("_CFReadStreamScheduleWithRunLoop", {h, rl, mode});
                call("_CFReadStreamOpen", {h});
                turn(0.05);
                say("stream client: its callback given the info, never one let go of",
                    both(yes(at(s, kCalls) > 0 && at(s, kSeen) == s), yes(!at(s, kDeadCalls))));
                say("stream client: a hold around each delivery, given back after it",
                    yes(at(s, kReleases) > 0 && at(s, kRetains) == at(s, kReleases) + 1));
                const uint32_t before = at(s, kReleases);
                const uint32_t s2 = info();
                call("_CFReadStreamSetClient",
                     {h, 3, callout_r2, context(s2, retain_fn, release_fn)});
                say("stream client: set again, the one before released and let go, the new "
                    "one retained",
                    both(both(n(at(s, kReleases) - before), yes(at(s, kFreed))),
                         n(at(s2, kRetains))));
                call("_CFReadStreamSetClient", {h, 0, 0, 0});
                say("stream client: taken away, the new one released", n(at(s2, kReleases)));
                call("_CFReadStreamUnscheduleFromRunLoop", {h, rl, mode});
                call("_CFReadStreamClose", {h});
            }

            // ---- a host's and a net service's client, and a browser:
            // released when the client is taken away or the browser
            // invalidated. Nothing is resolved, searched for or published.
            {
                // Made through their traps, as a guest makes them, with the
                // guest's own strings.
                auto cfstr = [&](const char* text) {
                    const uint32_t at = next;
                    next += 0x40;
                    memcpy(memory.host(at), text, strlen(text) + 1);
                    return call("_CFStringCreateWithCString", {0, at, 0x08000100});
                };
                const uint32_t h = call("_CFHostCreateWithName", {0, cfstr("localhost")});
                const uint32_t s = info();
                call("_CFHostSetClient", {h, callout_r3, context(s, retain_fn, release_fn)});
                const uint32_t set = at(s, kRetains);
                call("_CFHostSetClient", {h, 0, 0});
                say("host client: retained when it is set, released when it is taken away",
                    both(n(set), n(at(s, kReleases))));
                // (allocator, domain, type, name, port), the port on the stack.
                const uint32_t sv = call("_CFNetServiceCreate",
                                         {0, cfstr("local."), cfstr("_ios32probe._tcp"),
                                          cfstr("probe")},
                                         {0});
                const uint32_t ns = info();
                call("_CFNetServiceSetClient",
                     {sv, callout_r2, context(ns, retain_fn, release_fn)});
                const uint32_t nset = at(ns, kRetains);
                call("_CFNetServiceSetClient", {sv, 0, 0});
                say("net service client: retained when it is set, released when it is taken "
                    "away", both(n(nset), n(at(ns, kReleases))));
                const uint32_t b = info();
                const uint32_t browser = call("_CFNetServiceBrowserCreate",
                                              {0, callout_r0, context(b, retain_fn, release_fn)});
                const uint32_t bmade = at(b, kRetains);
                call("_CFNetServiceBrowserInvalidate", {browser});
                say("browser: retained when it is made, released at its invalidation",
                    both(n(bmade), n(at(b, kReleases))));
                // A proxy configuration request, answered DIRECT through the
                // guest's callback (client, proxies, error) from the source
                // the guest puts on its loop: released when the source comes
                // off it.
                const uint32_t pc = info();
                const uint32_t url = call("_CFURLCreateWithString",
                                          {0, cfstr("http://proxy.invalid/proxy.pac"), 0});
                const uint32_t psrc =
                    call("_CFNetworkExecuteProxyAutoConfigurationURL",
                         {url, url, callout_r0, context(pc, retain_fn, release_fn)});
                const uint32_t pmade = at(pc, kRetains);
                call("_CFRunLoopAddSource", {rl, psrc, mode});
                turn(0.02);
                say("proxy configuration: retained when it is asked for, its callback given "
                    "the info",
                    both(n(pmade), yes(at(pc, kCalls) == 1 && at(pc, kSeen) == pc)));
                const uint32_t ran = at(pc, kReleases);
                call("_CFRunLoopRemoveSource", {rl, psrc, mode});
                say("proxy configuration: released after the callback, and when the source "
                    "comes off its loop", both(n(ran), n(at(pc, kReleases))));
            }

            // ---- last, since the guest is stopped from here: a stream client
            // with a retain and no release, whose deliveries come after every
            // call into the guest has begun to be refused. Nothing would free
            // a copy of its record, and none is made.
            {
                static const UInt8 bytes[3] = {'d', 'e', 'f'};
                CFReadStreamRef stream =
                    CFReadStreamCreateWithBytesNoCopy(nullptr, bytes, 3, kCFAllocatorNull);
                const uint32_t h = bridge.handleFor((void*)stream);
                CFRelease(stream);
                const uint32_t s = info();
                call("_CFReadStreamSetClient", {h, 3, callout_r2, context(s, retain_fn, 0)});
                call("_CFReadStreamScheduleWithRunLoop", {h, rl, mode});
                call("_CFReadStreamOpen", {h});
                const long before = guestInfoCopiesAlive();
                bridge.noteGuestQuit();
                turn(0.05);
                say("stream client with a retain and no release, delivered to once the guest "
                    "is refused: copies of its record made",
                    n(static_cast<uint32_t>(guestInfoCopiesAlive() - before)));
            }
            return 0;
        }

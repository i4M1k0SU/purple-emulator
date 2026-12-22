// Part of core/host/m32run.cpp: main's probe --plainstruct.
        if (do_plainstruct) {
            hdr("a struct of doubles, asked for with no arguments");
            // A guest asks a picture its -size and a view its -frame through
            // objc_msgSend_stret, and the framework's answer is doubles where
            // the guest's is floats. The bridge makes the send as a typed call
            // (ObjCBridge::msgSendPlainStruct) where the method takes nothing
            // and answers one to eight doubles, and through NSInvocation
            // otherwise. A class is made here with a method of each shape, and
            // each is sent as a guest sends it: what came back, whether
            // anything past the struct was written, how many times the method
            // ran, and which of the two ways the send went. Then one of them a
            // great many times, for what a send costs.
            //
            // With IOS32_NOPLAINSTRUCT in the environment every send goes
            // through NSInvocation, which is the other half of the comparison.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0500000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            const uint32_t stret =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend_stret"));
            if (stret == UINT32_MAX) {
                printf("  this image imports no objc_msgSend_stret\n");
                return 1;
            }

            struct D2 { double v[2]; };
            struct D3 { double v[3]; };
            struct D4 { double v[4]; };
            struct D6 { double v[6]; };
            struct Q2 { uint64_t v[2]; };
            static int ran = 0;
            static double scale = 1.0;
            using Imp = void (*)(void);
            Class base = objc_allocateClassPair(objc_getClass("NSObject"),
                                                "Ios32ProbePlainStruct", 0);
            auto add = [&](Class c, const char* name, Imp imp, const char* enc) {
                class_addMethod(c, sel_registerName(name), reinterpret_cast<IMP>(imp), enc);
            };
            add(base, "size", reinterpret_cast<Imp>(+[](void*, SEL) -> D2 {
                    ++ran;
                    return {{320.5 * scale, 480.25 * scale}};
                }), "{CGSize=dd}16@0:8");
            add(base, "center", reinterpret_cast<Imp>(+[](void*, SEL) -> D2 {
                    ++ran;
                    return {{-1.5, 1e-3}};
                }), "{CGPoint=dd}16@0:8");
            add(base, "frame", reinterpret_cast<Imp>(+[](void*, SEL) -> D4 {
                    ++ran;
                    return {{1.5, 2.5, 3.5, 4.5}};
                }), "{CGRect={CGPoint=dd}{CGSize=dd}}16@0:8");
            add(base, "contentInset", reinterpret_cast<Imp>(+[](void*, SEL) -> D4 {
                    ++ran;
                    return {{20, 0, 44, 0.5}};
                }), "{UIEdgeInsets=dddd}16@0:8");
            add(base, "transform", reinterpret_cast<Imp>(+[](void*, SEL) -> D6 {
                    ++ran;
                    return {{0, 1, -1, 0, 160.25, 240.75}};
                }), "{CGAffineTransform=dddddd}16@0:8");
            // Three doubles under a name CoreGraphics does not own: whatever
            // width the bridge gives them is the width they are compared at
            // below, on both ways.
            add(base, "probeVector", reinterpret_cast<Imp>(+[](void*, SEL) -> D3 {
                    ++ran;
                    return {{0.25, 0.5, 0.75}};
                }), "{Ios32ProbeVector=ddd}16@0:8");
            // Not doubles, so not the typed call's.
            add(base, "probeRange", reinterpret_cast<Imp>(+[](void*, SEL) -> Q2 {
                    ++ran;
                    return {{7, 9}};
                }), "{_NSRange=QQ}16@0:8");
            // An argument, so not the typed call's either.
            add(base, "sizeScaledBy:", reinterpret_cast<Imp>(+[](void*, SEL, double by) -> D2 {
                    ++ran;
                    return {{10 * by, 20 * by}};
                }), "{CGSize=dd}24@0:8d16");
            add(base, "raisingSize", reinterpret_cast<Imp>(+[](void*, SEL) -> D2 {
                    ++ran;
                    using Make = void* (*)(void*, SEL, CFStringRef, CFStringRef, void*);
                    void* e = reinterpret_cast<Make>(objc_msgSend)(
                        (void*)objc_getClass("NSException"),
                        sel_registerName("exceptionWithName:reason:userInfo:"),
                        CFSTR("Ios32ProbeRaise"), CFSTR("the probe's method raised"),
                        nullptr);
                    objc_exception_throw((id)e);
                }), "{CGSize=dd}16@0:8");
            // Itself, for the cost of a send that marshals nothing.
            add(base, "probeSelf", reinterpret_cast<Imp>(+[](void* self, SEL) -> void* {
                    ++ran;
                    return self;
                }), "@16@0:8");
            // And on the class itself.
            add(object_getClass((id)base), "screenSize",
                reinterpret_cast<Imp>(+[](void*, SEL) -> D2 {
                    ++ran;
                    return {{768, 1024}};
                }), "{CGSize=dd}16@0:8");
            objc_registerClassPair(base);
            Class sub = objc_allocateClassPair(base, "Ios32ProbePlainStructSub", 0);
            objc_registerClassPair(sub);

            using Make = void* (*)(void*, SEL);
            auto made = [&](Class c) {
                return bridge.handleFor(reinterpret_cast<Make>(objc_msgSend)(
                    reinterpret_cast<Make>(objc_msgSend)((void*)c, sel_registerName("alloc")),
                    sel_registerName("init")));
            };
            const uint32_t obj = made(base);
            const uint32_t sub_obj = made(sub);
            const uint32_t cls = bridge.handleFor((void*)base);

            const uint32_t ret = scratch + 0x400;
            const uint32_t back = scratch + 0x2000;  // where the guest would go on
            // One send, as objc_msgSend_stret has it: the buffer, the receiver,
            // the selector, and whatever follows.
            auto send = [&](uint32_t receiver, const char* sel, uint32_t r3,
                            std::string* why) {
                probe.cpu().r[0] = ret;
                probe.cpu().r[1] = receiver;
                probe.cpu().r[2] = bridge.guestSelector(sel);
                probe.cpu().r[3] = r3;
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                BridgeResult br = bridge.dispatch(probe, stret);
                if (why) *why = br.handled ? "" : br.error;
                return br.handled;
            };
            // What a send left in a buffer of `bytes` with 0xEE all round it.
            auto asked = [&](const char* what, uint32_t receiver, const char* sel,
                             uint32_t bytes, bool as_double = false, uint32_t r3 = 0) {
                memset(memory.host(ret - 16), 0xEE, 128);
                ran = 0;
                const uint64_t fast_before = bridge.plainStructSends();
                std::string why;
                const bool handled = send(receiver, sel, r3, &why);
                std::string out;
                char buf[48];
                if (!handled) {
                    out = "declined: " + why;
                } else {
                    for (uint32_t off = 0; off < bytes; off += as_double ? 8 : 4) {
                        if (as_double) {
                            double d;
                            memcpy(&d, memory.host(ret + off), 8);
                            snprintf(buf, sizeof buf, "%s%.9g", off ? " " : "", d);
                        } else {
                            float f;
                            memcpy(&f, memory.host(ret + off), 4);
                            snprintf(buf, sizeof buf, "%s%.9g", off ? " " : "", f);
                        }
                        out += buf;
                    }
                    if (probe.cpu().r[0] != ret) out += " +r0 moved";
                    if (probe.cpu().pc() != back) out += " +not returned";
                }
                // Nothing before the buffer and nothing past the struct.
                const uint8_t* at = memory.host(ret - 16);
                for (uint32_t i = 0; i < 128; ++i) {
                    if (i >= 16 && i < 16 + bytes) continue;
                    if (at[i] != 0xEE) {
                        out += " +overrun";
                        break;
                    }
                }
                snprintf(buf, sizeof buf, "; ran %d; %s", ran,
                         bridge.plainStructSends() != fast_before ? "typed call"
                                                                  : "invocation");
                out += buf;
                printf("  %-28s %s\n", what, out.c_str());
            };

            asked("size", obj, "size", 8);
            asked("center", obj, "center", 8);
            asked("frame", obj, "frame", 16);
            asked("contentInset", obj, "contentInset", 16);
            asked("transform", obj, "transform", 24);
            asked("size of a subclass", sub_obj, "size", 8);
            asked("size of the class", cls, "screenSize", 8);
            asked("size again", obj, "size", 8);
            // Three doubles of no framework's: told by how many bytes moved.
            {
                memset(memory.host(ret), 0xEE, 64);
                send(obj, "probeVector", 0, nullptr);
                uint32_t bytes = 0;
                while (bytes < 64 && *memory.host(ret + bytes) != 0xEE) bytes += 4;
                asked("three doubles", obj, "probeVector", bytes, bytes == 24);
            }
            asked("a range", obj, "probeRange", 8);
            {
                // 2.5 as the float a guest passes for a CGFloat.
                const float by = 2.5f;
                uint32_t bits;
                memcpy(&bits, &by, 4);
                asked("a size with an argument", obj, "sizeScaledBy:", 8, false, bits);
            }
            asked("a method that raises", obj, "raisingSize", 0);
            // A Method given another body is read again, not remembered.
            {
                Method m = class_getInstanceMethod(base, sel_registerName("size"));
                const IMP was = method_setImplementation(
                    m, reinterpret_cast<IMP>(reinterpret_cast<Imp>(+[](void*, SEL) -> D2 {
                        ++ran;
                        return {{1, 2}};
                    })));
                asked("size with another body", obj, "size", 8);
                method_setImplementation(m, was);
                asked("size with the first again", obj, "size", 8);
            }
            asked("no receiver", 0, "size", 8);

            // What one costs, by the clock and in this process's own time
            // outside the kernel. Each send reads the receiver's isa through
            // vm_read_overwrite, which is much of the clock's answer and is
            // the same on both ways; the second number leaves it out, and is
            // the one to compare. The first sends are not counted: they
            // fill the caches either way has.
            {
                uint32_t iters = 100000;
                if (const char* v = getenv("IOS32_PLAINSTRUCT_ITERS"))
                    iters = static_cast<uint32_t>(strtoul(v, nullptr, 0));
                for (int i = 0; i < 2000; ++i) send(obj, "size", 0, nullptr);
                const uint64_t fast_before = bridge.plainStructSends();
                ran = 0;
                auto user_ns = [] {
                    struct rusage u;
                    getrusage(RUSAGE_SELF, &u);
                    return u.ru_utime.tv_sec * 1e9 + u.ru_utime.tv_usec * 1e3;
                };
                mach_timebase_info_data_t tb;
                mach_timebase_info(&tb);
                double best = 0, best_user = 0;
                bool all = true;
                for (int round = 0; round < 3; ++round) {
                    const double u0 = user_ns();
                    const uint64_t t0 = mach_absolute_time();
                    for (uint32_t i = 0; i < iters; ++i)
                        all = send(obj, "size", 0, nullptr) && all;
                    const uint64_t t1 = mach_absolute_time();
                    const double user = (user_ns() - u0) / iters;
                    const double ns = static_cast<double>(t1 - t0) * tb.numer / tb.denom / iters;
                    if (round == 0 || ns < best) best = ns;
                    if (round == 0 || user < best_user) best_user = user;
                }
                float f[2];
                memcpy(f, memory.host(ret), 8);
                printf("  %u sends of -size, three times: %s, ran %d, %llu typed calls, "
                       "last %g %g\n",
                       iters, all ? "all answered" : "some declined", ran,
                       static_cast<unsigned long long>(bridge.plainStructSends() - fast_before),
                       f[0], f[1]);
                printf("  ns a send: %.0f\n", best);
                printf("  ns a send outside the kernel: %.0f\n", best_user);
            }
            // And an ordinary send, the kind nearly every send is: nothing
            // after _cmd and an object back, through objc_msgSend, under a
            // name no special case knows. Its cost is what every send pays
            // before anything is marshalled, and most of that was the kernel
            // reading the receiver's isa -- so the reads are counted as well as
            // timed, which a busy machine cannot blur.
            {
                const uint32_t plain =
                    loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                if (plain == UINT32_MAX) {
                    printf("  this image imports no objc_msgSend\n");
                    return 1;
                }
                auto send_plain = [&](uint32_t receiver, const char* sel) {
                    probe.cpu().r[0] = receiver;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = probe.cpu().r[3] = 0;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = back;
                    probe.cpu().pc() = 0;
                    BridgeResult br = bridge.dispatch(probe, plain);
                    return br.handled && probe.cpu().r[0] == receiver &&
                           probe.cpu().pc() == back;
                };
                uint32_t iters = 100000;
                if (const char* v = getenv("IOS32_PLAINSTRUCT_ITERS"))
                    iters = static_cast<uint32_t>(strtoul(v, nullptr, 0));
                mach_timebase_info_data_t tb;
                mach_timebase_info(&tb);
                struct Kind { const char* what; const char* sel; bool stret; };
                for (const Kind& k : {Kind{"-probeSelf", "probeSelf", false},
                                      Kind{"-size", "size", true}}) {
                    auto one = [&] {
                        return k.stret ? send(obj, k.sel, 0, nullptr) : send_plain(obj, k.sel);
                    };
                    for (int i = 0; i < 2000; ++i) one();
                    ran = 0;
                    bool all = true;
                    double best = 0;
                    const uint64_t reads_before = ObjCBridge::isaKernelReads();
                    for (int round = 0; round < 3; ++round) {
                        const uint64_t t0 = mach_absolute_time();
                        for (uint32_t i = 0; i < iters; ++i) all = one() && all;
                        const uint64_t t1 = mach_absolute_time();
                        const double ns =
                            static_cast<double>(t1 - t0) * tb.numer / tb.denom / iters;
                        if (round == 0 || ns < best) best = ns;
                    }
                    const double reads =
                        static_cast<double>(ObjCBridge::isaKernelReads() - reads_before) /
                        (3.0 * iters);
                    printf("  %u sends of %s, three times: %s, ran %d\n", iters, k.what,
                           all ? "all answered" : "some declined", ran);
                    printf("  isa reads through the kernel, a send of %s: %.2f\n", k.what,
                           reads);
                    printf("  ns a send of %s: %.0f\n", k.what, best);
                }
            }
            return 0;
        }
